import XCTest
import SwiftUI
import AppKit
import GRDB
import MarkdownEngine
@testable import MeetKit

@MainActor final class NotesEditorTests: XCTestCase {
    private var databases: [MeetDatabase] = []
    private func retainedModel(database: MeetDatabase? = nil) throws -> NotesModel {
        let db = try database ?? MeetDatabase(url: nil)
        databases.append(db)
        return db.notesModel
    }
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
    func findEditor(_ root: NSView) -> NSTextView? {
        if let text = root as? NSTextView, text.delegate is NativeTextViewCoordinator { return text }
        for view in root.subviews { if let text = findEditor(view) { return text } }
        return nil
    }
    func mount(_ model: NotesModel, id: UUID, text: String = "") async throws -> (NSWindow, NSTextView) {
        _ = NSApplication.shared
        try model.setBody(text, for: id)
        let owner = UUID(); try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: page.id, document: page.document, text: try XCTUnwrap(page.editorText)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            if model.cardID == id, let editor = findEditor(host) { return (window, editor) }
        }
        XCTFail("NotesEditor must attach its real engine NSTextView")
        return (window, try XCTUnwrap(findEditor(host)))
    }
    func testEveryFormatBusCommandChangesActualEngineTextAndPersistsIt() async throws {
        let cases: [(NotesFormatAction, String)] = [
            (.bold, "**hello**"), (.italic, "*hello*"), (.strikethrough, "~~hello~~"), (.code, "`hello`"),
            (.heading1, "# hello"), (.heading2, "## hello"), (.heading3, "### hello"),
            (.bulletedList, "- hello"), (.numberedList, "1. hello"), (.quote, "> hello")
        ]
        for (action, expected) in cases {
            let db = try MeetDatabase(url: nil), model = try retainedModel(database: db), id = UUID()
            let (window, editor) = try await mount(model, id: id, text: "hello")
            defer { window.close() }
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 0, length: 5))
            XCTAssertTrue(model.format(action), action.rawValue)
            XCTAssertEqual(editor.string, expected, action.rawValue)
            XCTAssertTrue(model.isDirty, action.rawValue)
            try model.closeEditor()
            XCTAssertEqual(try model.body(for: id), expected, action.rawValue)
        }
    }
    func testFormatDoesNotSendToEditorWhenTitleHasFocus() async throws {
        let model = try retainedModel()
        let (window, editor) = try await mount(model, id: UUID(), text: "hello")
        defer { window.close() }
        window.makeFirstResponder(editor)
        XCTAssertTrue(model.isEditorFocused)
        let title = NSTextField(string: "Title")
        window.contentView?.addSubview(title)
        window.makeFirstResponder(title)
        XCTAssertFalse(model.isEditorFocused)
        for action in NotesFormatAction.allCases { XCTAssertFalse(model.format(action)) }
        XCTAssertEqual(editor.string, "hello")
    }
    func testFormatMenuSelectionEnablesAndRoutesToTheRealEngine() async throws {
        let model = try retainedModel(), id = UUID()
        // Menu selection is explicit: this does not test AppKit -> FocusedValue
        // propagation. Native focus is still required by the model's safety guard.
        let selection = NotesFormatSelection(editor: model)
        XCTAssertTrue(selection.isEnabled)
        let (window, editor) = try await mount(model, id: id, text: "hello")
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(selection.perform(.italic))
        XCTAssertEqual(editor.string, "*hello*")
        try model.flush()
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), "*hello*")
    }
    func testFormatMenuNilFocusedValueDisablesAndNeverReachesTheEditor() async throws {
        let model = try retainedModel()
        let (window, editor) = try await mount(model, id: UUID(), text: "hello")
        defer { window.close() }
        // Keep the native editor focused deliberately: a nil focused value must
        // block dispatch itself, rather than relying on model.format to reject it.
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        let selection = NotesFormatSelection(editor: nil)
        XCTAssertFalse(selection.isEnabled)
        var received = 0
        let observations = NotesFormatAction.allCases.map { action in
            NotificationCenter.default.addObserver(forName: model.formatBus.name(for: action), object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { received += 1 }
            }
        }
        defer { observations.forEach(NotificationCenter.default.removeObserver) }
        for action in NotesFormatAction.allCases { XCTAssertFalse(selection.perform(action)) }
        XCTAssertEqual(received, 0)
        XCTAssertEqual(editor.string, "hello")
        XCTAssertFalse(model.isDirty)
    }
    func testNativeUndoAndRedoSaveTextStorageRatherThanStaleBinding() async throws {
        let db = try MeetDatabase(url: nil), model = try retainedModel(database: db), id = UUID()
        let (window, editor) = try await mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.insertText("Привет", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(20))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(editor.string, "")
        try await Task.sleep(for: .milliseconds(550))
        let stored = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
        XCTAssertEqual(stored, "")
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), "")
        try model.mountTestEditor(editor, to: id)
        XCTAssertTrue(undo.canRedo); undo.redo()
        XCTAssertEqual(editor.string, "Привет")
        try model.flush(); try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), "Привет")
    }
    func testRussianAndMarkedInputRemainEditableAndPersist() async throws {
        let model = try retainedModel(), id = UUID()
        let (window, editor) = try await mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.insertText("Русский ", replacementRange: NSRange(location: 0, length: 0))
        editor.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("日本", replacementRange: editor.markedRange())
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "Русский 日本")
        try model.closeEditor(); XCTAssertEqual(try model.body(for: id), "Русский 日本")
    }
    func testTenKilobyteNativeTypingIsBelowFiftyMillisecondsPerPress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try retainedModel(database: MeetDatabase(url: directory.appendingPathComponent("meet.sqlite"))), id = UUID()
        let text = String(repeating: "Meeting notes and decisions.\n", count: 370)
        XCTAssertGreaterThanOrEqual(text.utf8.count, 10_000)
        let (window, editor) = try await mount(model, id: id, text: text)
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        var milliseconds: [Double] = []
        for _ in 0..<30 {
            let start = CFAbsoluteTimeGetCurrent()
            editor.insertText("a", replacementRange: editor.selectedRange())
            model.autosave() // Includes capture/enqueue; disk I/O stays off the input path.
            window.contentView?.layoutSubtreeIfNeeded()
            milliseconds.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        let sorted = milliseconds.sorted()
        let mid = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        print("Notes 10 KB keypress median ms: \(median), max ms: \(sorted.last!)")
        XCTAssertLessThan(median, 50)
        try model.closeEditor()
    }
    func testTypedMarkdownKeepsSourceAndAppliesLiveHeadingAndBoldFonts() async throws {
        let model = try retainedModel(), id = UUID()
        let (window, editor) = try await mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        let markdown = "# Heading\n\n- List\n\n- [ ] Task\n\n**Bold** and `code`\n"
        editor.insertText(markdown, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.string, markdown)
        let headingFont = try XCTUnwrap(editor.textStorage?.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(headingFont.pointSize, MeetType.docH1.size, accuracy: 0.1)
        let boldRange = (markdown as NSString).range(of: "Bold")
        let boldFont = try XCTUnwrap(editor.textStorage?.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask))
        try model.closeEditor(); XCTAssertEqual(try model.body(for: id), markdown)
    }
    func testReturningToNotesLoadsSavedBodyBeforeCreatingNewEngine() async throws {
        let db = try MeetDatabase(url: nil), model = try retainedModel(database: db), id = UUID()
        let host = NSHostingView(rootView: AnyView(NotesTabContent(model: model, id: id)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let editor = try XCTUnwrap(findEditor(host))
        window.makeFirstResponder(editor)
        editor.insertText("Keep this text", replacementRange: NSRange(location: 0, length: 0))
        host.rootView = AnyView(Text("Transcript"))
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.cardID)
        let saved = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
        XCTAssertEqual(saved, "Keep this text")
        host.rootView = AnyView(NotesTabContent(model: model, id: id))
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try XCTUnwrap(findEditor(host)).string, "Keep this text")
        XCTAssertEqual(model.buffer, "Keep this text")
    }
    func testFormatShortcutsKeepMacTextEditingAndWindowShortcutsAvailable() {
        let expected: [(NotesFormatAction, Character, EventModifiers)] = [
            (.bold, "b", .command), (.italic, "i", .command), (.strikethrough, "x", [.command, .shift]),
            (.code, "m", [.command, .shift]), (.heading1, "1", [.command, .option]),
            (.heading2, "2", [.command, .option]), (.heading3, "3", [.command, .option]),
            (.bulletedList, "7", [.command, .shift]), (.numberedList, "9", [.command, .shift]), (.quote, "'", .command)
        ]
        XCTAssertEqual(expected.count, NotesFormatAction.allCases.count)
        for (action, key, modifiers) in expected {
            XCTAssertEqual(action.shortcut.character, key)
            XCTAssertEqual(action.modifiers, modifiers)
        }
    }
    func testEditorStaysReadOnlyUntilItsStorageObserverIsAttached() async throws {
        let model = try retainedModel(), id = UUID()
        let owner = UUID(); try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: id, document: page.document, text: ""))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findEditor(host))
        XCTAssertFalse(editor.isEditable)
        XCTAssertNil(model.cardID)
        for _ in 0..<10 where model.cardID == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.cardID, id)
        XCTAssertTrue(editor.isEditable)
        editor.insertText("Observed", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.buffer, "Observed")
    }
    func testMissingEngineReportsConnectionFailureAndDoesNotPretendToSave() async throws {
        let model = try retainedModel(), id = UUID()
        let owner = UUID(); try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        var state: NotesEditorConnection = .waiting
        let attachment = NotesEditorAttachment.AttachmentView(model: model, owner: owner, id: id, document: page.document,
            state: Binding(get: { state }, set: { state = $0 }), generation: 0)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        root.addSubview(attachment)
        let window = KeyWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        defer { attachment.stop(); window.close() }
        for _ in 0..<50 {
            if case .failed = state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed(let message) = state else { return XCTFail("Missing engine must produce a retryable error") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(model.cardID); XCTAssertFalse(model.isDirty)
    }
    private func connectionHost(_ model: NotesModel, page: NotesPage,
                                state: Binding<NotesEditorConnection>) -> (NSWindow, NSHostingView<NativeTextViewWrapper>, NotesEditorAttachment.AttachmentView) {
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(""),
            configuration: MeetMarkdownTheme.configuration(), documentId: page.id.uuidString,
            isEditable: false, isFocused: .constant(false)))
        let attachment = NotesEditorAttachment.AttachmentView(model: model, owner: page.owner, id: page.id,
            document: page.document, state: state, generation: 0)
        host.addSubview(attachment)
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host, attachment)
    }
    func testDeclinedAttachmentForCurrentOwnerFailsAndRetryRecovers() async throws {
        let model = try retainedModel(), id = UUID(), owner = UUID()
        try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        // A different native view is still observed: attach must really decline.
        let previous = NSTextView()
        XCTAssertTrue(try model.attach(previous, owner: owner, id: id, document: page.document))
        var state: NotesEditorConnection = .waiting
        let binding = Binding(get: { state }, set: { state = $0 })
        let (window, host, attachment) = connectionHost(model, page: page, state: binding)
        defer { attachment.stop(); window.close() }
        for _ in 0..<30 {
            if case .failed = state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed(let message) = state else { return XCTFail("Declined current attachment must offer retry") }
        XCTAssertFalse(message.isEmpty)
        let editor = try XCTUnwrap(findEditor(host))
        XCTAssertFalse(editor.isEditable)
        XCTAssertTrue(model.isAttached(to: previous, owner: owner, id: id, document: page.document))
        model.releaseEditor(owner: owner, id: id, document: page.document)
        state = .waiting
        attachment.update(owner: owner, id: id, document: page.document, state: binding, generation: 1)
        for _ in 0..<30 where state != .ready { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state, .ready)
        XCTAssertTrue(model.isAttached(to: editor, owner: owner, id: id, document: page.document))
        XCTAssertTrue(editor.isEditable)
        editor.insertText("Recovered", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.buffer, "Recovered")
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), "Recovered")
    }
    func testDeclinedStaleAttachmentDoesNotChangeConnectionStateOrNewPage() async throws {
        let model = try retainedModel(), oldID = UUID(), oldOwner = UUID()
        try model.mountPage(owner: oldOwner, id: oldID)
        let oldPage = try XCTUnwrap(model.page)
        var state: NotesEditorConnection = .waiting
        let (window, host, attachment) = connectionHost(model, page: oldPage,
            state: Binding(get: { state }, set: { state = $0 }))
        defer { attachment.stop(); window.close() }
        // Replace the page before the scheduled attachment callback executes.
        let currentID = UUID(), currentOwner = UUID()
        try model.mountPage(owner: currentOwner, id: currentID)
        let currentPage = try XCTUnwrap(model.page)
        let currentEditor = NSTextView()
        XCTAssertTrue(try model.attach(currentEditor, owner: currentOwner, id: currentID, document: currentPage.document))
        XCTAssertFalse(try model.attach(try XCTUnwrap(findEditor(host)), owner: oldOwner, id: oldID, document: oldPage.document))
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state, .waiting)
        XCTAssertEqual(model.page?.owner, currentOwner)
        XCTAssertTrue(model.isAttached(to: currentEditor, owner: currentOwner, id: currentID, document: currentPage.document))
    }
    func testConfigurationKeepsLiveMarkupAndEmptyPlaceholder() {
        let config = MeetMarkdownTheme.configuration()
        XCTAssertFalse(config.rawSourceMode)
        XCTAssertEqual(NotesEditorStyle.placeholder.string, "Write your notes…")
        XCTAssertEqual(NotesEmptyHints.hints.map(\.0), ["#", "-", "[ ]", "**", "`"])
        XCTAssertTrue(NoteTab.notesEnabled)
    }
}
