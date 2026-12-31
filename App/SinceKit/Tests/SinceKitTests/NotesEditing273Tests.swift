import XCTest
import SwiftUI
import AppKit
@testable import MarkdownEngine
@testable import MeetKit

extension NotesEditorTests {
    private func type273(_ text: String, in editor: NSTextView) async throws {
        for character in text {
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func test273WordsAndEnterUndoSeparatelyAndRedoAfterAutosave() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
        let (window, editor) = try await mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        try XCTUnwrap(editor as? NativeTextView).typingUndoTime = { 0 }
        try await type273("first second", in: editor)
        model.autosave()
        let document = model.page?.document
        let undo = try XCTUnwrap(editor.undoManager)
        undo.undo()
        XCTAssertEqual(editor.string, "first ")
        undo.redo()
        XCTAssertEqual(editor.string, "first second")
        XCTAssertEqual(model.page?.document, document)
        // Enter and the next character are separate native input events.
        editor.insertNewline(nil)
        try await Task.sleep(for: .milliseconds(5))
        try await type273("third", in: editor)
        undo.undo()
        XCTAssertEqual(editor.string, "first second\n")
        undo.undo()
        XCTAssertEqual(editor.string, "first second")
        undo.redo(); undo.redo()
        XCTAssertEqual(editor.string, "first second\nthird")
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), "first second\nthird")
    }

    func test273TypingPauseCreatesUndoBoundary() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (window, editor) = try await mount(model, id: UUID())
        defer { window.close() }
        window.makeFirstResponder(editor)
        var inputTime: TimeInterval = 0
        try XCTUnwrap(editor as? NativeTextView).typingUndoTime = { inputTime }
        try await type273("before", in: editor)
        inputTime += 0.85
        try await type273("after", in: editor)
        let undo = try XCTUnwrap(editor.undoManager)
        undo.undo(); XCTAssertEqual(editor.string, "before")
        undo.redo(); XCTAssertEqual(editor.string, "beforeafter")
        try model.closeEditor()
    }

    func test273BareTaskShortcutsBecomeCanonicalMarkdownAndCheckboxes() async throws {
        for (shortcut, canonical) in [("[ ] ", "- [ ] "), ("[x] ", "- [x] "), ("[X] ", "- [X] "), ("- [ ] ", "- [ ] ")] {
            let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
            let (window, editor) = try await mount(model, id: id)
            defer { window.close() }
            window.makeFirstResponder(editor)
            try await type273(shortcut + "задача", in: editor)
            XCTAssertEqual(editor.string, canonical + "задача")
            editor.insertNewline(nil)
            XCTAssertEqual(editor.string, canonical + "задача\n- [ ] ")
            // Leave the first line's syntax, then inspect the real renderer.
            try await Task.sleep(for: .milliseconds(10))
            let layout = try XCTUnwrap(editor.textLayoutManager)
            layout.ensureLayout(for: layout.documentRange)
            var states: [Bool] = []
            layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
                if let fragment = fragment as? MarkdownTextLayoutFragment {
                    for marker in fragment.listMarkerDecorations(at: fragment.layoutFragmentFrame.origin) {
                        if case .checkbox(let checked) = marker.kind { states.append(checked) }
                    }
                }
                return true
            }
            XCTAssertEqual(states.first, canonical.lowercased().contains("[x]"))
            try model.closeEditor()
            XCTAssertEqual(try model.body(for: id), canonical + "задача\n- [ ] ")
        }
    }
}

