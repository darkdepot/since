import XCTest
import AppKit
import SwiftUI
@testable import MeetKit

@MainActor final class SearchFallback268Tests: XCTestCase {
    func testOddMarkdownKeepsEveryVisibleCharacterInSnippetAndSummaryAX() throws {
        for source in ["**e**\u{301} tail", "**x**\u{200d}🔬 tail", "[a](https://example.com)\u{301} tail", "before\u{0}after"] {
            let parsed = try AttributedString(markdown: source,
                options: .init(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true))
            let expected = String(parsed.characters)
            XCTAssertFalse(expected.isEmpty)
            XCTAssertEqual(SearchText(source).displayPlainText.text, expected, source.debugDescription)
            let summary = SummaryDocument(summary: .init(id: UUID(), body: source, writtenAt: "2026-11-05T12:00:00Z"), signature: "Written by your agent")
            XCTAssertEqual(summary.accessibilityText, expected, source.debugDescription)
        }
    }

    func testFallbackViewInitializerDoesNotParseAXMarkdown() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let identity = try String(contentsOf: root.appendingPathComponent("DesignSystem/IdentityRows.swift"))
        let fallback = try XCTUnwrap(identity.components(separatedBy: "struct MeetTranscriptText: View {").last)
        let initializer = try XCTUnwrap(fallback.components(separatedBy: "init(text:").last?.components(separatedBy: "var body: some View").first)
        XCTAssertFalse(initializer.contains("displayPlainText"), "Creating the fallback view must not parse its document")
    }

    func testFallbackLabelIsLazyAndReusesTheSameTextUntilTheDocumentChanges() {
        var parsed: [String] = []
        let cache = TranscriptAccessibilityText { source in
            parsed.append(source)
            return SearchText(source).displayPlainText.text
        }
        let first = MeetTranscriptText(text: "**First**", accessibility: cache)
        _ = TranscriptScreenContent(text: "**First**", utterances: nil)
        XCTAssertTrue(parsed.isEmpty, "Fallback initialization must not parse AX text")
        XCTAssertEqual(first.accessibilityText, "First")
        for _ in 0..<10 {
            let rebuilt = MeetTranscriptText(text: "**First**", accessibility: cache)
            XCTAssertEqual(rebuilt.accessibilityText, "First")
        }
        XCTAssertEqual(parsed, ["**First**"])
        XCTAssertEqual(MeetTranscriptText(text: "# Second", accessibility: cache).accessibilityText, "Second")
        XCTAssertEqual(parsed, ["**First**", "# Second"])
    }

    func testParentRebuildRetainsTheFallbackStateCache() {
        var originalParses = 0, rebuiltParses = 0
        let firstCache = TranscriptAccessibilityText { text in originalParses += 1; return text }
        let rebuiltCache = TranscriptAccessibilityText { text in rebuiltParses += 1; return text }
        let host = NSHostingView(rootView: MeetTranscriptText(text: "First", accessibility: firstCache))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(originalParses, 1)
        host.rootView = MeetTranscriptText(text: "First", accessibility: rebuiltCache)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(originalParses, 1)
        XCTAssertEqual(rebuiltParses, 0, "SwiftUI must keep the installed cache across parent rebuilds")
        host.rootView = MeetTranscriptText(text: "Second", accessibility: rebuiltCache)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(originalParses, 2)
        XCTAssertEqual(rebuiltParses, 0)
    }

    func testUnmappableRunKeepsItsVisibleCharactersAndMappedMatch() throws {
        let input = SearchText(runs: [.init(text: "**fees**", matched: true), .init(text: " tail", matched: false)])
        var parsed = try AttributedString(markdown: input.text,
            options: .init(appliesSourcePositionAttributes: true))
        let tail = try XCTUnwrap(parsed.range(of: " tail"))
        parsed[tail].markdownSourcePosition = nil
        let clean = input.displayPlainText(parsed: parsed)
        XCTAssertEqual(clean.text, "fees tail")
        XCTAssertEqual(clean.runs.filter(\.matched).map(\.text), ["fees"])
    }

    func testParsedWhitespaceAndOddUnicodeKeepMappedHighlight() {
        let input = SearchText(runs: [.init(text: "**e**\u{301} tail\r\n\r\n", matched: false),
                                     .init(text: "**fees**", matched: true)])
        let clean = input.displayPlainText
        XCTAssertEqual(clean.text, "e\u{301} tail fees")
        XCTAssertEqual(clean.runs.filter(\.matched).map(\.text), ["fees"])
    }
}
