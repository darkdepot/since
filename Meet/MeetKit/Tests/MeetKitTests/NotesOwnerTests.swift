import XCTest
import SwiftUI
import AppKit
import CoreText
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class NotesOwnerTests: XCTestCase {
    func testBracketsAndRussianInputAreStoredExactlyAsTyped() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        let typed = "- [ ] задача"
        for character in typed { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        XCTAssertEqual(editor.string, typed)
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: id), typed)
    }
    func testAutomaticSubstitutionsAndCapitalizationAreDisabledPerEditor() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(model, id: id)
        defer { window.close() }
        window.makeFirstResponder(editor)
        XCTAssertEqual(editor.enabledTextCheckingTypes, 0)
        XCTAssertFalse(editor.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertEqual(editor.inlinePredictionType, .no)
        let typed = "тест \"цитата\" -- два  пробела"
        for character in typed { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(editor.string, typed)
        try model.closeEditor(); XCTAssertEqual(try model.body(for: id), typed)
    }
    func testNotesItalicAndBoldItalicCarryShearThroughTheRealTextKit2Renderer() async throws {
        for word in ["word", "слово"] {
            let forms: [(String, String, Bool)] = [
                ("*", "*", false), ("_", "_", false), ("***", "***", true),
                ("*outer **", "** outer*", true), ("**outer *", "* outer**", true)
            ]
            for (open, close, bold) in forms {
                let source = open + word + close + "\n\nTail"
                let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
                let (window, editor) = try await NotesEditorTests().mount(model, id: id, text: source)
                defer { window.close() }
                editor.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
                try await Task.sleep(for: .milliseconds(20))
                try assertTextKitItalic(editor, word: word, bold: bold)
                XCTAssertEqual(editor.string, source)
                try model.closeEditor()
                XCTAssertEqual(try model.body(for: id), source)
            }
        }
    }
    func testSummaryItalicAndBoldItalicUseTheSameShearedGlyphFontsAndRenderer() async throws {
        for word in ["x", "слово"] {
            for marker in ["*", "_", "***"] {
                let source = marker + word + marker + "\n\nTail"
                let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-13T09:00:00.000")
                let host = NSHostingView(rootView: SummaryDocument(summary: summary, signature: "Test")
                    .frame(width: 700, height: 300, alignment: .top).environment(\.colorScheme, .dark))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua); window.contentView = host
                defer { window.close() }
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                let editor = try XCTUnwrap(NotesEditorTests().findEditor(host))
                XCTAssertFalse(editor.isEditable)
                let original = editor.string
                try assertTextKitItalic(editor, word: word, bold: marker.count == 3)
                XCTAssertEqual(editor.string, original)
                XCTAssertEqual(summary.body, source)
            }
        }
    }
    func testItalicFontSynthesisIsOptInAndDoesNotShearANativeItalicFace() throws {
        func styledFont(_ family: String, shear: CGFloat?) throws -> NSFont {
            var config = MeetMarkdownTheme.configuration(); config.italicObliqueness = shear
            let text = NSMutableAttributedString(string: "***word***")
            for (range, attributes) in MarkdownASTStyler.styleAttributes(text: text.string, fontName: family,
                fontSize: MeetType.docBody.size, configuration: config) { text.addAttributes(attributes, range: range) }
            return try XCTUnwrap(text.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)
        }
        XCTAssertTrue(CTFontGetMatrix(try styledFont(MeetTypography.fontName, shear: nil)).isIdentity)
        let native = try styledFont("Helvetica", shear: 0.2)
        XCTAssertTrue(native.fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertTrue(native.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(CTFontGetMatrix(native).isIdentity, "A real italic face must not receive a second slant")
    }
    private func assertTextKitItalic(_ editor: NSTextView, word: String, bold: Bool,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let manager = try XCTUnwrap(editor.textLayoutManager, "The regression must use TextKit 2", file: file, line: line)
        let storage = try XCTUnwrap(editor.textStorage, file: file, line: line)
        let range = (editor.string as NSString).range(of: word)
        XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
        let font = try XCTUnwrap(storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont, file: file, line: line)
        XCTAssertEqual(CTFontGetMatrix(font).c, 0.2, accuracy: 0.0001, "Italic must live in the glyph font", file: file, line: line)
        XCTAssertEqual(font.fontDescriptor.symbolicTraits.contains(.bold), bold, file: file, line: line)
        XCTAssertNil(storage.attribute(.obliqueness, at: range.location, effectiveRange: nil), file: file, line: line)
        let italicInk = try editorInk(editor, manager: manager)
        // Change only the target run's font matrix. No text, marker visibility,
        // selection, layout geometry or separate attributed-string renderer changes.
        let upright = try XCTUnwrap(NSFont(descriptor: font.fontDescriptor.addingAttributes([.matrix: AffineTransform.identity]),
                                           size: font.pointSize), file: file, line: line)
        XCTAssertTrue(CTFontGetMatrix(upright).isIdentity, file: file, line: line)
        storage.addAttribute(.font, value: upright, range: range)
        let uprightInk = try editorInk(editor, manager: manager)
        XCTAssertNotEqual(italicInk, uprightInk, "The mounted TextKit 2 editor must draw slanted ink", file: file, line: line)
    }
    private func editorInk(_ editor: NSTextView, manager: NSTextLayoutManager) throws -> Data {
        manager.invalidateLayout(for: manager.documentRange)
        manager.ensureLayout(for: manager.documentRange)
        editor.layoutSubtreeIfNeeded(); editor.needsDisplay = true
        let bounds = NSRect(x: editor.bounds.minX, y: editor.bounds.minY, width: 200, height: min(40, editor.bounds.height))
        let bitmap = try XCTUnwrap(editor.oneXBitmapForCachingDisplay(in: bounds))
        let pixels = try XCTUnwrap(bitmap.bitmapData), count = bitmap.bytesPerRow * bitmap.pixelsHigh
        pixels.initialize(repeating: 0, count: count)
        editor.cacheDisplay(in: bounds, to: bitmap)
        return Data(bytes: pixels, count: count)
    }
    func testBodyTableParticipatesInTheExistingCardTextTransaction() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let from = UUID(), to = UUID()
        try model.setBody("source", for: from); try model.setBody("target", for: to)
        let editor = NSTextView(); editor.string = "source"
        try model.mountTestEditor(editor, to: from)
        editor.insertText(" pending", replacementRange: NSRange(location: 6, length: 0))
        try await model.changeCards { _, texts in try texts.move(from: from, to: to) }
        XCTAssertEqual(try model.body(for: to), "target\n\nsource pending")
        XCTAssertEqual(try model.body(for: from), "")
        XCTAssertNil(model.cardID)
        XCTAssertTrue(model === db.notesModel)
    }
    func testEmptyHintsStayAboveBottomPaddingAtBothWindowHeights() async throws {
        for height in [CGFloat(900), 1400] {
            let db = try MeetDatabase(url: nil), model = db.notesModel, id = UUID()
            var frames: [String: CGRect] = [:]
            let page = MeetNotePage(back: {}, fillsViewport: true, showsNotesHints: true) {
                VStack(alignment: .leading, spacing: .zero) {
                    MeetNoteHeader(title: "Note", date: "Nov 13 · 14:00 – 15:00", selectedTab: .constant(.notes))
                    NotesTabContent(model: model, id: id).padding(.top, MeetSpace.docContentTop)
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
            for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let hints = try XCTUnwrap(frames["notes-hints"])
            XCTAssertEqual(hints.maxY, height - MeetSpace.s300, accuracy: 1, "Window height \(height)")
        }
    }
}
