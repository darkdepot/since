import XCTest
import SwiftUI
import AppKit
import PDFKit
import CoreText
@testable import MeetKit

@MainActor final class SearchDisplay268Tests: XCTestCase {
    func testMarkdownAcrossRunsRetainsOnlyTheMatchedVisibleCharacters() {
        let input = SearchText(runs: [.init(text: "*", matched: false), .init(text: "*Fee", matched: true),
                                     .init(text: "s*", matched: false), .init(text: "*", matched: true)])
        XCTAssertEqual(input.displayPlainText.runs, [.init(text: "Fee", matched: true), .init(text: "s", matched: false)])
        let source = "# Heading\n- __bold__ and [a **fees** link](https://example.com/path) `code`\n1. More"
        let expected = "Heading bold and a fees link code More"
        // Fragment every character so all delimiters cross SQLite run boundaries.
        let range = source.range(of: "fees")!
        let fragmented = SearchText(runs: source.indices.map { index in
            .init(text: String(source[index]), matched: range.contains(index))
        }).displayPlainText
        XCTAssertEqual(fragmented.text, expected)
        XCTAssertEqual(fragmented.runs.filter(\.matched).map(\.text), ["fees"])
        XCTAssertFalse(fragmented.runs.contains { $0.text.isEmpty })
    }

    func testPlainDisplayKeepsUnicodeLiteralPunctuationAndTruncatedWrapperMatches() {
        let source = "🔥 [café **встреча**](https://example.com) &amp; `code`\n\n# План"
        let marked = source.replacingOccurrences(of: "встреча", with: "<m>встреча</m>")
        let clean = SearchText(marked: marked, start: "<m>", end: "</m>").displayPlainText
        XCTAssertEqual(clean.text, "🔥 café встреча & code План")
        XCTAssertEqual(clean.runs.filter(\.matched).map(\.text), ["встреча"])
        XCTAssertEqual(SearchText("…Speaker** · 48:14\n__fees").displayPlainText.text, "…Speaker · 48:14 fees")
        XCTAssertEqual(SearchText("No markup: card-fees, 12.50 + 3 = 15.50").displayPlainText.text,
                       "No markup: card-fees, 12.50 + 3 = 15.50")
    }

    func testLiteralHashesCodeAndUnmatchedProsePunctuationSurviveDisplay() {
        let source = "Issue #42 uses C# in #general and `**literal** __code__` with a stray ` tick"
        XCTAssertEqual(SearchText(source).displayPlainText.text,
                       "Issue #42 uses C# in #general and **literal** __code__ with a stray ` tick")
        XCTAssertEqual(SearchText("…Speaker** and `**code**`…").displayPlainText.text,
                       "…Speaker and **code**…")
        let snippet = SearchText("`**literal**` and #general").displayPlainText
        let result = NoteSearchResult(id: UUID(), title: SearchText("Title"), snippet: snippet, start: "")
        XCTAssertEqual(MeetSearchResult(result: result, day: "Today", time: "11:59 PM").accessibilityText,
                       "Title, **literal** and #general, Today, 11:59 PM")
    }

    func testSearchAccessibilityLabelIsCleanAndSingleLine() {
        let result = NoteSearchResult(id: UUID(), title: SearchText("Calendar\nname"),
            snippet: SearchText("**Speaker 2** · 48:14\n# Fees\n- [Pricing](https://example.com)").displayPlainText, start: "")
        let row = MeetSearchResult(result: result, day: "Today", time: "11:59 PM")
        XCTAssertEqual(row.accessibilityText, "Calendar name, Speaker 2 · 48:14 Fees Pricing, Today, 11:59 PM")
        XCTAssertFalse(row.accessibilityText.contains("\n"))
        XCTAssertFalse(row.accessibilityText.contains("**"))
        XCTAssertFalse(row.accessibilityText.contains("#"))
    }

    func testLongHighlightedLineUsesRealEllipsisAndKeepsHighlightAfterTruncation() throws {
        let input = SearchText(marked: "prefix <m>fees</m> " + String(repeating: "content ", count: 30), start: "<m>", end: "</m>")
        for dark in [false, true] {
            let text = try pdfText { context in SearchTextLine(value: input, dark: dark).draw(in: context, size: CGSize(width: 180, height: 20)) }
            let line = SearchTextLine(value: input, dark: dark).line(width: 180)
            let runs = CTLineGetGlyphRuns(line) as! [CTRun]
            let last = try XCTUnwrap(runs.last)
            var glyph: CGGlyph = 0
            CTRunGetGlyphs(last, CFRange(location: CTRunGetGlyphCount(last) - 1, length: 1), &glyph)
            let font = (CTRunGetAttributes(last) as NSDictionary)[NSAttributedString.Key.font] as! CTFont
            var character = UniChar(0x2026), expectedGlyph: CGGlyph = 0
            XCTAssertTrue(CTFontGetGlyphsForCharacters(font, &character, &expectedGlyph, 1))
            XCTAssertEqual(glyph, expectedGlyph, "The visible final glyph must be the ellipsis")
            XCTAssertLessThanOrEqual(CTLineGetTypographicBounds(line, nil, nil, nil), 180)
            XCTAssertTrue(text.contains("fees"), text)
            XCTAssertFalse(text.contains(String(repeating: "content ", count: 4)), text)
        }
    }