extension NotesEditorTests {
    func test273FormatAndPasteAreSeparateUndoSteps() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (window, editor) = try await mount(model, id: UUID())
        defer { window.close() }
        window.makeFirstResponder(editor)
        try XCTUnwrap(editor as? NativeTextView).typingUndoTime = { 0 }
        try await type273("hello", in: editor)
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(model.format(.bold))
        try await Task.sleep(for: .milliseconds(5))
        let undo = try XCTUnwrap(editor.undoManager)
        undo.undo(); XCTAssertEqual(editor.string, "hello")
        undo.redo(); XCTAssertEqual(editor.string, "**hello**")
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        try await Task.sleep(for: .milliseconds(5))
        try await type273("a", in: editor)
        // Plain-text paste enters NSTextView through this same insertion path.
        editor.insertText(" pasted", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(5))
        try await type273("b", in: editor)
        undo.undo(); XCTAssertEqual(editor.string, "**hello**a pasted")
        undo.undo(); XCTAssertEqual(editor.string, "**hello**a")
        undo.redo(); undo.redo(); XCTAssertEqual(editor.string, "**hello**a pastedb")
        try model.closeEditor()
    }

    func test273BareBoxesInProseAndCodeAreNotTaskShortcuts() async throws {
        for (prefix, suffix) in [("prose ", ""), ("```\n", "\n```"), ("    ", "")] {
            let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
            let (window, editor) = try await mount(model, id: id, text: prefix + suffix)
            defer { window.close() }
            window.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: (prefix as NSString).length, length: 0))
            try await type273("[ ] task", in: editor)
            XCTAssertEqual(editor.string, prefix + "[ ] task" + suffix)
            try model.closeEditor()
        }
    }
}

extension NoteCopyTests {
    func test273EmptyAndWhitespaceNotesCopyNeverWriteOrShowFeedback() throws {
        let db = try MeetDatabase(url: nil), notes = db.notesModel, id = UUID(), editor = NSTextView()
        try notes.mountTestEditor(editor, to: id)
        let copy = NoteCopy(noteID: id, tab: .notes, notes: notes), feedback = SummaryCopyFeedback()
        var clipboard = "Existing clipboard"
        for text in ["", " \n\t", "", "Draft"] {
            editor.textStorage?.setAttributedString(NSAttributedString(string: text))
            XCTAssertTrue(copy.isAvailable)
            copy.perform(feedback: feedback) { clipboard = $0 }
            XCTAssertEqual(clipboard, text == "Draft" ? "Draft" : "Existing clipboard")
            XCTAssertEqual(feedback.copied, text == "Draft")
        }
        feedback.cancel()
        XCTAssertFalse(NoteCopy(noteID: UUID(), tab: .notes, notes: notes).isAvailable)
        try notes.closeEditor()
        XCTAssertFalse(copy.isAvailable)
    }
}

@MainActor final class NotesHints273Tests: XCTestCase {
    func testHintsRemainAtViewportBottomWithFifteenRowsAndScrolling() async throws {
        for height in [CGFloat(640), 832] {
            let db = try MeetDatabase(url: nil), id = UUID()
            var frames: [String: CGRect] = [:]
            let page = MeetNotePage(back: {}, fillsViewport: true, showsNotesHints: true) {
                VStack(spacing: 0) {
                    ForEach(0..<15) { index in Text("Link \(index)").frame(height: 56) }
                    NotesTabContent(model: db.notesModel, id: id)
                }
            }.environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let host = NSHostingView(rootView: page)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: height),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            func settle() async throws {
                for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            }
            try await settle()
            let original = try XCTUnwrap(frames["notes-hints"])
            XCTAssertEqual(original.maxY, height - 24, accuracy: 1)
            XCTAssertEqual(original.height, 20, accuracy: 1)
            XCTAssertEqual(original.midX, 640, accuracy: 1)
            func outerScroll(_ root: NSView) -> NSScrollView? {
                if let scroll = root as? NSScrollView { return scroll }
                return root.subviews.compactMap { outerScroll($0) }.first
            }
            let scroll = try XCTUnwrap(outerScroll(host))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
            XCTAssertEqual(try XCTUnwrap(frames["notes-hints"]), original)
            try db.notesModel.closeEditor()
        }
    }
}

