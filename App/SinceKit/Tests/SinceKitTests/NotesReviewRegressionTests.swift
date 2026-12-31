import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class NotesReviewRegressionTests: XCTestCase {
    func testMountedEditorCannotReconnectDuringOrAfterDeleteAndResetCommit() async throws {
        for reset in [false, true] { try await exerciseDeletion(reset: reset, rollback: false) }
    }
    func testMountedEditorRollbackRetainsTextAndRestoresExactlyOneStorageObserver() async throws {
        for reset in [false, true] { try await exerciseDeletion(reset: reset, rollback: true) }
    }
    private func exerciseDeletion(reset: Bool, rollback: Bool) async throws {
        let db = try MeetDatabase(url: nil), clock = DeletionClock()
        let model = NotesModel(database: db, now: Date.init, schedule: clock.schedule)
        db.notesModel = model
        let record = try syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
        try model.setBody("saved", for: note.id)
        let host = NSHostingView(rootView: NotesTabContent(model: model, id: note.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<20 where model.cardID == nil {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5))
        }
        let editor = try XCTUnwrap(NotesEditorTests().findEditor(host))
        let mounted = try XCTUnwrap(model.page)
        XCTAssertEqual(model.cardID, note.id)
        window.makeFirstResponder(editor)
        editor.insertText(" pending", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(model.buffer, "saved pending")
        let entered = expectation(description: "DELETE is waiting with the actual editor still mounted")
        let gate = DeletionGate(entered: entered)
        defer { gate.release.signal() }
        try await db.writer.write { database in
            database.add(function: DatabaseFunction("hold_notes_delete", argumentCount: 0) { _ in gate.hold(); return 0 })
            let failure = rollback ? "SELECT RAISE(ABORT, 'synthetic deletion rollback');" : ""
            try database.execute(sql: "CREATE TRIGGER held_notes_delete BEFORE DELETE ON noteBodies BEGIN SELECT hold_notes_delete(); \(failure) END")
        }
        let deletion = Task { if reset { try await model.deleteLocalData() } else { try await model.delete(note) } }
        await fulfillment(of: [entered], timeout: 5)
        // Deliver published-state updates and queued connection work during await.
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(model.cardID)
        XCTAssertFalse(model.canAttach(owner: mounted.owner, id: mounted.id, document: mounted.document))
        XCTAssertFalse(editor.isEditable)
        XCTAssertFalse(try model.attach(editor, owner: mounted.owner, id: note.id, document: mounted.document))
        gate.release.signal()
        if rollback {
            do { try await deletion.value; XCTFail("Expected deletion rollback") }
            catch { XCTAssertTrue(error is DatabaseError) }
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(NotesEditorTests().findEditor(host) === editor)
            XCTAssertTrue(model.canAttach(owner: mounted.owner, id: mounted.id, document: mounted.document))
            XCTAssertEqual(model.cardID, note.id)
            XCTAssertTrue(editor.isEditable)
            XCTAssertEqual(editor.string, "saved pending")
            XCTAssertEqual(model.buffer, editor.string)
            try model.flush() // Cancel restored timers, then count one edit's notifications.
            let scheduled = clock.scheduledCount
            editor.insertText(" after", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
            XCTAssertEqual(clock.scheduledCount - scheduled, 2,
                "One storage observer schedules one debounce/deadline pair; a leaked observer would add a third schedule")
            clock.advance(1)
            try model.flush()
            let stored = try await db.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString])
            }
            XCTAssertEqual(stored, "saved pending after")
        } else {
            // Keep the page mounted after success: teardown cannot mask a reconnect.
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNil(model.cardID)
            XCTAssertFalse(editor.isEditable)
            XCTAssertFalse(model.canAttach(owner: mounted.owner, id: mounted.id, document: mounted.document))
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
            editor.keyDown(with: key)
            clock.advance(3)
            try model.flush()
            let stored = try await db.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString])
            }
            XCTAssertNil(stored)
            XCTAssertFalse(model.isDirty)
            // A new page uses a new mount and remains usable after local-data reset.
            let nextOwner = UUID(); try model.mountPage(owner: nextOwner, id: UUID())
            let nextPage = try XCTUnwrap(model.page)
            XCTAssertTrue(model.canAttach(owner: nextOwner, id: nextPage.id, document: nextPage.document))
        }
    }
    func testSharedPageRenderKeepsNarrowTabsAndContentAtTheLeadingEdge() async throws {
        for fills in [false, true] {
            var frames: [String: CGRect] = [:]
            let page = MeetNotePage(back: {}, fillsViewport: fills) {
                VStack(alignment: .leading) {
                    MeetTabs(selection: .constant(.notes)).meetShellMeasurement("tabs")
                    Text("Short content").frame(width: 140, height: 40, alignment: .leading).meetShellMeasurement("narrow")
                }
            }.environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let host = NSHostingView(rootView: page)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 900),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, 1280)
            XCTAssertEqual(try XCTUnwrap(frames["tabs"]).minX, 237.5, accuracy: 0.5) // (1280 - 805) / 2
            XCTAssertEqual(try XCTUnwrap(frames["narrow"]).minX, 237.5, accuracy: 0.5)
        }
    }
    func testEditableOpeningFenceRevealsRawMarkersAndRestoresCaptionAfterCaretLeaves() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
        let source = "```csv\na,b\n```\n\nTail"
        let (window, editor) = try await NotesEditorTests().mount(model, id: id, text: source)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(storage.attribute(.codeLanguageLabel, at: 0, effectiveRange: nil))
        XCTAssertGreaterThan(try XCTUnwrap(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor).alphaComponent, 0.99)
        XCTAssertGreaterThan(try openingFenceInk(storage), 10, "Raw fence glyphs must actually render while the caret is in the opening line")
        editor.insertText("t", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "```tcsv\na,b\n```\n\nTail")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
        XCTAssertNil(storage.attribute(.codeLanguageLabel, at: 0, effectiveRange: nil))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(storage.attribute(.codeLanguageLabel, at: 0, effectiveRange: nil) as? String, "tcsv")
        XCTAssertEqual((storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.alphaComponent, 0)
        try model.flush()
        XCTAssertEqual(try model.body(for: id), editor.string)
    }
    private func openingFenceInk(_ storage: NSTextStorage) throws -> Int {
        let text = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: NSRange(location: 0, length: 6)))
        text.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: text.length))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 40,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        text.draw(at: NSPoint(x: 5, y: 5)); NSGraphicsContext.restoreGraphicsState()
        var ink = 0
        for y in 0..<40 { for x in 0..<100 { if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { ink += 1 } } }
        return ink
    }
}

@MainActor private final class DeletionClock {
    struct Job { let id: UUID; let due: TimeInterval; let action: @MainActor () -> Void }
    var time: TimeInterval = 0
    var jobs: [Job] = []
    var scheduledCount = 0
    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        let id = UUID(); scheduledCount += 1; jobs.append(Job(id: id, due: time + delay, action: action))
        return { [weak self] in self?.jobs.removeAll { $0.id == id } }
    }
    func advance(_ interval: TimeInterval) {
        let end = time + interval
        while let next = jobs.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            time = next.due; jobs.removeAll { $0.id == next.id }; next.action()
        }
        time = end
    }
}
private final class DeletionGate: @unchecked Sendable {
    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
}
