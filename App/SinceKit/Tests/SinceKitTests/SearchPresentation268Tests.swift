import XCTest
import SwiftUI
import AppKit
import GRDB
import Combine
@testable import MeetKit

@MainActor final class SearchPresentation268Tests: XCTestCase {
    func testAppSearchCleansMarkdownAndUsesHomeCardWithoutChangingEitherMCPResponseOrSchema() async throws {
        let db = try MeetDatabase(url: nil)
        let recording = try XCTUnwrap(db.save(recording: syntheticRecord("presentation", "2026-11-05T23:59:00Z", title: "Plaud title"),
            transcript: "**Speaker 2** · 48:14\n# Fees\n- Read [card fees](https://example.com) and `pricing` with __care__"))
        let date = recording.date
        let event = CalendarEvent(calendarItemExternalID: "presentation", calendarID: "calendar", title: "Calendar title",
                                  start: date.addingTimeInterval(600), end: date.addingTimeInterval(3600), attendees: [])
        try await db.link(noteID: recording.id, to: event)
        _ = try db.updateCard(recording.id, icon: .lucide("coffee", color: .init(rawValue: "#f08020")!))
        let rawBefore = try db.search("fees")
        let pageBefore = try db.search("fees", from: nil, to: nil, after: nil, limit: 100).results
        let schemaBefore = try await db.writer.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name") }
        let result = try await appResult(db, query: "fees")
        let home = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(recording.id.uuidString)
        XCTAssertEqual(result.title.text, "Calendar title")
        XCTAssertEqual(result.title.text, home.title)
        XCTAssertEqual(result.date, home.date)
        XCTAssertEqual(result.date, event.start)
        XCTAssertEqual(result.start, home.start)
        XCTAssertNotEqual(result.date, recording.date)
        XCTAssertNotEqual(result.date, .distantPast)
        XCTAssertEqual(result.icon, home.icon)
        XCTAssertEqual(result.tileColor, home.tileColor)
        XCTAssertEqual(result.snippet.text, "Speaker 2 · 48:14 Fees Read card fees and pricing with care")
        XCTAssertEqual(result.snippet.runs.filter(\.matched).map(\.text), ["Fees", "fees"])
        XCTAssertEqual(try db.search("fees"), rawBefore)
        XCTAssertEqual(try db.search("fees", from: nil, to: nil, after: nil, limit: 100).results, pageBefore)
        let schemaAfter = try await db.writer.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name") }
        XCTAssertEqual(schemaAfter, schemaBefore)
        XCTAssertTrue(rawBefore[0].snippet.text.contains("**Speaker 2**"))
        XCTAssertNil(rawBefore[0].icon)
        XCTAssertEqual(rawBefore[0].title.text, "Plaud title")
    }

    func testActiveSearchRefreshesCalendarManualTitleAndProfileWithoutQueryEdit() async throws {
        let db = try MeetDatabase(url: nil)
        let recording = try XCTUnwrap(db.save(recording: syntheticRecord("live-presentation", "2026-11-05T23:59:00Z", title: "Plaud title"), transcript: "needle"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "needle"
        await wait(model) { $0.first?.title.text == "Plaud title" }
        let event = CalendarEvent(calendarItemExternalID: "live", calendarID: "calendar", title: "Calendar title",
            start: recording.date, end: recording.date.addingTimeInterval(3600), attendees: [])
        try await db.link(noteID: recording.id, to: event)
        await wait(model) { $0.first?.title.text == "Calendar title" }
        _ = try db.updateCard(recording.id, title: "Renamed title", icon: .emoji("🔥"))
        await wait(model) { $0.first?.title.text == "Renamed title" && $0.first?.icon == "emoji:🔥" }
        _ = try db.updateCard(recording.id, title: "")
        await wait(model) { $0.first?.title.text == "Calendar title" }
        try await db.writer.write { try $0.execute(sql: "UPDATE meetings SET title='Updated calendar'") }
        await wait(model) { $0.first?.title.text == "Updated calendar" }
        model.closeSearch()
    }

    func testCalendarTitleHighlightsUseTheSameUnicodePrefixRulesAsFTS() async throws {
        let db = try MeetDatabase(url: nil)
        let recording = try XCTUnwrap(db.save(recording: syntheticRecord("title-highlights", "2026-11-05T23:59:00Z", title: "Café встречи"), transcript: "needle"))
        let event = CalendarEvent(calendarItemExternalID: "title-highlights", calendarID: "calendar", title: "Planning: Café встречи",
                                  start: recording.date, end: recording.date.addingTimeInterval(3600), attendees: [])
        try await db.link(noteID: recording.id, to: event)
        let latin = try await appResult(db, query: "cafe")
        XCTAssertEqual(latin.title.text, "Planning: Café встречи")
        XCTAssertEqual(latin.title.runs.filter(\.matched).map(\.text), ["Café"])
        let cyrillic = try await appResult(db, query: "встреч")
        XCTAssertEqual(cyrillic.title.runs.filter(\.matched).map(\.text), ["встречи"])
    }

    func testNotesNativeEditorHasAnAccessibleName() async throws {
        let db = try MeetDatabase(url: nil)
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: UUID(), text: "hello")
        defer { window.close() }
        XCTAssertEqual(editor.accessibilityLabel(), "Notes")
        XCTAssertEqual(editor.string, "hello")
    }

    private func appResult(_ db: MeetDatabase, query: String) async throws -> NoteSearchResult {
        let delivered = expectation(description: "app presentation")
        var values: [NoteSearchResult] = []
        let observation = db.observeSearch(query, onError: { XCTFail("\($0)") }, onChange: { values = $0; delivered.fulfill() })
        await fulfillment(of: [delivered], timeout: 3)
        observation.cancel()
        return try XCTUnwrap(values.first)
    }
    private func wait(_ model: MeetModel, _ predicate: @escaping ([NoteSearchResult]) -> Bool) async {
        let delivered = observedExpectation("updated presentation") { predicate(model.searchResults) }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertTrue(predicate(model.searchResults))
    }
}
