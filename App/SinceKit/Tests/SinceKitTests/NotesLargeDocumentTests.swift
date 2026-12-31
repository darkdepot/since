import XCTest
import SwiftUI
import AppKit
@testable import MarkdownEngine
@testable import MeetKit

/// A 1 MB note must open in the Notes tab without blocking the main thread
/// for seconds, and switching tabs must not rebuild the editor. Times the real
/// NotesEditor (TextKit 2 engine, Meet theme, fitsContent in a page ScrollView)
/// from mount to the end of the first layout and display pass.
///
/// Run: swift test --package-path MeetKit --filter NotesLargeDocumentTests
/// Prints open and tab-switch timings for diagnostics.
@MainActor final class NotesLargeDocumentTests: XCTestCase {
    private var databases: [MeetDatabase] = []
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }

    /// The QA note shape: 28 lines written by agent appends, about 40 KB each,
    /// prose with one bold word, one code span and one bare link per ~500 words.
    static func longLineNote(bytes: Int = 1_100_000) -> String {
        let words = ["decision", "follow-up", "roadmap", "встреча", "итоги", "owner", "api", "budget",
                     "timeline", "risk", "задача", "metrics", "review", "plan", "next", "steps", "agreed"]
        var lines: [String] = []
        var size = 0, index = 0
        while size < bytes {
            var line = lines.count % 7 == 0 ? "## Section \(lines.count)\n" : ""
            while line.utf8.count < bytes / 28 {
                switch index % 500 {
                case 100: line += "**important** "
                case 250: line += "`code` "
                case 400: line += "https://example.com/\(index) "
                default: line += words[index % words.count] + " "
                }
                index += 1
            }
            lines.append(line); size += line.utf8.count + 1
        }
        return lines.joined(separator: "\n")
    }

    /// The same size as many ordinary notes: short paragraphs, lists, tasks, headings.
    static func shortLineNote(bytes: Int = 1_100_000) -> String {
        var out = "", n = 0
        while out.utf8.count < bytes {
            switch n % 6 {
            case 0: out += "## Topic \(n)\n\n"
            case 1: out += "- Action item \(n) for **someone** with `code`\n"
            case 2: out += "- [ ] Task \(n) due Friday\n\n"
            default: out += "Meeting notes paragraph \(n): we agreed on the plan, discussed risks and next steps. Обсудили сроки.\n\n"
            }
            n += 1
        }
        return out
    }

    private func findEditor(_ root: NSView) -> NSTextView? {
        if let text = root as? NSTextView, text.delegate is NativeTextViewCoordinator { return text }
        for view in root.subviews { if let text = findEditor(view) { return text } }
        return nil
    }

    /// The meeting page in miniature: a page ScrollView with a header and either the
    /// Notes tab or another tab. `keepsEditor` mirrors NoteScreen: once shown, the
    /// Notes tab stays mounted (hidden, zero height) behind the other tab.
    private struct Page: View {
        var model: NotesModel
        let id: UUID
        var showsNotes: Bool
        var keepsEditor: Bool
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Header").frame(height: 120)
                    if keepsEditor || showsNotes {
                        NotesTabContent(model: model, id: id, isActive: showsNotes)
                            .frame(height: showsNotes ? nil : 0, alignment: .top)
                            .clipped()
                            .opacity(showsNotes ? 1 : 0)
                    }
                    if !showsNotes { Text("Summary").frame(height: 400) }
                }.frame(width: 805)
            }.environment(\.meetReadingWidth, 709)
        }
    }

    private func time(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent(); body(); return (CFAbsoluteTimeGetCurrent() - start) * 1000
    }

    private func settle(_ host: NSView, turns: Int = 5) async throws {
        for _ in 0..<turns { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
    }

    private struct Measurement {
        let open: Double, back: Double, editor: NSTextView, window: NSWindow, host: NSHostingView<Page>, model: NotesModel, id: UUID
        var editorWasReused = true
    }

    /// Mounts the Notes tab and measures the blocking first pass, then switches to
    /// another tab and back `switches` times and keeps the worst switch-back.
    private func measure(_ text: String, keepsEditor: Bool, switches: Int = 3) async throws -> Measurement {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil); databases.append(db)
        let model = db.notesModel, id = UUID()
        try model.setBody(text, for: id)
        let host = NSHostingView(rootView: Page(model: model, id: id, showsNotes: false, keepsEditor: false))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.layoutSubtreeIfNeeded()
        let open = time {
            host.rootView = Page(model: model, id: id, showsNotes: true, keepsEditor: keepsEditor)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle(host, turns: 10)
        let first = try XCTUnwrap(findEditor(host))
        var back: Double = 0
        var reused = true
        for _ in 0..<switches {
            host.rootView = Page(model: model, id: id, showsNotes: false, keepsEditor: keepsEditor)
            try await settle(host)
            back = max(back, time {
                host.rootView = Page(model: model, id: id, showsNotes: true, keepsEditor: keepsEditor)
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            })
            try await settle(host)
            if findEditor(host) !== first { reused = false }
        }
        var result = Measurement(open: open, back: back, editor: try XCTUnwrap(findEditor(host)), window: window,
                                 host: host, model: model, id: id)
        result.editorWasReused = reused
        return result
    }

    func testOneMegabyteLongLineNoteOpensAndSwitchesBackQuickly() async throws {
        let text = Self.longLineNote()
        let result = try await measure(text, keepsEditor: true)
        defer { result.window.close() }
        print("Notes 1.1 MB/28 lines: open \(Int(result.open)) ms, switch back \(Int(result.back)) ms")
        XCTAssertEqual(result.editor.string.count, text.count)
        XCTAssertTrue(result.editorWasReused, "switching tabs must keep the same editor")
        // Debug (-Onone) builds style Markdown several times slower than Release;
        // The 300 ms budget applies to an optimized Release build.
        XCTAssertLessThan(result.open, 2500)
        XCTAssertLessThan(result.back, 300)
    }

    func testOneMegabyteShortLineNoteOpensAndSwitchesBackQuickly() async throws {
        let text = Self.shortLineNote()
        let result = try await measure(text, keepsEditor: true)
        defer { result.window.close() }
        print("Notes 1.1 MB/short lines: open \(Int(result.open)) ms, switch back \(Int(result.back)) ms")
        XCTAssertEqual(result.editor.string.count, text.count)
        XCTAssertTrue(result.editorWasReused)
        XCTAssertLessThan(result.open, 5000)
        XCTAssertLessThan(result.back, 300)
    }

    /// Without keep-alive (a document page, or a new page) the remount still avoids
    /// the full-document layout.
    func testRemountWithoutKeepAliveSkipsFullLayout() async throws {
        let result = try await measure(Self.longLineNote(), keepsEditor: false, switches: 1)
        defer { result.window.close() }
        print("Notes 1.1 MB/28 lines remount: open \(Int(result.open)) ms, remount \(Int(result.back)) ms")
        XCTAssertFalse(result.editorWasReused)
        XCTAssertLessThan(result.back, 2500)
    }

    /// Progressive layout ends with the same exact height a full layout measures, so
    /// the page's scroll extent is right once it settles; text is laid out in order.
    func testProgressiveLayoutCompletesWithExactHeight() async throws {
        let result = try await measure(Self.shortLineNote(bytes: 400_000), keepsEditor: true, switches: 0)
        defer { result.window.close() }
        let textView = try XCTUnwrap(result.editor as? NativeTextView)
        for _ in 0..<1000 where textView.isProgressiveLayoutActive {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(textView.isProgressiveLayoutActive, "progressive layout must reach the document end")
        let coordinator = try XCTUnwrap(textView.delegate as? NativeTextViewCoordinator)
        XCTAssertFalse(coordinator.isDeferredStylingActive, "the tail styled after load must be finished first")
        // The last heading is styled like the first one (it was outside the load-time prefix).
        let ns = textView.string as NSString
        let firstHeading = ns.range(of: "Topic")
        let lastHeading = ns.range(of: "Topic", options: .backwards)
        XCTAssertGreaterThan(lastHeading.location, NativeTextViewCoordinator.deferredStylingSliceLength * 4)
        let firstFont = try XCTUnwrap(textView.textStorage?.attribute(.font, at: firstHeading.location, effectiveRange: nil) as? NSFont)
        let lastFont = try XCTUnwrap(textView.textStorage?.attribute(.font, at: lastHeading.location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(lastFont.pointSize, firstFont.pointSize)
        XCTAssertGreaterThan(lastFont.pointSize, textView.baseFont.pointSize)
        let settled = textView.baseContentHeight
        let lineHeight = layoutBridgeDefaultLineHeight(for: textView.baseFont, using: textView.layoutBridge)
        let exact = textView.measuredBaseContentHeight(minimumHeight: lineHeight, forceFullLayout: true)
        XCTAssertEqual(settled, exact, accuracy: 1)
        XCTAssertGreaterThan(settled, 10_000)
    }

    /// While the tail is still being laid out, the reported height is an estimate of
    /// the whole document, never just the laid-out prefix (which would cut the page).
    func testHeightIsEstimatedWhileProgressive() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil); databases.append(db)
        let model = db.notesModel, id = UUID()
        try model.setBody(Self.shortLineNote(bytes: 600_000), for: id)
        let host = NSHostingView(rootView: Page(model: model, id: id, showsNotes: true, keepsEditor: true))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(findEditor(host) as? NativeTextView)
        XCTAssertTrue(textView.isProgressiveLayoutActive, "a 600 KB note lays out progressively")
        let laidOut = textView.progressiveLayoutMaxY
        let estimate = try XCTUnwrap(textView.progressiveEstimatedTextHeight)
        XCTAssertGreaterThan(estimate, laidOut * 5)
        XCTAssertGreaterThan(textView.baseContentHeight, laidOut * 5)
    }

    /// Ordinary notes keep the single full layout (no behaviour change below 50 K).
    func testSmallNoteLaysOutFullyAtOnce() async throws {
        let result = try await measure(Self.shortLineNote(bytes: 20_000), keepsEditor: true, switches: 0)
        defer { result.window.close() }
        let textView = try XCTUnwrap(result.editor as? NativeTextView)
        XCTAssertFalse(textView.isProgressiveLayoutActive)
    }

    /// A kept-alive editor behind another tab is hidden, not focused, and saved; it
    /// comes back with its text, typing and undo intact.
    func testHiddenEditorGivesUpFocusSavesAndKeepsUndo() async throws {
        let result = try await measure("Start", keepsEditor: true, switches: 0)
        defer { result.window.close() }
        let editor = result.editor
        result.window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        editor.insertText(" typed", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "Start typed")
        result.host.rootView = Page(model: result.model, id: result.id, showsNotes: false, keepsEditor: true)
        try await settle(result.host)
        XCTAssertTrue(editor.isHidden)
        XCTAssertFalse(result.window.firstResponder === editor, "typing must not land in a hidden note")
        XCTAssertEqual(try result.model.body(for: result.id), "Start typed")
        let saved = try await databases.last!.writer.read {
            try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [result.id.uuidString])
        }
        XCTAssertEqual(saved, "Start typed", "hiding the tab saves like leaving it did")
        result.host.rootView = Page(model: result.model, id: result.id, showsNotes: true, keepsEditor: true)
        try await settle(result.host)
        XCTAssertTrue(findEditor(result.host) === editor)
        XCTAssertFalse(editor.isHidden)
        result.window.makeFirstResponder(editor)
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "Start")
    }

    /// The real meeting page: leaving Notes saves without closing the editor, and
    /// coming back shows the same NSTextView with the typed text and caret.
    func testMeetingPageKeepsNotesEditorAcrossTabs() async throws {
        let db = try MeetDatabase(url: nil); databases.append(db)
        let record = try syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00", title: "Notes")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(record.start))
        model.selectedID = note.id; model.selectedTab = .notes
        let item = try XCTUnwrap(model.selectedNote)
        let host = NSHostingView(rootView: NotePageScreen(model: model, note: item))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 832),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        try await settle(host, turns: 20)
        let editor = try XCTUnwrap(findEditor(host))
        window.makeFirstResponder(editor)
        editor.insertText("Kept", replacementRange: editor.selectedRange())
        for tab in [NoteTab.summary, .transcript, .promises] {
            model.selectedTab = tab
            try await settle(host)
            XCTAssertNotNil(db.notesModel.page, "leaving Notes must not close the editor")
            XCTAssertTrue(editor.isHidden)
            let saved = try await db.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString])
            }
            XCTAssertEqual(saved, "Kept")
            model.selectedTab = .notes
            try await settle(host)
            XCTAssertTrue(findEditor(host) === editor, "\(tab) → Notes must reuse the editor")
            XCTAssertFalse(editor.isHidden)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
        }
        try db.notesModel.closeEditor()
    }
}
