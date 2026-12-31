import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import MeetKit

@MainActor final class NotesPageOwnershipTests: XCTestCase {
    private func host(_ model: NotesModel, owner: UUID, id: UUID) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(NotesTabContent(model: model, id: id, owner: owner).id(owner)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        return (window, host)
    }
    private func attached(_ model: NotesModel, id: UUID, host: NSView) async throws -> NSTextView {
        for _ in 0..<30 where model.cardID != id {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.cardID, id)
        return try XCTUnwrap(NotesEditorTests().findEditor(host))
    }
    func testRollbackWithANewerMountedPageNeverRestoresTheOldOwnerOrLosesEitherBody() async throws {
        for reset in [false, true] {
            let db = try MeetDatabase(url: nil), model = db.notesModel
            let a = try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "A"))
            let b = try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T09:00:00"), transcript: "B"))
            try model.setBody("A", for: a.id); try model.setBody("B", for: b.id)
            let ownerA = UUID(), ownerB = UUID()
            let (window, view) = host(model, owner: ownerA, id: a.id)
            defer { window.close() }
            let oldEditor = try await attached(model, id: a.id, host: view)
            let old = try XCTUnwrap(model.page)
            oldEditor.insertText(" pending", replacementRange: NSRange(location: 1, length: 0))
            let entered = expectation(description: "rollback transaction held")
            let gate = PageOwnershipGate(entered)
            defer { gate.release.signal() }
            try await db.writer.write { database in
                database.add(function: DatabaseFunction("hold_owner_delete", argumentCount: 0) { _ in gate.hold(); return 0 })
                try database.execute(sql: "CREATE TRIGGER owner_delete BEFORE DELETE ON noteBodies BEGIN SELECT hold_owner_delete(); SELECT RAISE(ABORT, 'owner rollback'); END")
            }
            let deletion = Task { if reset { try await model.deleteLocalData() } else { try await model.delete(a) } }
            await fulfillment(of: [entered], timeout: 5)
            view.rootView = AnyView(NotesTabContent(model: model, id: b.id, owner: ownerB).id(ownerB))
            for _ in 0..<10 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.page?.owner, ownerB)
            XCTAssertEqual(model.page?.id, b.id)
            XCTAssertFalse(try model.attach(oldEditor, owner: ownerA, id: a.id, document: old.document))
            model.releaseEditor(owner: ownerA, id: a.id, document: old.document)
            model.unmountPage(owner: ownerA)
            XCTAssertEqual(model.page?.owner, ownerB)
            gate.release.signal()
            do { try await deletion.value; XCTFail("Expected rollback") } catch { XCTAssertTrue(error is DatabaseError) }
            let current = try await attached(model, id: b.id, host: view)
            XCTAssertEqual(model.page?.owner, ownerB)
            XCTAssertFalse(current === oldEditor)
            XCTAssertTrue(current.isEditable)
            XCTAssertEqual(current.string, "B")
            current.insertText(" after", replacementRange: NSRange(location: 1, length: 0))
            oldEditor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "stale ")
            model.loadPage(owner: ownerA)
            XCTAssertEqual(model.buffer, "B after")
            try model.flush()
            let rows = try await db.writer.read {
                try String.fetchAll($0, sql: "SELECT body FROM noteBodies ORDER BY body")
            }
            XCTAssertEqual(rows, ["A pending", "B after"])
        }
    }
    func testCardMoveBeforeAttachmentReloadsModelIDAndTextAndRejectsTheSourceContext() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let from = UUID(), to = UUID(), owner = UUID()
        try model.setBody("source", for: from); try model.setBody("target", for: to)
        try model.mountPage(owner: owner, id: from)
        let old = try XCTUnwrap(model.page)
        XCTAssertNil(model.cardID)
        let entered = expectation(description: "move before attachment")
        let gate = PageOwnershipGate(entered)
        defer { gate.release.signal() }
        let move = Task {
            try await model.changeCards { _, texts in try texts.move(from: from, to: to); gate.hold() }
        }
        await fulfillment(of: [entered], timeout: 5)
        let (window, view) = host(model, owner: owner, id: from)
        defer { window.close() }
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let staleEditor = try XCTUnwrap(NotesEditorTests().findEditor(view))
        XCTAssertNil(model.cardID)
        XCTAssertFalse(staleEditor.isEditable)
        gate.release.signal(); try await move.value
        let current = try await attached(model, id: to, host: view)
        XCTAssertEqual(model.page?.owner, owner)
        XCTAssertEqual(model.page?.id, to)
        XCTAssertEqual(current.string, "target\n\nsource")
        XCTAssertFalse(try model.attach(staleEditor, owner: owner, id: from, document: old.document))
        model.releaseEditor(owner: owner, id: from, document: old.document)
        XCTAssertEqual(model.cardID, to)
        current.insertText(" after", replacementRange: NSRange(location: (current.string as NSString).length, length: 0))
        try model.flush()
        let source = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [from.uuidString]) }
        XCTAssertNil(source)
        XCTAssertEqual(try model.body(for: to), "target\n\nsource after")
    }
    func testDeleteWhileAttachmentIsPendingCannotAttachOrRecreateTheDeletedBody() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, owner = UUID()
        let note = try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "A"))
        try model.setBody("source", for: note.id)
        try model.mountPage(owner: owner, id: note.id)
        let pending = try XCTUnwrap(model.page)
        XCTAssertNil(model.cardID)
        let entered = expectation(description: "delete before attachment")
        let gate = PageOwnershipGate(entered)
        defer { gate.release.signal() }
        try await db.writer.write { database in
            database.add(function: DatabaseFunction("hold_pending_delete", argumentCount: 0) { _ in gate.hold(); return 0 })
            try database.execute(sql: "CREATE TRIGGER pending_delete BEFORE DELETE ON noteBodies BEGIN SELECT hold_pending_delete(); END")
        }
        let deletion = Task { try await model.delete(note) }
        await fulfillment(of: [entered], timeout: 5)
        let (window, view) = host(model, owner: owner, id: note.id)
        defer { window.close() }
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let staleEditor = try XCTUnwrap(NotesEditorTests().findEditor(view))
        XCTAssertFalse(try model.attach(staleEditor, owner: owner, id: note.id, document: pending.document))
        gate.release.signal(); try await deletion.value
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.page?.state, .deleted)
        XCTAssertFalse(try model.attach(staleEditor, owner: owner, id: note.id, document: pending.document))
        staleEditor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "stale ")
        model.autosave(); try model.flush()
        XCTAssertNil(model.cardID)
        let stored = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString]) }
        XCTAssertNil(stored)
    }
    func testAttachmentRereadsBodyInsteadOfTrustingTheEarlierPageSnapshot() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID(), owner = UUID()
        try model.setBody("initial", for: id)
        try model.mountPage(owner: owner, id: id)
        let snapshot = try XCTUnwrap(model.page)
        try model.setBody("latest", for: id)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: id, document: snapshot.document, text: "initial"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        let editor = try await attached(model, id: id, host: host)
        XCTAssertEqual(editor.string, "latest")
        XCTAssertEqual(model.buffer, "latest")
    }
}
private final class PageOwnershipGate: @unchecked Sendable {
    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func hold() { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
}
