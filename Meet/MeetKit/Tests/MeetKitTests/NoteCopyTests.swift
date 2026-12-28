import XCTest
import SwiftUI
import AppKit
import Combine
@testable import MeetKit

@MainActor final class NoteCopyTests: XCTestCase {
    func testEachTabReturnsOriginalTextAndUnavailableTabsNeverWrite() throws {
        let id = UUID()
        let raw = " \n# Summary\n\n![Image](https://example.com/a.png)\n"
        let summary = NoteSummary(id: id, body: raw, writtenAt: "2026-11-13T12:00:00.000Z")
        let transcript = TranscriptCopy(transcript: .ready("**Robin** · 01:23\nOriginal transcript"))
        XCTAssertEqual(NoteCopy(noteID: id, tab: .summary, summary: summary).text, raw)
        XCTAssertTrue(NoteCopy(noteID: id, tab: .summary, summary: summary).isAvailable)
        let copy = NoteCopy(noteID: id, tab: .transcript, transcript: transcript)
        var menuText: String?
        transcript.perform { menuText = $0 }
        XCTAssertEqual(copy.text, menuText)
        XCTAssertEqual(copy.text, "Robin · 01:23\nOriginal transcript")
        XCTAssertTrue(copy.isAvailable)
        let feedback = SummaryCopyFeedback()
        var writes: [String] = []
        for unavailable in [
            NoteCopy(noteID: id, tab: .summary),
            NoteCopy(noteID: id, tab: .summary, summary: .init(id: id, body: " \n\t", writtenAt: summary.writtenAt)),
            NoteCopy(noteID: id, tab: .notes),
            NoteCopy(noteID: id, tab: .transcript),
            NoteCopy(noteID: id, tab: .transcript, transcript: .init(transcript: .ready(""))),
            NoteCopy(noteID: id, tab: .transcript, transcript: .init(transcript: .ready("Cached"), error: "Cannot read"))
        ] {
            XCTAssertNil(unavailable.text)
            XCTAssertFalse(unavailable.isAvailable)
            unavailable.perform(feedback: feedback) { writes.append($0) }
        }
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(feedback.copied)
    }

    func testNotesCopyReadsUnsavedNativeTextAndPublishesWhitespaceAvailabilityChanges() throws {
        let db = try MeetDatabase(url: nil), id = UUID()
        let notes = NotesModel(database: db, now: Date.init, schedule: { _, _ in {} })
        try notes.setBody("Saved body", for: id)
        let editor = NSTextView()
        try notes.mountTestEditor(editor, to: id)
        let copy = NoteCopy(noteID: id, tab: .notes, notes: notes)
        XCTAssertEqual(copy.text, "Saved body")
        let initial = notes.hasCopyableText
        let subscription = ObservedValues { notes.hasCopyableText }
        let draft = " \n# Unsaved editor text\n"
        editor.textStorage?.setAttributedString(NSAttributedString(string: draft))
        XCTAssertTrue(notes.isDirty)
        XCTAssertEqual(copy.text, draft)
        XCTAssertTrue(copy.isAvailable)
        XCTAssertEqual(try db.notesModel.body(for: id), "Saved body", "Copy must not flush autosave")
        let feedback = SummaryCopyFeedback()
        var copied: String?
        copy.perform(feedback: feedback) { copied = $0 }
        XCTAssertEqual(copied, draft)
        XCTAssertTrue(feedback.copied)
        feedback.cancel()
        for text in [" \n\t", "x", ""] {
            editor.textStorage?.setAttributedString(NSAttributedString(string: text))
            XCTAssertTrue(copy.isAvailable)
            XCTAssertEqual(copy.text, text == "x" ? text : nil)
        }
        XCTAssertEqual([initial] + subscription.values, [true, false, true, false])
        XCTAssertNil(NoteCopy(noteID: UUID(), tab: .notes, notes: notes).text)
        try notes.closeEditor()
        XCTAssertFalse(copy.isAvailable)
    }

