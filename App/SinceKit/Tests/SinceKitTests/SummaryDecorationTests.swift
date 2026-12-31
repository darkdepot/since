import XCTest
import SwiftUI
import AppKit
import CoreText
import ObjectiveC
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class SummaryDecorationTests: XCTestCase {
    func testSummaryUsesPrivateMarkupInsteadOfUnicodeAndOrdinaryLists() {
        let prepared = SummaryDisplay.prepare("Area m²[^why].\n\n[^why]: Explanation")
        XCTAssertTrue(prepared.contains("%%meet-summary-ref:1:meet-summary%%"))
        XCTAssertTrue(prepared.contains("%%meet-summary-notes%%"))
        XCTAssertFalse(prepared.contains("---"))
        XCTAssertTrue(prepared.contains("m²"))
    }

    func testOnlyStandaloneTopLevelImagesBecomePrivateBlocks() {
        for source in ["![Caption](https://example.com/a.png)",
                       "![Caption](https://example.com/a.png \"Title\")",
                       "![Caption][asset]\n\n[asset]: https://example.com/a.png"] {
            XCTAssertTrue(SummaryDisplay.prepare(source).contains("%%meet-summary-image%%"), source)
        }
        for source in ["Words ![Caption](url)", "- ![Caption](url)", "> ![Caption](url)",
                       "- Item\n  ![Caption](url)", "| A |\n| --- |\n| ![Caption](url) |",
                       "![Caption]()", "![Caption][missing]", "`![Caption](url)`",
                       "Text\n![Caption](url)", "![Caption](url)\nText"] {
            XCTAssertFalse(SummaryDisplay.prepare(source).contains("%%meet-summary-image%%"), source)
        }
    }
    func testReferenceAttributesAndActualLineHeightThroughTextKit2() async throws {
        let prepared = SummaryDisplay.prepare("Before[^n] after.\n\n[^n]: Explanation")
        let (window, editor) = try await mount(prepared)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        let number = (prepared as NSString).range(of: ":1:").location + 1
        let font = try XCTUnwrap(storage.attribute(.font, at: number, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.pointSize, 11)
        XCTAssertEqual((CTFontCopyVariation(font) as? [NSNumber: NSNumber])?[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue, 500)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: number, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textSecondary.color))
        XCTAssertEqual(storage.attribute(.baselineOffset, at: number, effectiveRange: nil) as? CGFloat, 8)
        let body = try XCTUnwrap(try fragments(editor).first)
        XCTAssertEqual(try XCTUnwrap(body.textLineFragments.first).typographicBounds.height, 24, accuracy: 0.1)
        let metrics = SummaryDecorationGeometry.reference()
        XCTAssertEqual(metrics.fontSize, 11); XCTAssertEqual(metrics.lineHeight, 14)
        XCTAssertEqual(metrics.weight, 500); XCTAssertEqual(metrics.baselineOffset, 8)
        XCTAssertEqual(metrics.paragraphLineHeight, 24)
    }

    func testFootnoteTypographyChipsAttachmentsAndRuleThroughTextKit2() async throws {
        let source = "Before[^n].\n\n[^n]: First `code` and [site](https://example.com).\n[^two]: Second note"
        let prepared = SummaryDisplay.prepare(source)
        let (window, editor) = try await mount(prepared)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage), fs = try fragments(editor)
        let decorations = fs.flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }
        let rule = try XCTUnwrap(decorations.first { $0.rule != nil })
        XCTAssertEqual(rule.rect.width, MeetLayout.content, accuracy: 0.1); XCTAssertEqual(rule.rect.height, 0.5)
        XCTAssertEqual(rule.rule?.color, NSColor(MeetColor.borderSubtle.color))
        XCTAssertEqual(rule.rule?.spacingBefore, 16); XCTAssertEqual(rule.rule?.spacingAfter, 12)
        let labels = decorations.filter { $0.label != nil }
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(labels.map { $0.label!.text }, ["1", "2"])
        let label = try XCTUnwrap(labels.first?.label)
        XCTAssertEqual(label.font.pointSize, 13); XCTAssertEqual(label.lineHeight, 18)
        XCTAssertEqual(label.columnWidth, 20); XCTAssertEqual(label.color, NSColor(MeetColor.textTertiary.color))
        XCTAssertEqual(labels.first?.rect.width, 20)
        for word in ["First", "Second"] {
            let index = (prepared as NSString).range(of: word).location
            let attrs = storage.attributes(at: index, effectiveRange: nil)
            XCTAssertEqual((attrs[.font] as? NSFont)?.pointSize, 14)
            XCTAssertEqual(attrs[.kern] as? CGFloat, -0.13)
            XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor(MeetColor.textSecondary.color))
            let paragraph = try XCTUnwrap(attrs[.paragraphStyle] as? NSParagraphStyle)
            XCTAssertEqual(paragraph.minimumLineHeight, 20); XCTAssertEqual(paragraph.maximumLineHeight, 20)
            XCTAssertEqual(paragraph.headIndent, 20)
        }
        XCTAssertEqual(labels[0].rect.minY - rule.rect.maxY, 12, accuracy: 0.5)
        XCTAssertEqual(labels[1].rect.minY - labels[0].rect.minY, 24, accuracy: 0.5)
        let chips = fs.flatMap { $0.inlineChipDecorations(at: $0.layoutFragmentFrame.origin) }
        XCTAssertEqual(chips.count, 2)
        var attachments: [NSTextAttachment] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let attachment = value as? NSTextAttachment {
                attachments.append(attachment)
                XCTAssertNil(storage.attribute(.link, at: range.location, effectiveRange: nil), "Return icon is decorative")
            }
        }
        XCTAssertEqual(attachments.count, 2)
        for attachment in attachments { XCTAssertEqual(attachment.bounds.size, CGSize(width: 14, height: 14)) }
        let body = try XCTUnwrap(fs.first)
        XCTAssertEqual(rule.rect.minY - body.layoutFragmentFrame.maxY, 16, accuracy: 0.5)
    }

    func testImageFrameCaptionAndWholeFrameHitAreaThroughTextKit2() async throws {
        for caption in ["Caption", "", " "] {
            let prepared = SummaryDisplay.prepare("![\(caption)](https://example.com/a.png \"Title\")\n\nAfter")
            let (window, editor) = try await mount(prepared)
            defer { window.close() }
            let decorations = try fragments(editor).flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }
            let frame = try XCTUnwrap(decorations.first { $0.placeholder != nil })
            let style = try XCTUnwrap(frame.placeholder), storage = try XCTUnwrap(editor.textStorage)
            XCTAssertEqual(frame.rect.size, CGSize(width: MeetLayout.content, height: 240))
            XCTAssertEqual(style.fillColor, NSColor(MeetColor.bgSurface.color)); XCTAssertEqual(style.borderColor, NSColor(MeetColor.borderSubtle.color))
            XCTAssertEqual(style.borderWidth, 0.5); XCTAssertEqual(style.cornerRadius, 7)
            XCTAssertEqual(style.iconSize, 24); XCTAssertNotNil(style.icon); XCTAssertEqual(style.iconColor, NSColor(MeetColor.textTertiary.color))
            XCTAssertEqual(style.captionGap, 8)
            XCTAssertEqual(storage.attribute(.link, at: frame.characterIndex, effectiveRange: nil) as? URL, URL(string: "https://example.com/a.png"))
            XCTAssertEqual(MarkdownExtensionGeometry.icon(in: frame.rect, size: style.iconSize),
                CGRect(x: frame.rect.midX - 12, y: frame.rect.midY - 12, width: 24, height: 24))
            for point in [CGPoint(x: frame.rect.minX + 1, y: frame.rect.minY + 1),
                          CGPoint(x: frame.rect.maxX - 1, y: frame.rect.maxY - 1),
                          CGPoint(x: frame.rect.midX, y: frame.rect.midY)] {
                let inView = CGPoint(x: point.x + editor.textContainerOrigin.x, y: point.y + editor.textContainerOrigin.y)
                XCTAssertEqual(editor.extensionLink(at: inView)?.link, "https://example.com/a.png")
                XCTAssertTrue(editor.isOverLink(at: inView), "Cursor and click must cover the entire frame")
            }
            let after = (prepared as NSString).range(of: "After").location
            let afterFragment = try XCTUnwrap(try fragments(editor).first { fragment in
                let start = editor.textContentStorage!.offset(from: editor.textContentStorage!.documentRange.location, to: fragment.rangeInElement.location)
                return start == after
            })
            if !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let index = (prepared as NSString).range(of: caption).location
                XCTAssertEqual((storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize, 14)
                XCTAssertEqual(storage.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat, -0.13)
                XCTAssertEqual(storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textTertiary.color))
                XCTAssertEqual(afterFragment.layoutFragmentFrame.minY - frame.rect.maxY, 8 + 20 + 12, accuracy: 0.5)
            } else {
                XCTAssertEqual(afterFragment.layoutFragmentFrame.minY - frame.rect.maxY, 12, accuracy: 0.5)
            }
        }
    }

    func testNativeChipClickReachesTheRealBrowserOpenBoundary() async throws {
        let url = URL(string: "https://example.com/docs")!
        let (window, editor) = try await mount(SummaryDisplay.prepare("[Docs](\(url.absoluteString))"))
        defer { window.close() }
        let fragment = try XCTUnwrap(try fragments(editor).first)
        let line = try XCTUnwrap(fragment.textLineFragments.first)
        let index = (line.attributedString.string as NSString).range(of: "Docs").location + 1
        let point = CGPoint(x: fragment.layoutFragmentFrame.minX + line.locationForCharacter(at: index).x + editor.textContainerOrigin.x,
                            y: fragment.layoutFragmentFrame.minY + line.typographicBounds.midY + editor.textContainerOrigin.y)
        XCTAssertTrue(editor.isOverLink(at: point))
        editor.setSelectedRange(NSRange(location: index, length: 0))
        let opens = try captureWorkspaceOpens { _ in try click(point, editor: editor, window: window) }
        XCTAssertEqual(opens, [url], "Positive control: the existing native chip mouseDown path opens the URL")
    }

    func testRealMouseClickOpensEveryPartOfTheImageFrameWithAnExistingSelection() async throws {
        let url = URL(string: "https://example.com/a.png?original=1#frame")!
        for caption in ["Caption", ""] {
            let (window, editor) = try await mount(SummaryDisplay.prepare("Before text.\n\n![\(caption)](\(url.absoluteString))\n\nAfter"))
            defer { window.close() }
            let frame = try XCTUnwrap(try fragments(editor).flatMap {
                $0.extensionDecorations(at: $0.layoutFragmentFrame.origin)
            }.first { $0.placeholder != nil })
            XCTAssertEqual(editor.textStorage?.attribute(.link, at: frame.characterIndex, effectiveRange: nil) as? URL, url)
            let originalSelection = NSRange(location: 0, length: 6)
            for point in [CGPoint(x: frame.rect.minX + 1, y: frame.rect.minY + 1),
                          CGPoint(x: frame.rect.maxX - 1, y: frame.rect.minY + 1),
                          CGPoint(x: frame.rect.midX, y: frame.rect.midY),
                          CGPoint(x: frame.rect.minX + 1, y: frame.rect.maxY - 1),
                          CGPoint(x: frame.rect.maxX - 1, y: frame.rect.maxY - 1)] {
                editor.setSelectedRange(originalSelection)
                let inView = point.applying(CGAffineTransform(translationX: editor.textContainerOrigin.x, y: editor.textContainerOrigin.y))
                let opens = try captureWorkspaceOpens { observed in
                    try click(inView, editor: editor, window: window, beforeUp: {
                        XCTAssertTrue(observed().isEmpty, "A press alone must not open the frame")
                    })
                }
                XCTAssertEqual(opens, [url], "Real click at \(point), caption=\(caption)")
                XCTAssertEqual(editor.selectedRange(), originalSelection, "Navigation preserves the pre-click selection")
            }
        }
    }

    func testImageFramePressCancelsOnOutsideReleaseDragAndStaleLink() async throws {
        let (window, editor) = try await mount(SummaryDisplay.prepare("![Caption](https://example.com/a.png)"))
        defer { window.close() }
        let frame = try XCTUnwrap(try fragments(editor).flatMap {
            $0.extensionDecorations(at: $0.layoutFragmentFrame.origin)
        }.first { $0.placeholder != nil })
        let center = CGPoint(x: frame.rect.midX + editor.textContainerOrigin.x,
                             y: frame.rect.midY + editor.textContainerOrigin.y)
        for cancellation in ["outside", "drag", "stale"] {
            let opens = try captureWorkspaceOpens { _ in
                var release = center
                if cancellation == "outside" { release.x += frame.rect.width }
                try click(center, release: release, editor: editor, window: window, beforeUp: {
                    if cancellation == "drag" {
                        editor.mouseDragged(with: try self.mouseEvent(.leftMouseDragged, at: CGPoint(x: center.x + 30, y: center.y), editor: editor, window: window))
                    }
                    if cancellation == "stale" { editor.textStorage?.removeAttribute(.link, range: NSRange(location: frame.characterIndex, length: 1)) }
                })
            }
            XCTAssertTrue(opens.isEmpty, "Canceled \(cancellation) gesture must not open any URL")
        }
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, editor: NativeTextView, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
    }

    private func click(_ point: CGPoint, release: CGPoint? = nil, editor: NativeTextView, window: NSWindow, beforeUp: () throws -> Void = {}) throws {
        // The unchanged chip path enters AppKit's tracking loop. Supply up for
        // that loop, then dispatch it ourselves only if AppKit left it queued.
        NSApp.postEvent(try mouseEvent(.leftMouseUp, at: release ?? point, editor: editor, window: window), atStart: true)
        editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: point, editor: editor, window: window))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
            try beforeUp()
            editor.mouseUp(with: up)
        }
    }

    /// Observe the real external-open boundary without launching a browser.
    /// The editor, coordinator, attributes and mouse handling are unmodified.
    private func captureWorkspaceOpens(_ action: (() -> [URL]) throws -> Void) throws -> [URL] {
        let method = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")))
        var urls: [URL] = []
        let block: @convention(block) (NSWorkspace, NSURL) -> Bool = { _, url in
            urls.append(url as URL); return true
        }
        let replacement = imp_implementationWithBlock(block)
        let original = method_setImplementation(method, replacement)
        defer { method_setImplementation(method, original); imp_removeBlock(replacement) }
        try action { urls }
        return urls
    }

    func testSourceSentinelsLiteralDigitsRulesAndNotesDoNotAcquireSummaryStyles() async throws {
        let literal = "m²\n\n---\n\n1. Ordinary list\n\n" + SummaryMarkup.refOpen + "9" + SummaryMarkup.refClose +
            "\n\n" + SummaryMarkup.imageFence + "\ncaption\n" + SummaryMarkup.imageFence
        let prepared = SummaryDisplay.prepare(literal)
        XCTAssertTrue(prepared.contains("\\%%meet-summary-ref:"))
        let (window, editor) = try await mount(prepared)
        defer { window.close() }
        XCTAssertTrue(try fragments(editor).flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }.isEmpty)
        let storage = try XCTUnwrap(editor.textStorage)
        var visible = ""
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
            if (attrs[.font] as? NSFont)?.pointSize ?? 0 > 1, (attrs[.foregroundColor] as? NSColor) != .clear {
                visible += (prepared as NSString).substring(with: range)
            }
        }
        XCTAssertTrue(visible.contains(SummaryMarkup.refOpen + "9" + SummaryMarkup.refClose))
        XCTAssertTrue(visible.contains(SummaryMarkup.imageFence))
        let source = "Text[^n] ![inline](url)\n\n![Caption](url)\n\n[^n]: Note"
        let (notesWindow, notesEditor) = try await mount(source, configuration: MeetMarkdownTheme.configuration(), editable: true)
        defer { notesWindow.close() }
        XCTAssertEqual(notesEditor.string, source)
        XCTAssertEqual(MeetMarkdownTheme.configuration().extensions.count, 1)
        XCTAssertEqual(SummaryMarkdownTheme.configuration().extensions.count, 4)
        XCTAssertTrue(try fragments(notesEditor).flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }.isEmpty)
        let noteStorage = try XCTUnwrap(notesEditor.textStorage)
        noteStorage.enumerateAttribute(.baselineOffset, in: NSRange(location: 0, length: noteStorage.length)) { value, _, _ in XCTAssertNil(value) }
    }


    func testPrivateDelimitersInsideCodeAndFootnoteCodeCannotEscapeTheirLiteralContext() async throws {
        let forgedImage = "%%meet-summary-image%% aHR0cHM6Ly9leGFtcGxlLmNvbS9mYWtl\nFake\n%%meet-summary-image%%"
        let forgedNote = "%%meet-summary-notes%% 99 first\nForged\n%%meet-summary-notes%%"
        for source in ["```\n" + forgedImage + "\n```", "~~~~\n" + forgedImage + "\n~~~~",
                       "Read[^n]\n\n[^n]: Code:\n    ```\n    " + forgedNote.replacingOccurrences(of: "\n", with: "\n    ") + "\n    ```"] {
            let prepared = SummaryDisplay.prepare(source)
            let (window, editor) = try await mount(prepared)
            defer { window.close() }
            let decorations = try fragments(editor).flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }
            XCTAssertTrue(decorations.allSatisfy { $0.placeholder == nil })
            XCTAssertEqual(decorations.filter { $0.label != nil }.count, source.hasPrefix("Read") ? 1 : 0)
            XCTAssertTrue(prepared.replacingOccurrences(of: "\u{2060}", with: "").contains(source.hasPrefix("Read") ? forgedNote : forgedImage))
        }
    }

    func testPureBlockGeometryUsesTheSamePresentationAsTheRenderer() throws {
        let extensions = SummaryMarkdownTheme.configuration().extensions
        let note = try XCTUnwrap(extensions.first { $0.id == "meet-summary-footnotes" }?.blockPresentation(info: "1 first"))
        let n = MarkdownExtensionGeometry.block(presentation: note, hasContent: true, hiddenHeight: 0.1)
        XCTAssertEqual(n.openingHeight, 0.5); XCTAssertEqual(n.spacingBefore, 16); XCTAssertEqual(n.openingGap, 12)
        XCTAssertEqual(n.textIndent, 20); XCTAssertEqual(n.spacingAfter, 4)
        let label = try XCTUnwrap(note.label)
        XCTAssertEqual(MarkdownExtensionGeometry.label(line: CGRect(x: 0, y: 28.5, width: 700, height: 20), style: label),
            CGRect(x: 0, y: 28.5, width: 20, height: 18))
        let encoded = Data("https://example.com/a.png".utf8).base64EncodedString()
        let image = try XCTUnwrap(extensions.first { $0.id == "meet-summary-image" }?.blockPresentation(info: encoded))
        let i = MarkdownExtensionGeometry.block(presentation: image, hasContent: true, hiddenHeight: 0.1)
        XCTAssertEqual(i.openingHeight, 240); XCTAssertEqual(i.openingGap, 8); XCTAssertEqual(i.spacingAfter, 12)
        XCTAssertEqual(MarkdownExtensionGeometry.block(presentation: image, hasContent: false, hiddenHeight: 0.1).openingGap, 0)
        let placeholder = try XCTUnwrap(image.placeholder)
        XCTAssertEqual(MarkdownExtensionGeometry.placeholder(width: 420, style: placeholder), CGRect(x: 0, y: 0, width: 420, height: 240))
        XCTAssertEqual(MarkdownExtensionGeometry.icon(in: CGRect(x: 0, y: 0, width: 700, height: 240), size: 24),
            CGRect(x: 338, y: 108, width: 24, height: 24))
    }

    func testStorageAndCopyKeepAgentMarkdownWhileSummaryUsesDisplayMarkup() async throws {
        let raw = "Read[^a]\n\n![Caption](https://example.com/a.png)\n\n[^a]: Explanation"
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("summary-display-copy", "2026-11-10T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
        let summary = try await db.setSummary(id: note.id, markdown: raw)
        XCTAssertEqual(summary.body, raw)
        XCTAssertNotEqual(SummaryDisplay.prepare(summary.body), raw)
        let copy = NoteCopy(noteID: note.id, tab: .summary, summary: summary)
        let feedback = SummaryCopyFeedback()
        var copied: String?
        copy.perform(feedback: feedback) { copied = $0 }
        feedback.cancel()
        XCTAssertEqual(copied, raw)
        XCTAssertEqual(try db.summary(note.id)?.body, raw)
    }


    func testDefinitionsOnTheNextLineDoNotTurnStandaloneImagesIntoInlineLinks() {
        for source in ["![Caption][asset]\n[asset]: https://example.com/a.png",
                       "![Caption](https://example.com/a.png)\n[^note]: A note"] {
            XCTAssertTrue(SummaryDisplay.prepare(source).contains(SummaryMarkup.imageFence), source)
        }
        XCTAssertFalse(SummaryDisplay.prepare("![Caption]( \"Title\")").contains(SummaryMarkup.imageFence))
    }

    func testFootnoteRuleOwnsTheGapAfterATable() async throws {
        let source = "| A | B |\n| --- | --- |\n| C | D |\n\n[^n]: Explanation"
        let (window, editor) = try await mount(SummaryDisplay.prepare(source))
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(paragraph.paragraphSpacing, 0, "The footnote rule replaces the table's ordinary 12 pt after-gap")
    }


    func testAdjacentReferencesAndAReferenceAfterPercentStillUseMicroTypography() async throws {
        let prepared = SummaryDisplay.prepare("Rate 100%[^a][^b].\n\n[^a]: Alpha\n[^b]: Beta")
        let (window, editor) = try await mount(prepared)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        for number in [1, 2] {
            let index = (prepared as NSString).range(of: ":\(number):").location + 1
            XCTAssertEqual((storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize, 11)
            XCTAssertEqual(storage.attribute(.baselineOffset, at: index, effectiveRange: nil) as? CGFloat, 8)
        }
    }

    func testImageDestinationsRemainVerbatimIncludingRelativePathsAndOtherSchemes() throws {
        let ext = try XCTUnwrap(SummaryMarkdownTheme.configuration().extensions.first { $0.id == "meet-summary-image" })
        for address in ["/asset.png", "image.png", "../a.png", "#figure", "mailto:owner@example.com", "https://example.com/a.png"] {
            let info = Data(address.utf8).base64EncodedString()
            XCTAssertEqual(ext.blockPresentation(info: info)?.placeholder?.link, address)
        }
    }

    func testStandaloneImageUsesTheOriginalCRLFSeparators() {
        let source = "Before\r\n\r\n![Caption](https://example.com/a.png)\r\n\r\nAfter"
        let prepared = SummaryDisplay.prepare(source)
        XCTAssertFalse(prepared.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        XCTAssertTrue(prepared.contains("Caption\r\n" + SummaryMarkup.imageFence))
    }

    func testPunctuationCaptionAndMultilineFootnoteTailRenderThroughTextKit2() async throws {
        let caption = "Figure 1: dashboard (v2), a+b [draft]."
        let prepared = SummaryDisplay.prepare("![\(caption)](https://example.com/a.png)\n\nRead[^a].\n\n[^a]: First paragraph.\n\n    Second paragraph.\n    ```swift\n    let value = 10\n    ```\n[^b]: Following note")
        let (window, editor) = try await mount(prepared)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        let captionStart = (prepared as NSString).range(of: "Figure 1").location
        let captionRange = (prepared as NSString).paragraphRange(for: NSRange(location: captionStart, length: 1))
        var visibleCaption = ""
        storage.enumerateAttributes(in: captionRange) { attrs, range, _ in
            if (attrs[.font] as? NSFont)?.pointSize ?? 0 > 1 {
                visibleCaption += (prepared as NSString).substring(with: range)
            }
        }
        XCTAssertEqual(visibleCaption.trimmingCharacters(in: .newlines), caption)
        for word in ["First paragraph", "Second paragraph", "let value = 10", "Following note"] {
            let index = (prepared as NSString).range(of: word).location
            XCTAssertNotEqual(index, NSNotFound)
            XCTAssertEqual((storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        }
        var attachments = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if value is NSTextAttachment { attachments += 1 }
        }
        XCTAssertEqual(attachments, 2)
        let labels = try fragments(editor).flatMap { $0.extensionDecorations(at: $0.layoutFragmentFrame.origin) }.compactMap(\.label)
        XCTAssertEqual(labels.map(\.text), ["1", "2"])
    }


    func testSourceStructureDoesNotReplaceTheEditorsParseMemo() {
        let editorSource = "# Editor\n\nTyping **here**"
        _ = BlockParser.parse(editorSource, registry: MeetMarkdownTheme.configuration().extensionRegistry)
        XCTAssertEqual(BlockParser.cachedSourceForDiagnostics, editorSource)
        _ = MarkdownSourceStructure.topLevelParagraphs(in: "![Other](url)")
        XCTAssertEqual(BlockParser.cachedSourceForDiagnostics, editorSource)
        _ = SummaryDisplay.prepare("![Other](url)\n\nText[^n]\n[^n]: Note")
        XCTAssertEqual(BlockParser.cachedSourceForDiagnostics, editorSource)
    }

    func testImagesStayInlineAfterNestedHeadingTableAndRuleInAList() {
        for marker in ["- ", "12. "] {
            let indent = String(repeating: " ", count: marker.count)
            for nested in ["## Nested heading", "| A | B |\n| --- | --- |\n| C | D |", "---"] {
                let source = marker + "Parent\n\n" + indent + nested.replacingOccurrences(of: "\n", with: "\n" + indent) +
                    "\n\n" + indent + "![Nested](https://example.com/a.png)"
                let prepared = SummaryDisplay.prepare(source)
                XCTAssertFalse(prepared.contains(SummaryMarkup.imageFence), source)
                XCTAssertTrue(prepared.contains("[Nested](https://example.com/a.png)"), source)
                let ended = source + "\n\n# Root\n\n![Root](https://example.com/root.png)"
                XCTAssertEqual(SummaryDisplay.prepare(ended).components(separatedBy: SummaryMarkup.imageFence).count - 1, 2)
            }
        }
    }

    func testSummarySelectionPasteboardWritesAgentSourceForWholeAndPlainPartialSelection() async throws {
        let raw = "# Heading\r\n\r\nBefore[^why] after.\r\n\r\n![Caption][asset]\r\n\r\n[^why]: Explanation\r\n[asset]: https://example.com/a.png \"Title\"\r\n"
        let summary = NoteSummary(id: UUID(), body: raw, writtenAt: "2026-11-14T08:00:00Z")
        let nativeTests = SummaryNativeTests()
        let host = nativeTests.host(SummaryDocument(summary: summary, signature: "Signature"))
        defer { host.window?.close() }
        await nativeTests.settle(); host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(nativeTests.textViews(host).first as? NativeTextView)
        for (range, expected) in [(NSRange(location: 0, length: editor.string.utf16.count), raw),
                                  ((editor.string as NSString).range(of: "Before"), "Before")] {
            editor.setSelectedRange(range)
            let representations = try XCTUnwrap(editor.markdownSelectionRepresentations())
            XCTAssertEqual(representations[.string].map { String(decoding: $0, as: UTF8.self) }, expected)
            XCTAssertEqual(representations[MarkdownPasteboardWriter.markdownType].map { String(decoding: $0, as: UTF8.self) }, expected)
            XCTAssertFalse(representations[.html].map { String(decoding: $0, as: UTF8.self) }.map { $0.contains("%%meet-summary-") } ?? true)
        }
    }

    private func mount(_ source: String, configuration: MarkdownEditorConfiguration = SummaryMarkdownTheme.configuration(),
                       editable: Bool = false) async throws -> (NSWindow, NativeTextView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(source), configuration: configuration,
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size, isEditable: editable)
            .frame(width: 805, height: 1000, alignment: .top).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 805, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua); window.contentView = host
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let editor = try XCTUnwrap(NotesEditorTests().findEditor(host) as? NativeTextView)
        editor.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        editor.textLayoutManager?.ensureLayout(for: editor.textLayoutManager!.documentRange)
        return (window, editor)
    }

    private func fragments(_ editor: NSTextView) throws -> [MarkdownTextLayoutFragment] {
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        var result: [MarkdownTextLayoutFragment] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let fragment = fragment as? MarkdownTextLayoutFragment { result.append(fragment) }
            return true
        }
        XCTAssertFalse(result.isEmpty)
        return result
    }

}