    func testOffscreenFirstMatchTrimsPrefixToWholeWordAndKeepsHighlight() throws {
        let english = SearchText(marked: "Review the onboarding checklist and note what still has to change before the <m>beta</m> launch",
                                 start: "<m>", end: "</m>")
        for title in [false, true] {
            for dark in [false, true] {
                let renderer = SearchTextLine(value: english, title: title, dark: dark), line = renderer.line(width: 180)
                let drawn = try pdfText { renderer.draw(in: $0, size: CGSize(width: 180, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertLessThanOrEqual(CTLineGetTypographicBounds(line, nil, nil, nil), 180.5)
                XCTAssertTrue(drawn.hasPrefix("…") && drawn.contains("beta"), "title=\(title) dark=\(dark) drawn=\(drawn)")
                XCTAssertEqual(matchedTexts(in: line, width: 180), ["beta"], "title=\(title) dark=\(dark)")
            }
        }
        let russian = SearchText(marked: "На прошлой неделе мы долго обсуждали перенос базы данных и решили выпустить <m>бета</m> версию а потом <m>бета</m> финал",
                                 start: "<m>", end: "</m>")
        let ruRenderer = SearchTextLine(value: russian, dark: false), ruWide = ruRenderer.line(width: 300)
        let ruDrawn = try pdfText(width: 300) { ruRenderer.draw(in: $0, size: CGSize(width: 300, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
        let ruFirstWord = String(ruDrawn.dropFirst().prefix { !$0.isWhitespace })
        XCTAssertTrue(ruDrawn.hasPrefix("…") && ["перенос", "базы", "данных", "и", "решили", "выпустить", "бета"].contains(ruFirstWord), ruDrawn)
        XCTAssertEqual(matchedTexts(in: ruWide, width: 300), ["бета", "бета"], ruDrawn)
        XCTAssertEqual(matchedTexts(in: ruRenderer.line(width: 160), width: 160), ["бета"])
        let longMatch = "SupercalifragilisticexpialidociousIdentifier"
        let withPrefix = SearchText(marked: "Some long intro words before <m>\(longMatch)</m>", start: "<m>", end: "</m>")
        let widePrefLine = SearchTextLine(value: withPrefix, dark: false).line(width: 140)
        let widePrefText = try pdfText(width: 140) { SearchTextLine(value: withPrefix, dark: false).draw(in: $0, size: CGSize(width: 140, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(widePrefText.hasPrefix("…Supercalifragil"), widePrefText)
        XCTAssertTrue(matchedTexts(in: widePrefLine, width: 140).first?.hasPrefix("Supercalifragil") == true)
        let atStart = SearchText(marked: "<m>\(longMatch)</m> tail", start: "<m>", end: "</m>")
        let atStartText = try pdfText(width: 140) { SearchTextLine(value: atStart, dark: false).draw(in: $0, size: CGSize(width: 140, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(atStartText.hasPrefix("Supercalifragil"), atStartText)
    }

    func testVisibleFirstMatchAndUnmatchedLineRenderUnchanged() throws {
        let visible = SearchText(marked: "Intro <m>beta</m> followed by " + String(repeating: "more context words ", count: 15), start: "<m>", end: "</m>")
        let visibleDrawn = try pdfText(width: 200) { SearchTextLine(value: visible, dark: false).draw(in: $0, size: CGSize(width: 200, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(visibleDrawn.hasPrefix("Intro beta") && !visibleDrawn.hasPrefix("…"), visibleDrawn)
        let short = SearchText(marked: "Short <m>beta</m> line", start: "<m>", end: "</m>")
        XCTAssertEqual(try pdfText(width: 300) { SearchTextLine(value: short, dark: false).draw(in: $0, size: CGSize(width: 300, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines), "Short beta line")
        let unmatched = SearchText("No highlighted words anywhere in this long line of meeting notes")
        let unmatchedDrawn = try pdfText(width: 180) { SearchTextLine(value: unmatched, dark: false).draw(in: $0, size: CGSize(width: 180, height: 24)) }.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(unmatchedDrawn.hasPrefix("No highlighted") && !unmatchedDrawn.hasPrefix("…"), unmatchedDrawn)
    }

    private func matchedTexts(in line: CTLine, width: CGFloat) -> [String] {
        var result: [String] = [], current = ""
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            if (CTRunGetAttributes(run) as NSDictionary)[NSAttributedString.Key("MeetSearchMatch")] as? Bool == true {
                let data = NSMutableData()
                if let consumer = CGDataConsumer(data: data) {
                    var bounds = CGRect(x: 0, y: 0, width: max(width, 200), height: 30)
                    if let ctx = CGContext(consumer: consumer, mediaBox: &bounds, nil) {
                        ctx.beginPDFPage(nil); ctx.textMatrix = .identity; ctx.textPosition = CGPoint(x: 0, y: 10)
                        CTRunDraw(run, ctx, CFRange(location: 0, length: 0)); ctx.endPDFPage(); ctx.closePDF()
                        current += (PDFDocument(data: data as Data)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            } else if !current.isEmpty { result.append(current); current = "" }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    func testFontFallbackDoesNotCompositeTheTranslucentMatchTwice() throws {
        let input = SearchText(marked: "<m>Aa🔥Bb</m>", start: "<m>", end: "</m>")
        let renderer = SearchTextLine(value: input, dark: true)
        let runs = CTLineGetGlyphRuns(renderer.line(width: 180)) as! [CTRun]
        XCTAssertGreaterThan(runs.count, 1, "Emoji must exercise real CoreText font fallback")
        var boundary = CGPoint.zero
        CTRunGetPositions(runs[1], CFRange(location: 0, length: 1), &boundary)
        let base = MeetColor.nsColor(hex: MeetColor.bgSurface.hex(dark: true)!)
        let accent = MeetColor.nsColor(hex: MeetColor.searchHighlight.hex(dark: true)!)
        let context = try XCTUnwrap(CGContext(data: nil, width: 180, height: 20, bitsPerComponent: 8, bytesPerRow: 720,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(base.cgColor); context.fill(CGRect(x: 0, y: 0, width: 180, height: 20))
        renderer.draw(in: context, size: CGSize(width: 180, height: 20))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        // At a fallback boundary emoji ink can reach the sampled pixel. The
        // independent reference paints one flat accent and the same glyphs.
        let reference = try XCTUnwrap(CGContext(data: nil, width: 180, height: 20, bitsPerComponent: 8, bytesPerRow: 720,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        reference.setFillColor(base.cgColor); reference.fill(CGRect(x: 0, y: 0, width: 180, height: 20))
        reference.setFillColor(accent.cgColor); reference.fill(CGRect(x: 0, y: 0, width: 180, height: 20))
        let line = renderer.line(width: 180)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        reference.translateBy(x: 0, y: 20); reference.scaleBy(x: 1, y: -1)
        reference.textMatrix = .identity
        reference.textPosition = CGPoint(x: 0, y: (20 - ascent - descent) / 2 + descent)
        CTLineDraw(line, reference)
        let expected = NSBitmapImageRep(cgImage: try XCTUnwrap(reference.makeImage()))
        let actualPixel = pixel(bitmap, Int(boundary.x), 1)
        let expectedPixel = pixel(expected, Int(boundary.x), 1)
        for (a, e) in zip(actualPixel, expectedPixel) {
            XCTAssertEqual(a, e, accuracy: 1, "One logical match must have one translucent fill across font fallback")
        }
    }

    func testResultGeometryAndIconRenderingInBothThemesWithTwelveHourTime() throws {
        for scheme in [ColorScheme.light, .dark] {
            for icon in ["emoji:🔥", "lucide:coffee:#f08020"] {
                let result = NoteSearchResult(id: UUID(), title: SearchText(String(repeating: "Calendar title ", count: 20)),
                    snippet: SearchText(String(repeating: "Very long fees snippet ", count: 20)), start: "", icon: icon, tileColor: .purple)
                var frames: [String: CGRect] = [:]
                let row = MeetSearchResult(result: result, day: "Today", time: "11:59 PM", highlighted: true)
                    .environment(\.meetMeasureToolbarGlyphs, true)
                    .overlayPreferenceValue(MeetShellBounds.self) { anchors in GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }}
                let shot = try render(row, scheme: scheme, width: 600, height: 66)
                let iconFrame = try XCTUnwrap(frames["search-result-icon"])
                let textFrame = try XCTUnwrap(frames["search-result-text"])
                let timeFrame = try XCTUnwrap(frames["search-result-time"])
                XCTAssertEqual(iconFrame.size, CGSize(width: 28, height: 28))
                XCTAssertEqual(iconFrame.minX, 12, accuracy: 0.01)
                XCTAssertEqual(iconFrame.minY, 10, accuracy: 0.01)
                XCTAssertEqual(textFrame.minX - iconFrame.maxX, 14, accuracy: 0.01)
                XCTAssertEqual(timeFrame.minX - textFrame.maxX, 14, accuracy: 0.01)
                XCTAssertEqual(600 - timeFrame.maxX, 12, accuracy: 0.01)
                XCTAssertEqual(timeFrame.height, 36, accuracy: 0.01)
                let timeReference = try render(VStack(alignment: .trailing, spacing: 0) {
                    Text("Today").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    Text("11:59 PM").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                }.fixedSize(), scheme: scheme, width: timeFrame.width, height: 36)
                // Inter's colon is extracted as a private-use glyph in PDFKit.
                XCTAssertTrue(timeReference.text.contains("11") && timeReference.text.contains("59 PM"), timeReference.text)
                let timeWidth = ("11:59 PM" as NSString).size(withAttributes: [
                    .font: MeetTypography.font(size: 13, weight: MeetWeight.regular), .kern: -0.04]).width
                XCTAssertGreaterThanOrEqual(timeFrame.width, timeWidth)
                for y in 0..<36 { for x in 0..<Int(timeFrame.width) {
                    XCTAssertEqual(pixel(shot.bitmap, x + Int(timeFrame.minX), y + Int(timeFrame.minY)),
                                   pixel(timeReference.bitmap, x, y), "Time column must render the entire 12-hour value")
                }}
                XCTAssertTrue(shot.text.contains("…"), shot.text)
                // Compare the actual row crop to the shared icon, including its own hex color.
                let reference = try render(MeetNoteIcon(title: result.title.text, icon: icon, tileColor: .purple), scheme: scheme, width: 28, height: 28)
                for y in 0..<28 { for x in 0..<28 {
                    XCTAssertEqual(pixel(shot.bitmap, x + 12, y + 10), pixel(reference.bitmap, x, y), "\(scheme) \(icon) \(x),\(y)")
                }}
            }
        }
    }

    func testSummaryAccessibilityValueUsesPlainTextWithoutChangingTheDocument() {
        let source = "# Decisions\n\n**Important** [pricing](https://example.com)\n- next step"
        let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-05T12:00:00Z")
        let document = SummaryDocument(summary: summary, signature: "Written by your agent")
        XCTAssertEqual(document.accessibilityText, "Decisions Important pricing next step")
        XCTAssertFalse(document.accessibilityText.contains("**"))
        XCTAssertFalse(document.accessibilityText.contains("#"))
        XCTAssertFalse(document.accessibilityText.contains("\n"))
        XCTAssertEqual(document.summary.body, source)
    }

    func testSummaryAXValueAndUtteranceExposeOnlyOneCleanElement() async throws {
        let source = "# Decisions\n\n**Important** [pricing](https://example.com)\n- next step"
        let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-05T12:00:00Z")
        let helper = SummaryNativeTests()
        let host = helper.host(SummaryDocument(summary: summary, signature: "Written by your agent"))
        let window = try XCTUnwrap(host.window)
        defer { window.close(); withExtendedLifetime(helper) {} }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        guard let element = NoteLinksUITests().accessible(host, label: "Summary") else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify Summary and transcript interactively in Since Dev")
        }
        XCTAssertEqual(element.accessibilityValue() as? String, "Decisions Important pricing next step")
        XCTAssertFalse((element.accessibilityValue() as? String ?? "").contains("**"))
        XCTAssertFalse((element.accessibilityValue() as? String ?? "").contains("#"))
        let transcript = NSHostingView(rootView: TranscriptScreenContent(text: "**Speaker 2** · 48:14\nHello there"))
        window.contentView = transcript
        for _ in 0..<8 { transcript.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let utterance = try XCTUnwrap(NoteLinksUITests().accessible(transcript, label: "Speaker 2, 48:14, Hello there"))
        XCTAssertTrue((utterance.accessibilityChildren() ?? []).isEmpty, "The utterance must not repeat its child static text")
        XCTAssertTrue((utterance.accessibilityCustomActions() ?? []).contains { $0.name == "Copy utterance" })
    }

    private struct Shot { let bitmap: NSBitmapImageRep; let text: String }
    private func render<V: View>(_ view: V, scheme: ColorScheme, width: CGFloat, height: CGFloat) throws -> Shot {
        let content = view.frame(width: width, height: height).background(MeetColor.bgHover.color).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: content); renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        renderer.render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        try bitmap.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("I268-\(scheme)-\(width).png"))
        return Shot(bitmap: bitmap, text: PDFDocument(data: data as Data)?.string ?? "")
    }
    private func pdfText(width: CGFloat = 180, _ draw: (CGContext) -> Void) throws -> String {
        let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: width, height: 24)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        return PDFDocument(data: data as Data)?.string ?? ""
    }
    private func pixel(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(($0 * 255).rounded()) }
    }
}
