import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import SinceKit

@MainActor final class NotesIdentityTransactionTests: XCTestCase {
    func testTypingIsBlockedDuringIdentityCommitAndReloadedUnderTheNewCardWithoutDuplication() async throws {
        try await exerciseIdentityChange(rollback: false)
    }
    func testTypingIsBlockedDuringIdentityRollbackAndTheSameEditorResumesUnchanged() async throws {
        try await exerciseIdentityChange(rollback: true)
    }
    private func exerciseIdentityChange(rollback: Bool) async throws {
        let db = try AppDatabase(url: nil), model = db.notesModel
        let from = UUID(), to = UUID()
        try model.setBody("source", for: from)
        try model.setBody("target", for: to)
        let host = NSHostingView(rootView: NotesTabContent(model: model, id: from))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<20 where model.cardID == nil {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5))
        }
        let editor = try XCTUnwrap(NotesEditorTests().findEditor(host))
        XCTAssertEqual(model.cardID, from)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.insertText(" pending", replacementRange: editor.selectedRange())
        let before = editor.string, selection = editor.selectedRange(), undo = editor.undoManager
        XCTAssertEqual(before, "source pending")
        let entered = expectation(description: "identity transaction is waiting in the async writer")
        let gate = NotesIdentityGate(entered: entered)
        defer { gate.release.signal() }
        var callbacks: [CardIDChange] = []
        let token = model.onCardIDChange { callbacks.append($0) }
        defer { model.removeSubscriber(token) }
        let change = Task {
            try await model.changeCards { _, texts in
                try texts.move(from: from, to: to)
                gate.hold()
                if rollback { throw NSError(domain: "NotesIdentityRollback", code: 1) }
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(model.identityTransactionActive)
        XCTAssertFalse(editor.isEditable)
        // A published SwiftUI update must not turn editing back on during await.
        host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10))
        XCTAssertFalse(editor.isEditable)
        XCTAssertFalse(model.format(.bold))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        editor.keyDown(with: key)
        XCTAssertEqual(editor.string, before, "A key delivered during the transaction must not mutate the frozen buffer")
        XCTAssertEqual(model.buffer, before)
        XCTAssertEqual(editor.selectedRange(), selection)
        gate.release.signal()
        if rollback {
            do { try await change.value; XCTFail("Expected identity rollback") }
            catch { XCTAssertEqual((error as NSError).domain, "NotesIdentityRollback") }
            XCTAssertTrue(NotesEditorTests().findEditor(host) === editor)
            XCTAssertTrue(editor.undoManager === undo)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(model.cardID, from)
            XCTAssertEqual(editor.string, before)
            XCTAssertTrue(editor.isEditable)
            XCTAssertTrue(callbacks.isEmpty)
            XCTAssertEqual(try model.body(for: from), before)
            XCTAssertEqual(try model.body(for: to), "target")
            editor.insertText(" after", replacementRange: editor.selectedRange())
            try model.flush()
            XCTAssertEqual(try model.body(for: from), "source pending after")
            XCTAssertEqual(try model.body(for: to), "target")
        } else {
            try await change.value
            for _ in 0..<20 where model.cardID != to {
                host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5))
            }
            let reloaded = try XCTUnwrap(NotesEditorTests().findEditor(host))
            XCTAssertFalse(reloaded === editor)
            XCTAssertTrue(reloaded.isEditable)
            XCTAssertEqual(model.cardID, to)
            XCTAssertEqual(reloaded.string, "target\n\nsource pending")
            XCTAssertEqual(callbacks, [CardIDChange(from: from, to: to)])
            XCTAssertEqual(try model.body(for: from), "")
            reloaded.insertText(" after", replacementRange: NSRange(location: (reloaded.string as NSString).length, length: 0))
            try model.flush()
            XCTAssertEqual(try model.body(for: to), "target\n\nsource pending after")
            XCTAssertEqual(try model.body(for: from), "")
        }
        XCTAssertFalse(model.identityTransactionActive)
        // Read the writer directly, so the assertion cannot be satisfied by the buffer alone.
        let saved = try await db.writer.read {
            try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [(rollback ? from : to).uuidString])
        }
        XCTAssertEqual(saved, rollback ? "source pending after" : "target\n\nsource pending after")
    }
}

private final class NotesIdentityGate: @unchecked Sendable {
    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
}
