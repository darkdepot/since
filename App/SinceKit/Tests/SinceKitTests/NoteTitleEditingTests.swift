import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class NoteTitleEditingTests: XCTestCase {
    func testTitleGlyphGeometryDoesNotChangeWhenEditingTypingOrPasting() async throws {
        var draft = "Встреча Quarry / Разговор 2026"
        let style = MeetType.docTitle
        let adapter = MeetInPlaceTextView(text: Binding(get: { draft }, set: { draft = $0 }), style: style,
                                          color: .textPrimary, multiline: false, limit: CardTextLimit.maximum,
                                          limitMode: .reject, accessibilityName: "Note title", commit: {}, cancel: {})
        let coordinator = adapter.makeCoordinator()
        let editor = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
        editor.isRichText = false; editor.importsGraphics = false
        editor.textContainer?.lineFragmentPadding = 0; editor.textContainer?.widthTracksTextView = true
        editor.delegate = coordinator; editor.coordinator = coordinator
        editor.apply(style: style, color: .textPrimary)
        editor.string = draft
        editor.applyAttributes()
        let font = MeetTypography.font(size: style.size, weight: style.weight) as NSFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = MeetDocumentResolvedText.of(style).extraLeading
        // Independent reference for the resting title's existing typography tokens.
        let restingAttributes: [NSAttributedString.Key: Any] = [.font: font, .kern: style.tracking,
            .paragraphStyle: paragraph, .foregroundColor: NSColor(MeetColor.textPrimary.color)]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { editor.stopMonitoring(); window.close() }
        editor.frame = NSRect(x: 0, y: 100, width: 700, height: 32)
        window.contentView!.addSubview(editor)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let storage = try XCTUnwrap(editor.textStorage)
        let layout = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)

        func assertGeometry(_ state: String, file: StaticString = #filePath, line: UInt = #line) {
            let reference = NSTextStorage(attributedString: NSAttributedString(string: editor.string, attributes: restingAttributes))
            let referenceLayout = NSLayoutManager()
            referenceLayout.usesFontLeading = layout.usesFontLeading
            let referenceContainer = NSTextContainer(containerSize: container.containerSize)
            referenceContainer.lineFragmentPadding = container.lineFragmentPadding
            referenceLayout.addTextContainer(referenceContainer); reference.addLayoutManager(referenceLayout)
            referenceLayout.ensureLayout(for: referenceContainer); layout.ensureLayout(for: container)
            let expected = referenceLayout.glyphRange(for: referenceContainer)
            let actual = layout.glyphRange(for: container)
            XCTAssertEqual(actual.length, expected.length, state, file: file, line: line)
            let expectedBounds = referenceLayout.boundingRect(forGlyphRange: expected, in: referenceContainer)
            let actualBounds = layout.boundingRect(forGlyphRange: actual, in: container)
            XCTAssertEqual(actualBounds.width, expectedBounds.width, accuracy: 0.01, state, file: file, line: line)
            XCTAssertEqual(actualBounds.height, expectedBounds.height, accuracy: 0.01, state, file: file, line: line)
            for glyph in 0..<min(actual.length, expected.length) {
                let actualPoint = layout.location(forGlyphAt: glyph)
                let expectedPoint = referenceLayout.location(forGlyphAt: glyph)
                XCTAssertEqual(actualPoint.x, expectedPoint.x, accuracy: 0.01, "\(state), glyph \(glyph)", file: file, line: line)
                XCTAssertEqual(actualPoint.y, expectedPoint.y, accuracy: 0.01, "\(state), glyph \(glyph)", file: file, line: line)
            }
            for index in 0..<storage.length {
                XCTAssertEqual((storage.attribute(.kern, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue,
                    Double(style.tracking), "\(state), character \(index)", file: file, line: line)
                XCTAssertEqual(storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont, font, state, file: file, line: line)
                XCTAssertEqual(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle, paragraph, state, file: file, line: line)
                XCTAssertEqual(storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor,
                    restingAttributes[.foregroundColor] as? NSColor, state, file: file, line: line)
            }
        }
        assertGeometry("begin editing")
        editor.insertText(" input", replacementRange: NSRange(location: storage.length, length: 0))
        assertGeometry("typing")
        let pasted = NSAttributedString(string: "Paste ", attributes: [.font: NSFont.systemFont(ofSize: 40), .kern: 8, .foregroundColor: NSColor.red])
        editor.insertText(pasted, replacementRange: NSRange(location: 4, length: 0))
        assertGeometry("paste into middle")
        XCTAssertEqual(draft, editor.string)
    }

    func testEnterAndLossOfFocusPersistDraftWhileEscapeCancelsWithoutWriting() async throws {
        for command in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)), nil] as [Selector?] {
          let isEscape = command == #selector(NSResponder.cancelOperation(_:))
          for draft in ["  Edited \n", " \n"] {
            let db = try MeetDatabase(url: nil)
            let record = try syntheticRecord("edit-events", "2026-11-03T08:00:00", title: "Plaud")
            let note = try XCTUnwrap(db.save(recording: record, transcript: "Text"))
            try db.rename(note.id, to: "Existing manual")
            let before = try await db.writer.read { try Int64.fetchOne($0, sql: "SELECT value FROM writeCounter") }
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
            model.selectedID = note.id
            model.beginRenaming()
            var commits = 0, cancels = 0
            let adapter = MeetInPlaceTextView(text: Binding(get: { model.titleDraft }, set: { model.titleDraft = $0 }),
                style: MeetType.docTitle, color: .textPrimary, multiline: false, limit: CardTextLimit.maximum,
                limitMode: .reject, accessibilityName: "Note title",
                tryCommit: { _, _ in commits += 1; return model.finishTitleEditing() },
                cancel: { cancels += 1; model.cancelTitleEditing() })
            let coordinator = adapter.makeCoordinator()
            let editor = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
            editor.delegate = coordinator; editor.coordinator = coordinator
            editor.string = model.titleDraft
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { editor.stopMonitoring(); window.close() }
            let container = NSView(frame: window.contentView!.bounds)
            window.contentView = container
            editor.frame = NSRect(x: 0, y: 100, width: 600, height: 32)
            container.addSubview(editor)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            editor.insertText(draft, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            if let command {
                XCTAssertTrue(coordinator.textView(editor, doCommandBy: command))
            } else {
                window.makeFirstResponder(nil)
            }
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            XCTAssertNil(model.renamingNoteID)
            if isEscape {
                XCTAssertEqual(cancels, 1); XCTAssertEqual(commits, 0)
                let after = try await db.writer.read { try Int64.fetchOne($0, sql: "SELECT value FROM writeCounter") }
                XCTAssertEqual(after, before, "Esc must not write to database")
                XCTAssertEqual(try db.noteSummaries().first?.manualTitle, "Existing manual")
            } else {
                XCTAssertEqual(commits, 1); XCTAssertEqual(cancels, 0)
                let expected = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertEqual(try db.noteSummaries().first?.manualTitle, expected.isEmpty ? nil : expected)
                let stored = try await db.writer.read { try String.fetchOne($0, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [note.id.uuidString]) }
                XCTAssertEqual(stored, expected)
                XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Plaud")
            }
          }
        }
    }
    func testUnchangedEditDoesNotCreateRowAndBlankEditRestoresMeetingTitle() async throws {
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("linked-title", "2026-11-03T08:00:00", title: "Orchid")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Text"))
        let event = CalendarEvent(calendarItemExternalID: "event", calendarID: "calendar", title: "MeetingOnly", start: record.start, end: record.start.addingTimeInterval(3600), attendees: [])
        try await db.link(noteID: note.id, to: event)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
        model.selectedID = note.id
        XCTAssertEqual(model.selectedNote?.title, "MeetingOnly")
        model.beginRenaming(); model.saveTitle()
        let count = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteTitles") }
        XCTAssertEqual(count, 0)
        model.beginRenaming(); model.titleDraft = "Personal"; model.saveTitle()
        await model.waitForNotes { $0.first?.manualTitle == "Personal" }
        XCTAssertEqual(model.selectedNote?.title, "Personal")
        XCTAssertEqual(model.days.flatMap(\.notes).first?.title, "Personal")
        XCTAssertTrue(try db.search("MeetingOnly").isEmpty)
        XCTAssertTrue(try db.search("Orchid").isEmpty)
        model.beginRenaming(); model.titleDraft = " "; model.saveTitle()
        await model.waitForNotes { $0.first?.manualTitle == nil }
        XCTAssertEqual(model.selectedNote?.title, "MeetingOnly")
        XCTAssertEqual(model.days.flatMap(\.notes).first?.title, "MeetingOnly")
        XCTAssertEqual(try db.search("Orchid").map(\.id), [note.id])
        XCTAssertTrue(try db.search("MeetingOnly").isEmpty)
    }
    func testFailedRenameStaysOnItsNoteAndNavigationNeverRetriesIt() throws {
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("failed-A", "2026-11-03T08:00:00", title: "Note A")
        let a = try XCTUnwrap(db.save(recording: record, transcript: "A"))
        let b = try XCTUnwrap(db.save(recording: syntheticRecord("healthy-B", "2026-11-03T09:00:00", title: "Note B"), transcript: "B"))
        let attempts = RenameAttemptCounter()
        try db.writer.write { database in
            database.add(function: DatabaseFunction("countFailedRename", argumentCount: 0) { _ in attempts.increment(); return 0 })
            try database.execute(sql: "CREATE TRIGGER fail_A BEFORE INSERT ON noteTitles WHEN new.id = '\(a.id.uuidString)' BEGIN SELECT countFailedRename(); SELECT RAISE(ABORT, 'A rename refused'); END")
        }
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
        model.selectedID = a.id; model.beginRenaming(); model.titleDraft = "Failed draft A"; model.saveTitle()
        let errorA = try XCTUnwrap(model.renameError)
        XCTAssertEqual(attempts.value, 1)
        model.selectedID = b.id
        XCTAssertEqual(attempts.value, 1, "Navigation must not retry the rejected A write")
        XCTAssertNil(model.renameError)
        XCTAssertNil(model.renamingNoteID)
        XCTAssertTrue(model.titleDraft.isEmpty)
        model.retryTitle() // An unrelated note must not retry A's retained failure.
        XCTAssertEqual(attempts.value, 1)
        model.beginRenaming(); XCTAssertEqual(model.renamingNoteID, b.id)
        model.titleDraft = "Saved B"; model.saveTitle()
        XCTAssertEqual(try db.noteSummaries().first(where: { $0.id == b.id })?.manualTitle, "Saved B")
        XCTAssertNil(model.renameError)
        model.selectedID = a.id
        XCTAssertEqual(model.renameError, errorA)
        XCTAssertNil(model.renamingNoteID)
        XCTAssertEqual(attempts.value, 1)
        try db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_A") }
        model.retryTitle()
        XCTAssertNil(model.renameError)
        XCTAssertEqual(try db.noteSummaries().first(where: { $0.id == a.id })?.manualTitle, "Failed draft A")
    }

    func testEscapeDismissesOnlyCurrentFailureWithoutRetryingThroughFieldEditor() async throws {
        for focused in [true, false] {
            let db = try MeetDatabase(url: nil)
            let record = try syntheticRecord("escape-error", "2026-11-03T08:00:00", title: "Original")
            let note = try XCTUnwrap(db.save(recording: record, transcript: "Text"))
            let attempts = RenameAttemptCounter()
            try await db.writer.write { database in
                database.add(function: DatabaseFunction("countFailedRename", argumentCount: 0) { _ in attempts.increment(); return 0 })
                try database.execute(sql: "CREATE TRIGGER fail_rename BEFORE INSERT ON noteTitles BEGIN SELECT countFailedRename(); SELECT RAISE(ABORT, 'rename refused'); END")
            }
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
            model.selectedID = note.id; model.beginRenaming(); model.titleDraft = "Rejected draft"; model.saveTitle()
            XCTAssertNotNil(model.renameError); XCTAssertEqual(attempts.value, 1)
            if focused {
                let adapter = MeetInPlaceTextView(text: Binding(get: { model.titleDraft }, set: { model.titleDraft = $0 }),
                    style: MeetType.docTitle, color: .textPrimary, multiline: false, limit: CardTextLimit.maximum,
                    limitMode: .reject, accessibilityName: "Note title",
                    tryCommit: { _, _ in model.finishTitleEditing() }, cancel: model.cancelTitleEditing)
                let coordinator = adapter.makeCoordinator()
                let editor = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
                editor.delegate = coordinator; editor.coordinator = coordinator
                editor.string = model.titleDraft
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { editor.stopMonitoring(); window.close() }
                editor.frame = NSRect(x: 0, y: 100, width: 600, height: 32)
                window.contentView!.addSubview(editor)
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                XCTAssertTrue(coordinator.textView(editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            } else {
                model.finishTitleEditing() // Blur dismisses active editing but retains the note's error.
                XCTAssertNotNil(model.renameError); XCTAssertNil(model.renamingNoteID)
                model.escapeTitleEditing()
            }
            XCTAssertEqual(attempts.value, 1)
            XCTAssertNil(model.renameError); XCTAssertNil(model.renamingNoteID); XCTAssertTrue(model.titleDraft.isEmpty)
            XCTAssertNil(try db.noteSummaries().first?.manualTitle)
            model.beginRenaming(); XCTAssertEqual(model.titleDraft, "Original")
        }
    }

    func testRenameIsOnlyAvailableForAnOpenRecordingAndErrorsRetainDraft() throws {
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("rename-error", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Text"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
        model.beginRenaming(); XCTAssertNil(model.renamingNoteID)
        model.selectedID = note.id; model.beginRenaming(); model.titleDraft = "Keep draft"
        try db.writer.write { try $0.execute(sql: "CREATE TRIGGER fail_rename BEFORE INSERT ON noteTitles BEGIN SELECT RAISE(ABORT, 'rename refused'); END") }
        model.saveTitle()
        XCTAssertNotNil(model.renameError); XCTAssertEqual(model.titleDraft, "Keep draft"); XCTAssertEqual(model.renamingNoteID, note.id)
        try db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_rename") }
        model.saveTitle(); XCTAssertNil(model.renameError); XCTAssertNil(model.renamingNoteID)
    }
    func testMenuRenamePrecedesCopyWithIndependentShortcutsAndPencilImage() throws {
        var renamed = 0
        var copied: [String] = []
        let menu = MeetActionsMenu(copyTranscript: TranscriptCopy(transcript: .ready("Transcript")), rename: { renamed += 1 }, write: { copied.append($0) })
        XCTAssertEqual(menu.menu.items.map(\.title), ["Rename", "Copy transcript"])
        let rename = menu.menu.items[0], copy = menu.menu.items[1]
        XCTAssertEqual(rename.keyEquivalent, "r"); XCTAssertEqual(rename.keyEquivalentModifierMask, [.command])
        XCTAssertNotNil(rename.image); XCTAssertTrue(try XCTUnwrap(rename.image).isTemplate)
        XCTAssertEqual(copy.keyEquivalent, "c"); XCTAssertEqual(copy.keyEquivalentModifierMask, [.command, .shift])
        menu.menu.performActionForItem(at: 0); XCTAssertEqual(renamed, 1); XCTAssertTrue(copied.isEmpty)
        menu.menu.performActionForItem(at: 1); XCTAssertEqual(copied, ["Transcript"])
    }
}

private final class RenameAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
