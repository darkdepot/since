import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import SinceKit
@testable import MarkdownEngine

@MainActor final class SearchBatchAX268Tests: XCTestCase {
    func testSummaryAXValueCountSlicesAndSelectionShareOneCoordinateSpace() async throws {
        let helper = SummaryNativeTests()
        let source = "# Decisions 🔥\n\n**Important** next step"
        let host = helper.host(SummaryDocument(summary: .init(id: UUID(), body: source, writtenAt: "2026-11-05T12:00:00Z"), signature: "Written by your agent"))
        defer { host.window?.close(); withExtendedLifetime(helper) {} }
        await helper.settle(); host.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(helper.textViews(host).first)
        let value = try XCTUnwrap(text.accessibilityValue() as? String) as NSString
        XCTAssertEqual(value as String, "Decisions 🔥 Important next step")
        XCTAssertEqual(text.accessibilityNumberOfCharacters(), value.length)
        for term in [value as String, "Decisions", "🔥", "Important", "next step"] {
            let range = value.range(of: term)
            XCTAssertEqual(text.accessibilityString(for: range), value.substring(with: range))
        }
        let full = NSRange(location: 0, length: value.length)
        XCTAssertEqual(text.accessibilityAttributedString(for: full)?.string, value as String)
        XCTAssertNil(text.accessibilityString(for: NSRange(location: value.length + 1, length: 1)))
        let important = value.range(of: "Important")
        let line = text.accessibilityLine(for: important.location)
        XCTAssertGreaterThanOrEqual(line, 0)
        let lineRange = text.accessibilityRange(forLine: line)
        XCTAssertLessThanOrEqual(lineRange.location, important.location)
        XCTAssertGreaterThanOrEqual(NSMaxRange(lineRange), NSMaxRange(important))
        XCTAssertLessThanOrEqual(NSMaxRange(lineRange), value.length)
        XCTAssertEqual(text.accessibilityString(for: lineRange), value.substring(with: lineRange))
        let selection = value.range(of: "next step")
        text.setAccessibilitySelectedTextRange(selection)
        XCTAssertEqual(text.accessibilitySelectedTextRange(), selection)
        XCTAssertEqual(text.accessibilitySelectedText(), "next step")
        XCTAssertEqual((text.string as NSString).substring(with: text.selectedRange()), "next step")
        text.setAccessibilitySelectedTextRanges([NSValue(range: important)])
        XCTAssertEqual(text.accessibilitySelectedTextRanges()?.first?.rangeValue, important)
        XCTAssertEqual(text.accessibilitySelectedText(), "Important")
    }

    func testAXProjectionCacheUsesExactUTF16RatherThanCanonicalStringEquality() {
        let text = NativeTextView(frame: .zero)
        text.string = "# e\u{301}"
        text.accessibilityValueOverride = "e\u{301}"
        XCTAssertEqual(text.accessibilityString(for: NSRange(location: 0, length: 2)), "e\u{301}")
        text.string = "# é"
        text.accessibilityValueOverride = "é"
        XCTAssertEqual(text.accessibilityNumberOfCharacters(), 1)
        XCTAssertEqual(text.accessibilityString(for: NSRange(location: 0, length: 1)), "é")
        text.setAccessibilitySelectedTextRange(NSRange(location: 0, length: 1))
        XCTAssertEqual(text.selectedRange(), NSRange(location: 2, length: 1))
    }

    func testSearchUsesOneMetadataBatchForAllResultIDsAndKeepsMCP() async throws {
        let db = try AppDatabase(url: nil)
        var ids: [UUID] = []
        for index in 0..<5 {
            let note = try XCTUnwrap(db.save(recording: syntheticRecord("batch-search-\(index)", "2026-11-05T12:00:00Z", title: "Plaud \(index)"), transcript: "needle"))
            let event = CalendarEvent(calendarItemExternalID: "batch-search-\(index)", calendarID: "calendar", title: "Needle calendar \(index)", start: note.date,
                end: note.date.addingTimeInterval(3600), attendees: [])
            try await db.link(noteID: note.id, to: event)
            ids.append(note.id)
        }
        let raw = try db.search("needle")
        let paged = try db.search("needle", from: nil, to: nil, after: nil, limit: 100).results
        let trace = SearchBatchTrace268()
        try await db.writer.write { database in database.trace { if case .statement(let statement) = $0 { trace.record(statement.sql) } } }
        let delivered = expectation(description: "batched search")
        var values: [NoteSearchResult] = []
        let observation = db.observeSearch("needle", onError: { XCTFail("\($0)") }, onChange: { values = $0; delivered.fulfill() })
        await fulfillment(of: [delivered], timeout: 3)
        observation.cancel()
        try await db.writer.write { $0.trace(options: []) { _ in } }
        XCTAssertEqual(Set(values.map(\.id)), Set(ids))
        XCTAssertTrue(values.allSatisfy { $0.title.text.hasPrefix("Needle calendar") && $0.title.runs.filter(\.matched).map(\.text) == ["Needle"] })
        let metadata = trace.statements.filter { $0.contains("FROM meetings") || $0.contains("FROM noteMeetings") || $0.contains("FROM notes ") || $0.contains("JOIN meetings ") }
        XCTAssertEqual(metadata.count, 1, metadata.joined(separator: "\n"))
        XCTAssertEqual(try db.search("needle"), raw)
        XCTAssertEqual(try db.search("needle", from: nil, to: nil, after: nil, limit: 100).results, paged)
    }
}

private final class SearchBatchTrace268: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func record(_ sql: String) { lock.lock(); defer { lock.unlock() }; values.append(sql) }
    var statements: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