    func testNotesCopyPayloadKeepsWhitespaceRuleWhileButtonStaysEnabled() throws {
        let db = try MeetDatabase(url: nil), id = UUID()
        let notes = NotesModel(database: db, now: Date.init, schedule: { _, _ in {} })
        let editor = NSTextView()
        try notes.mountTestEditor(editor, to: id)
        let copy = NoteCopy(noteID: id, tab: .notes, notes: notes)
        // Preserve Foundation's existing whitespace rule, including zero-width space.
        let samples: [(String, Bool)] = [
            ("", false), (" \t\n\r", false), ("\u{00A0}\u{2003}\u{2028}", false),
            ("\u{00A0}# Unsaved draft\u{2003}\n", true), ("\u{200B}", false), ("\n\t", false)
        ]
        let initial = notes.hasCopyableText
        let subscription = ObservedValues { notes.hasCopyableText }
        var published: [Bool] { [initial] + subscription.values }
        for (text, expected) in samples {
            editor.textStorage?.setAttributedString(NSAttributedString(string: text))
            XCTAssertEqual(notes.hasCopyableText, expected)
            XCTAssertEqual(published.last, expected)
            XCTAssertEqual(notes.copyText(for: id), expected ? text : nil)
            XCTAssertTrue(copy.isAvailable, "R13 / S13: Notes Copy stays enabled for every ready page")
            XCTAssertEqual(copy.text, expected ? text : nil)
        }
        XCTAssertEqual(published, [false, true, false])
        XCTAssertEqual(try db.notesModel.body(for: id), "", "Checking either path must not flush autosave")
        try notes.closeEditor()
    }

    func testTranscriptAvailabilityAndRenderingStayLazy() throws {
        var formats = 0
        let copy = NoteCopy(noteID: UUID(), tab: .transcript,
            transcript: .init(transcript: .ready("Original"), formatTranscript: { _ in formats += 1; return "Formatted" }))
        XCTAssertTrue(copy.isAvailable)
        _ = try XCTUnwrap(ImageRenderer(content: NoteCopyButton(copy: copy)).cgImage)
        XCTAssertEqual(formats, 0)
        let feedback = SummaryCopyFeedback()
        var writes: [String] = []
        copy.perform(feedback: feedback) { writes.append($0) }
        XCTAssertEqual(formats, 1)
        XCTAssertEqual(writes, ["Formatted"])
        feedback.cancel()
    }

    func testTopBarCopyFollowsMoreAndUsesMeetButtonTokensOnEveryTab() throws {
        for tab in NoteTab.allCases {
            var frames: [String: CGRect] = [:]
            let view = MeetWindowTopBar(back: {}, copyTranscript: .init(transcript: .processing),
                copy: NoteCopy(noteID: UUID(), tab: tab))
                .frame(width: 960).environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            _ = try XCTUnwrap(ImageRenderer(content: view).cgImage)
            let copy = try XCTUnwrap(frames["note-copy"]), more = try XCTUnwrap(frames["note-more"])
            XCTAssertEqual(copy.height, 32)
            XCTAssertGreaterThan(copy.minX, more.maxX)
            XCTAssertEqual(copy.maxX, 948)
        }
        let normal = MeetButtonStyle(variant: .secondary, size: .sm).colors(.normal)
        XCTAssertEqual(normal.bg, .bgHover)
        XCTAssertEqual(normal.border, .borderStrong)
        XCTAssertEqual(MeetSize.iconMd, 16)
        XCTAssertEqual(MeetType.footnoteStrong.size, 14)
        XCTAssertEqual(MeetBorder.hairline, 0.5)
    }

    func testEmptyNotesRenderEnabledAndOtherEmptyTabsRenderDisabled() throws {
        let db = try MeetDatabase(url: nil), id = UUID(), notes = db.notesModel
        try notes.mountPage(owner: UUID(), id: id)
        let summary = NoteSummary(id: id, body: "# Summary", writtenAt: "2026-11-13T12:00:00.000Z")
        // The Promises tab has no Copy payload (always disabled).
        for tab in NoteTab.allCases where tab != .promises {
            let unavailable = NoteCopy(noteID: id, tab: tab, notes: notes)
            let available: NoteCopy
            if tab == .notes {
                try notes.closeEditor()
                try notes.setBody("Draft", for: id)
                try notes.mountPage(owner: UUID(), id: id)
                available = NoteCopy(noteID: id, tab: tab, notes: notes)
                let enabled = try bitmap(NoteCopyButton(copy: available))
                let disabled = try bitmap(NoteCopyButton(copy: available).disabled(true))
                try notes.closeEditor()
                try notes.setBody(" \n\t", for: id)
                try notes.mountPage(owner: UUID(), id: id)
                let whitespace = try bitmap(NoteCopyButton(copy: unavailable))
                XCTAssertEqual(differences(whitespace, enabled), 0)
                XCTAssertGreaterThan(differences(whitespace, disabled), 20)
            } else {
                available = NoteCopy(noteID: id, tab: tab, summary: summary, transcript: .init(transcript: .ready("Transcript")))
                let actual = try bitmap(NoteCopyButton(copy: unavailable))
                let disabled = try bitmap(NoteCopyButton(copy: available).disabled(true))
                let enabled = try bitmap(NoteCopyButton(copy: available))
                XCTAssertEqual(differences(actual, disabled), 0)
                XCTAssertGreaterThan(differences(actual, enabled), 20)
            }
        }
        try notes.closeEditor()
    }