extension NotesHints273Tests {
    func testPageObservesEmptyEditorAcrossTypingUndoAndTabChangesInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let db = try MeetDatabase(url: nil)
            let record = try syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00", title: "Notes")
            let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
            model.selectedID = note.id; model.selectedTab = .notes
            let item = try XCTUnwrap(model.selectedNote)
            var frames: [String: CGRect] = [:]
            let page = NotePageScreen(model: model, note: item)
                .environment(\.colorScheme, scheme).environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let host = NSHostingView(rootView: page)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 832),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            func settle() async throws {
                for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            }
            try await settle()
            XCTAssertNotNil(frames["notes-hints"])
            let editor = try XCTUnwrap(NotesEditorTests().findEditor(host))
            editor.insertText("Draft", replacementRange: editor.selectedRange())
            try await settle()
            XCTAssertNil(frames["notes-hints"])
            editor.undoManager?.undo()
            try await settle()
            XCTAssertEqual(editor.string, "")
            XCTAssertNotNil(frames["notes-hints"])
            model.selectedTab = .transcript
            try await settle()
            XCTAssertNil(frames["notes-hints"])
            model.selectedTab = .notes
            try await settle()
            XCTAssertNotNil(frames["notes-hints"])
            try db.notesModel.closeEditor()
        }
    }

    func testClickBelowShortNoteAndDocumentFocusesEndOfText() async throws {
        let initial = "Line one\nLine two\nLine three"
        func click(_ window: NSWindow, at point: NSPoint) throws {
            let now = ProcessInfo.processInfo.systemUptime
            let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: now, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: now + 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            if let target = window.contentView?.hitTest(point) {
                if target.acceptsFirstResponder { window.makeFirstResponder(target) }
                window.postEvent(up, atStart: false); target.mouseDown(with: down)
            }
        }
        for isDocument in [false, true] {
            for height in [CGFloat(640), 900] {
                let db = try MeetDatabase(url: nil), record = try syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00", title: "Short")
                let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
                let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
                model.selectedID = note.id; model.selectedTab = .notes
                let item = try XCTUnwrap(model.selectedNote)
                let root: AnyView
                if isDocument {
                    let doc = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: initial)
                    model.openDocument(doc.id)
                    root = AnyView(DocumentPageScreen(model: model, page: try XCTUnwrap(model.documentPage), note: item))
                } else {
                    try db.notesModel.setBody(initial, for: note.id)
                    root = AnyView(NotePageScreen(model: model, note: item))
                }
                let (window, host) = MeetUITestHelpers.makeWindow(rootView: root.frame(width: 1280, height: height), width: 1280, height: height)
                defer { MeetUITestHelpers.tearDownWindow(window) }
                for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                let editor = try XCTUnwrap(NotesEditorTests().findEditor(host))
                let frame = editor.convert(editor.bounds, to: nil)
                try click(window, at: NSPoint(x: frame.minX + 18, y: frame.maxY - 12)); MeetUITestHelpers.drain(0.03)
                XCTAssertTrue(window.firstResponder === editor); XCTAssertLessThan(editor.selectedRange().location, (initial as NSString).length)
                window.makeFirstResponder(nil); MeetUITestHelpers.drain(0.02)
                try click(window, at: NSPoint(x: frame.midX, y: 12)); MeetUITestHelpers.drain(0.03)
                XCTAssertTrue(window.firstResponder === editor, "doc=\(isDocument) h=\(height)")
                XCTAssertEqual(editor.selectedRange(), NSRange(location: (initial as NSString).length, length: 0))
                XCTAssertEqual(editor.string, initial)
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "!", charactersIgnoringModifiers: "!", isARepeat: false, keyCode: 18)))
                MeetUITestHelpers.drain(0.03); XCTAssertEqual(editor.string, initial + "!")
                if !isDocument {
                    model.selectedTab = .transcript
                    for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                    window.makeFirstResponder(nil); try click(window, at: NSPoint(x: frame.midX, y: 12)); MeetUITestHelpers.drain(0.03)
                    XCTAssertFalse(window.firstResponder === editor)
                }
                try db.notesModel.closeEditor()
            }
        }
    }
}
