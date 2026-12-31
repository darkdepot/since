import XCTest
import SwiftUI
import AppKit
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class SummarySourceCopyTests: XCTestCase {
    private let raw = "# Heading\r\n\r\n👩🏽‍💻 e\u{301} Before[^b] after. [Plan][doc] Inline ![Tiny](tiny.png)\r\n\r\n![Схема \\(v2\\)][asset]\r\n\r\n[^a]: Alpha\r\n[^b]: Beta **strong**.\r\n    Second [Plan][doc].\r\n[asset]: https://example.com/a.png \"Title\"\r\n[doc]: /plan\r\n"

    func testPartialSelectionsRecoverOriginalLabelsLinksImagesAndIndentedFootnoteText() throws {
        let document = SummaryDisplay.document(raw), ns = document.markdown as NSString
        let ref = SummaryMarkup.reference(1)
        let noteBody = "Beta **strong**.\r\nSecond [Plan](/plan)."
        let cases: [(NSRange, String)] = [
            (ns.range(of: "👩🏽‍💻 e\u{301}"), "👩🏽‍💻 e\u{301}"),
            (ns.range(of: "Before" + ref + " after."), "Before[^b] after."),
            (NSRange(location: ns.range(of: ref).location + SummaryMarkup.refOpen.utf16.count, length: 1), "[^b]"),
            (ns.range(of: "[Plan](/plan)"), "[Plan][doc]"),
            (ns.range(of: "[Tiny](tiny.png)"), "![Tiny](tiny.png)"),
            (NSRange(location: ns.range(of: SummaryMarkup.imageFence).location, length: 1), "![Схема \\(v2\\)][asset]"),
            (ns.range(of: "Схема"), "Схема"),
            (ns.range(of: "v2"), "v2"),
            (ns.range(of: noteBody), "Beta **strong**.\r\n    Second [Plan][doc]."),
            (ns.range(of: "Alpha"), "Alpha")
        ]
        for (range, expected) in cases {
            XCTAssertNotEqual(range.location, NSNotFound)
            XCTAssertEqual(document.markdown(for: document.markdown, selection: range), expected)
        }
        XCTAssertEqual(document.markdown(for: document.markdown, selection: NSRange(location: 0, length: ns.length)), raw)
        let start = ns.range(of: SummaryMarkup.notesFence).location
        let rest = NSRange(location: start + SummaryMarkup.notesFence.utf16.count, length: ns.length - start - SummaryMarkup.notesFence.utf16.count)
        let close = ns.range(of: SummaryMarkup.notesFence, range: rest)
        let end = NSMaxRange(ns.lineRange(for: close))
        XCTAssertEqual(document.markdown(for: document.markdown, selection: NSRange(location: start, length: end - start)),
                       "[^b]: Beta **strong**.\r\n    Second [Plan][doc].\r\n")
    }

    func testRawDelimiterCollisionsCodeAndAppendedSegmentsKeepTheirOriginalSourcePositions() throws {
        let sentinel = SummaryMarkup.refOpen + "9" + SummaryMarkup.refClose
        let code = "`" + sentinel + "`"
        let source = "Literal " + sentinel + " and " + code + "\n\nCurrent[^new]\n[^new]: New\n\n---\n**Earlier summary (old)**\nOld[^old]\n[^old]: Old note"
        let document = SummaryDisplay.document(source), ns = document.markdown as NSString
        // Delimiters in code contain invisible escape bytes only in the display.
        let codeStart = ns.range(of: "`").location
        let codeEnd = ns.range(of: "`", range: NSRange(location: codeStart + 1, length: ns.length - codeStart - 1)).location
        XCTAssertNotEqual(codeEnd, NSNotFound)
        XCTAssertEqual(document.markdown(for: document.markdown, selection: NSRange(location: codeStart, length: codeEnd - codeStart + 1)), code)
        let old = ns.range(of: "Old" + SummaryMarkup.reference(1))
        XCTAssertEqual(document.markdown(for: document.markdown, selection: old), "Old[^old]")
        XCTAssertEqual(document.markdown(for: document.markdown, selection: NSRange(location: 0, length: ns.length)), source)
    }

    func testInvalidOrStaleDisplayBindingsDoNotProduceClipboardRepresentations() async throws {
        let document = SummaryDisplay.document(raw)
        let decomposed = SummaryDisplay.document("e\u{301}")
        XCTAssertNil(decomposed.markdown(for: "é", selection: NSRange(location: 0, length: 1)),
                     "A canonically equal string with different UTF-8 bytes is a different source-map binding")
        XCTAssertNil(document.markdown(for: "Changed", selection: NSRange(location: 0, length: 3)))
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 1),
                      NSRange(location: document.markdown.utf16.count + 1, length: 1), NSRange(location: 0, length: Int.max)] {
            XCTAssertNil(document.markdown(for: document.markdown, selection: range))
        }
        let (window, editor) = try await mount(document)
        defer { window.close() }
        editor.string = "Changed"
        editor.setSelectedRange(NSRange(location: 0, length: 7))
        XCTAssertNil(editor.markdownSelectionRepresentations())
    }

    func testEveryClipboardFlavorUsesTheSameRestoredSourceForWholeAndPartialSelections() async throws {
        let document = SummaryDisplay.document(raw), ns = document.markdown as NSString
        let (window, editor) = try await mount(document)
        defer { window.close() }
        for (range, expected) in [
            (NSRange(location: 0, length: ns.length), raw),
            (ns.range(of: "Before" + SummaryMarkup.reference(1) + " after."), "Before[^b] after."),
            (NSRange(location: ns.range(of: SummaryMarkup.imageFence).location, length: 1), "![Схема \\(v2\\)][asset]"),
            (ns.range(of: "[Plan](/plan)"), "[Plan][doc]")
        ] {
            editor.setSelectedRange(range)
            let actual = try XCTUnwrap(editor.markdownSelectionRepresentations())
            let escaped = expected.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let expectedHTML = "<html><head><meta charset=\"utf-8\"></head><body><pre>\(escaped)</pre></body></html>"
            let expectedFlavors: [NSPasteboard.PasteboardType: Data] = [.string: Data(expected.utf8), MarkdownPasteboardWriter.markdownType: Data(expected.utf8), .html: Data(expectedHTML.utf8)]
            XCTAssertEqual(Set(editor.writablePasteboardTypes), Set(actual.keys))
            XCTAssertEqual(Set(actual.keys), Set([.string, .html, .rtf, MarkdownPasteboardWriter.markdownType, NSPasteboard.PasteboardType("com.apple.webarchive")]))
            for type in [NSPasteboard.PasteboardType.string, MarkdownPasteboardWriter.markdownType, .html] {
                XCTAssertEqual(actual[type], expectedFlavors[type], type.rawValue)
            }
            let actualRTF = try NSAttributedString(data: XCTUnwrap(actual[.rtf]), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
            XCTAssertEqual(actualRTF.string.replacingOccurrences(of: "\r\n", with: "\n"), expected.replacingOccurrences(of: "\r\n", with: "\n"))
            XCTAssertFalse(actualRTF.string.contains("\u{FFFC}"))
            let web = NSPasteboard.PasteboardType("com.apple.webarchive")
            let actualWeb = try PropertyListSerialization.propertyList(from: XCTUnwrap(actual[web]), format: nil) as? NSDictionary
            let resource = try XCTUnwrap(actualWeb?["WebMainResource"] as? NSDictionary)
            XCTAssertEqual(resource["WebResourceData"] as? Data, Data(expectedHTML.utf8))
            for type in [NSPasteboard.PasteboardType.string, .html, MarkdownPasteboardWriter.markdownType] {
                let string = String(decoding: try XCTUnwrap(actual[type]), as: UTF8.self)
                XCTAssertFalse(string.contains("%%meet-summary-"))
                XCTAssertFalse(string.contains("\u{FFFC}"))
                XCTAssertFalse(string.contains(Data("https://example.com/a.png".utf8).base64EncodedString()))
            }
        }
    }

    func testNotesStillUsesItsRawEditorSourceAndOriginalCopyGrammar() async throws {
        let database = try MeetDatabase(url: nil), id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(database.notesModel, id: id, text: raw)
        defer { window.close() }
        let native = try XCTUnwrap(editor as? NativeTextView)
        XCTAssertNil(native.configuration.selectionCopySource)
        native.setSelectedRange(NSRange(location: 0, length: raw.utf16.count))
        let actual = try XCTUnwrap(native.markdownSelectionRepresentations())
        XCTAssertEqual(actual[.string], Data(raw.utf8))
        XCTAssertEqual(actual[.html], MarkdownPasteboardWriter.representations(markdown: raw, extensions: MeetMarkdownTheme.configuration().extensions)[.html])
        try database.notesModel.closeEditor()
        XCTAssertEqual(try database.notesModel.body(for: id), raw)
    }

    func testWikiLinkDisplayTransformKeepsWholeSourceAndPartialNamesCopyable() async throws {
        let source = "Before [[Пример|opaque-id]] after[^n].\n\n[^n]: Note"
        let document = SummaryDisplay.document(source)
        let (window, editor) = try await mount(document)
        defer { window.close() }
        XCTAssertTrue(editor.string.contains("[[Пример]]"))
        for (range, expected) in [(NSRange(location: 0, length: editor.string.utf16.count), source),
                                  ((editor.string as NSString).range(of: "Пример"), "Пример"),
                                  ((editor.string as NSString).range(of: "[[Пример]]"), "[[Пример|opaque-id]]")] {
            editor.setSelectedRange(range)
            XCTAssertEqual(editor.markdownSelectionRepresentations()?[.string], Data(expected.utf8))
        }
    }

    private func mount(_ document: SummaryDisplayDocument) async throws -> (NSWindow, NativeTextView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(document.markdown),
            configuration: SummaryMarkdownTheme.configuration(copySource: document),
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size, isEditable: false)
            .frame(width: 700, height: 900))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 900), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        return (window, try XCTUnwrap(NotesEditorTests().findEditor(host) as? NativeTextView))
    }
}