    func testMountedNotesButtonStaysEnabledForUnsavedWhitespaceEdits() async throws {
        let db = try MeetDatabase(url: nil), id = UUID()
        let notes = NotesModel(database: db, now: Date.init, schedule: { _, _ in {} })
        let editor = NSTextView()
        try notes.mountTestEditor(editor, to: id)
        let host = NSHostingView(rootView: NoteCopyButton(copy: NoteCopy(noteID: id, tab: .notes, notes: notes))
            .environment(\.colorScheme, .dark).frame(width: 200, height: 60).background(MeetColor.bgMain.color))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 60)
        func capture() async throws -> NSBitmapImageRep {
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        let empty = try await capture()
        editor.textStorage?.setAttributedString(NSAttributedString(string: "Unsaved draft"))
        let enabled = try await capture()
        XCTAssertEqual(differences(empty, enabled), 0)
        editor.textStorage?.setAttributedString(NSAttributedString(string: " \n\t"))
        let whitespace = try await capture()
        XCTAssertEqual(differences(empty, whitespace), 0)
        editor.textStorage?.setAttributedString(NSAttributedString(string: "Another draft"))
        let reenabled = try await capture()
        XCTAssertEqual(differences(enabled, reenabled), 0)
        XCTAssertEqual(try db.notesModel.body(for: id), "", "Rendering Copy must not save the editor")
        try notes.closeEditor()
    }

    private func bitmap<V: View>(_ view: V) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view.environment(\.colorScheme, .dark)
            .frame(width: 200, height: 60).background(MeetColor.bgMain.color)).cgImage))
    }
    private func differences(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int {
        XCTAssertEqual(a.pixelsWide, b.pixelsWide)
        XCTAssertEqual(a.pixelsHigh, b.pixelsHigh)
        var changed = 0
        for y in 0..<min(a.pixelsHigh, b.pixelsHigh) { for x in 0..<min(a.pixelsWide, b.pixelsWide) {
            guard let first = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                  let second = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if max(abs(first.redComponent - second.redComponent), abs(first.greenComponent - second.greenComponent),
                   abs(first.blueComponent - second.blueComponent), abs(first.alphaComponent - second.alphaComponent)) > 2.0 / 255 {
                changed += 1
            }
        } }
        return changed
    }

    func testFeedbackIsCancelledByTabNoteAndDisappearInMountedButton() async throws {
        let state = CopyProbeState()
        let feedback = SummaryCopyFeedback()
        let host = NSHostingView(rootView: CopyFeedbackProbe(state: state, feedback: feedback))
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 60)
        func settle() async { for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
        await settle()
        feedback.perform("Text", write: { _ in })
        XCTAssertTrue(feedback.copied)
        state.tab = .notes
        await settle()
        XCTAssertFalse(feedback.copied)
        feedback.perform("Text", write: { _ in })
        state.id = UUID()
        await settle()
        XCTAssertFalse(feedback.copied)
        feedback.perform("Text", write: { _ in })
        state.visible = false
        await settle()
        XCTAssertFalse(feedback.copied)
    }
}

@MainActor private final class CopyProbeState: ObservableObject {
    @Published var id = UUID()
    @Published var tab = NoteTab.summary
    @Published var visible = true
}
private struct CopyFeedbackProbe: View {
    @ObservedObject var state: CopyProbeState
    let feedback: SummaryCopyFeedback
    var body: some View {
        if state.visible { NoteCopyButton(copy: NoteCopy(noteID: state.id, tab: state.tab), feedback: feedback) }
    }
}
