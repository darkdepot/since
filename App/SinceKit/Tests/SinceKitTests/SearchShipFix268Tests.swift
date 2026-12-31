import XCTest
import SwiftUI
import AppKit
import GRDB
import MarkdownEngine
@testable import SinceKit

@MainActor final class SearchShipFix268Tests: XCTestCase {
    func testSearchCardReadsOnlyResultIDsAndKeepsMCPResults() async throws {
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("scoped-search", "2026-11-05T12:00:00Z", title: "Plaud"), transcript: "needle"))
        let event = CalendarEvent(calendarItemExternalID: "scoped-search", calendarID: "calendar", title: "Calendar", start: note.date,
                                  end: note.date.addingTimeInterval(3600), attendees: [])
        try await db.link(noteID: note.id, to: event)
        try await db.writer.write { database in
            for index in 0..<80 {
                let id = UUID().uuidString
                try database.execute(sql: "INSERT INTO meetings(id,calendarItemExternalID,calendarID,title,start,end) VALUES (?, ?, 'other', 'Unrelated', '', '')", arguments: [id, "other-\(index)"])
            }
        }
        let mcpBefore = try db.search("needle")
        let trace = SearchCardTrace268()
        try await db.writer.write { database in database.trace { if case .statement(let statement) = $0 { trace.record(statement.sql, statement.expandedSQL) } } }
        let delivered = expectation(description: "scoped app search")
        var rows: [NoteSearchResult] = []
        let observation = db.observeSearch("needle", onError: { XCTFail("\($0)") }, onChange: { rows = $0; delivered.fulfill() })
        await fulfillment(of: [delivered], timeout: 3)
        observation.cancel()
        try await db.writer.write { $0.trace(options: []) { _ in } }
        XCTAssertEqual(rows.map(\.id), [note.id])
        XCTAssertEqual(rows.first?.title.text, "Calendar")
        XCTAssertEqual(try db.search("needle"), mcpBefore)
        let metadata = trace.statements.filter { $0.sql.contains("FROM meetings") || $0.sql.contains("FROM noteMeetings") || $0.sql.contains("FROM notes ") || $0.sql.contains("JOIN meetings ") }
        XCTAssertFalse(metadata.isEmpty)
        for statement in metadata {
            XCTAssertTrue(statement.sql.contains("WHERE"), statement.sql)
            XCTAssertTrue(statement.sql.contains("?"), statement.sql)
            XCTAssertTrue(statement.expanded.contains(note.id.uuidString), statement.expanded)
        }
    }

    func testSummaryKeepsNativeTextAreaWithCleanValueAndSelection() async throws {
        let helper = SummaryNativeTests()
        let source = "# Decisions\n\n**Important** next step"
        let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-05T12:00:00Z")
        let host = helper.host(SummaryDocument(summary: summary, signature: "Written by your agent"))
        defer { host.window?.close(); withExtendedLifetime(helper) {} }
        await helper.settle(); host.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(helper.textViews(host).first)
        XCTAssertEqual(text.accessibilityRole(), .textArea)
        XCTAssertEqual(text.accessibilityLabel(), "Summary")
        XCTAssertEqual(text.accessibilityValue() as? String, "Decisions Important next step")
        XCTAssertEqual(text.string, SummaryDisplay.prepare(source), "AX text must not replace the document")
        let range = (text.string as NSString).range(of: "next step")
        text.setSelectedRange(range)
        XCTAssertEqual(text.selectedRange(), range)
        let axRange = (try XCTUnwrap(text.accessibilityValue() as? String) as NSString).range(of: "next step")
        XCTAssertEqual(text.accessibilitySelectedTextRange(), axRange)
        XCTAssertEqual(text.accessibilityString(for: axRange), "next step")
        let line = text.accessibilityLine(for: axRange.location)
        XCTAssertGreaterThanOrEqual(line, 0)
        XCTAssertNotEqual(text.accessibilityRange(forLine: line).location, NSNotFound)
    }

    func testCombiningMarkAtRunBoundaryKeepsTailAndMatch() {
        let fragments: [(Character, Bool, Bool)] = [("e", true, false), ("\u{301}", false, false)]
            + " tail".map { ($0, false, false) }
        let result = SearchText.displayPlainText(characters: fragments, clipped: false)
        XCTAssertEqual(result.text, "e\u{301} tail")
        XCTAssertEqual(result.runs.filter(\.matched).map(\.text), ["e"])
    }

    func testCombiningMarkBeforeCodeDoesNotShiftProtectedRanges() {
        let fragments: [(Character, Bool, Bool)] = [("e", false, false), ("\u{301}", false, false), (" ", false, false)]
            + "**literal**".map { ($0, false, true) }
            + " __plain__ tail".map { ($0, false, false) }
        XCTAssertEqual(SearchText.displayPlainText(characters: fragments, clipped: true).text,
                       "e\u{301} **literal** plain tail")
    }

    func testNativeAXOverridesUpdateAndClearWithoutReplacingTextOrSelection() async throws {
        let helper = SummaryNativeTests(), state = SummaryAXState268()
        let host = helper.host(SummaryAXProbe268(state: state))
        defer { host.window?.close(); withExtendedLifetime(helper) {} }
        await helper.settle(); host.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(helper.textViews(host).first)
        text.setSelectedRange(NSRange(location: 2, length: 3))
        XCTAssertEqual(text.accessibilityValue() as? String, "First")
        state.value = "Updated"; state.label = "Updated summary"
        await helper.settle(); host.layoutSubtreeIfNeeded()
        XCTAssertTrue(helper.textViews(host).first === text)
        XCTAssertEqual(text.accessibilityValue() as? String, "Updated")
        XCTAssertEqual(text.accessibilityLabel(), "Updated summary")
        XCTAssertEqual(text.selectedRange(), NSRange(location: 2, length: 3))
        state.value = nil; state.label = nil
        await helper.settle(); host.layoutSubtreeIfNeeded()
        XCTAssertEqual(text.accessibilityValue() as? String, state.source)
        XCTAssertEqual(text.string, state.source)
        XCTAssertEqual(text.accessibilityRole(), .textArea)
    }
}

@MainActor private final class SummaryAXState268: ObservableObject {
    let source = "# First"
    @Published var label: String? = "Summary"
    @Published var value: String? = "First"
}
private struct SummaryAXProbe268: View {
    @ObservedObject var state: SummaryAXState268
    var body: some View {
        NativeTextViewWrapper(text: .constant(state.source), configuration: SummaryMarkdownTheme.configuration(), isEditable: false,
            textViewAccessibilityLabel: state.label, textViewAccessibilityValue: state.value)
    }
}

private final class SearchCardTrace268: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(sql: String, expanded: String)] = []
    func record(_ sql: String, _ expanded: String) { lock.lock(); defer { lock.unlock() }; values.append((sql, expanded)) }
    var statements: [(sql: String, expanded: String)] { lock.lock(); defer { lock.unlock() }; return values }
}
