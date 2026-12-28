import XCTest
import Combine
import GRDB
@testable import MeetKit

@MainActor final class SearchModelTests: XCTestCase {
    func testTypingClearNavigationOpenAndEscapeLeaveFeedSelectionCorrect() async throws {
        let database = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(database.save(recording: syntheticRecord("first", "2026-11-05T08:00:00", title: "Card fees"), transcript: "card fees"))
        _ = try database.save(recording: syntheticRecord("second", "2026-11-03T08:00:00", title: "Card"), transcript: "fees")
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
        model.openSearch()
        XCTAssertTrue(model.searchPresented)
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.highlightedSearchID)
        let clock = ContinuousClock(), start = clock.now
        model.searchQuery = "card fees"
        XCTAssertLessThan(start.duration(to: clock.now), .milliseconds(150))
        await wait(model) { $0.count == 2 }
        XCTAssertEqual(model.highlightedSearchID, model.searchResults.first?.id)
        model.moveSearchHighlight(1)
        XCTAssertEqual(model.highlightedSearchID, model.searchResults[1].id)
        model.moveSearchHighlight(1)
        XCTAssertEqual(model.highlightedSearchID, model.searchResults[1].id)
        model.moveSearchHighlight(-1)
        XCTAssertEqual(model.highlightedSearchID, model.searchResults[0].id)
        model.highlightSearchResult(first.id)
        model.clearSearch()
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertTrue(model.searchPresented)
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.highlightedSearchID)
        model.searchQuery = "nothingmatches"
        XCTAssertTrue(model.searchResults.isEmpty)
        model.openSearchResult() // Enter does nothing when there is no highlighted result.
        XCTAssertTrue(model.searchPresented)
        model.searchQuery = "fees"
        await wait(model) { $0.count == 2 }
        model.highlightSearchResult(first.id)
        model.openSearchResult()
        XCTAssertFalse(model.searchPresented)
        XCTAssertEqual(model.selectedID, first.id)
        await model.waitForTranscript(.ready("card fees"))
        model.openSearch(); model.closeSearch() // Escape/scrim share closeSearch.
        XCTAssertFalse(model.searchPresented)
        XCTAssertEqual(model.selectedID, first.id)
    }
    func testUnchangedQueryObservesInsertTranscriptOnlyUpdateTombstoneAndReset() async throws {
        let database = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "встреч"
        XCTAssertTrue(model.searchResults.isEmpty)
        let first = try XCTUnwrap(database.save(recording: syntheticRecord("live", "2026-11-03T08:00:00", title: "Remote"), transcript: "Встреча"))
        await wait(model) { $0.map(\.id) == [first.id] }
        try await database.writer.write { try $0.execute(sql: "UPDATE notes SET transcript='other' WHERE id=?", arguments: [first.id.uuidString]) }
        await wait(model) { $0.isEmpty }
        try await database.writer.write { try $0.execute(sql: "UPDATE notes SET transcript='Встречи' WHERE id=?", arguments: [first.id.uuidString]) }
        await wait(model) { $0.count == 1 }
        try await database.writer.write { try $0.execute(sql: "INSERT INTO deletedPlaudIDs (id, plaudID) VALUES (?, 'live')", arguments: [first.id.uuidString]) }
        await wait(model) { $0.isEmpty }
        // A row remains locally until T4 cleanup. The search must already hide it.
        let storedCount = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM notes") }
        XCTAssertEqual(storedCount, 1)
        let second = try XCTUnwrap(database.save(recording: syntheticRecord("reset", "2026-11-03T08:00:00"), transcript: "Встреча"))
        await wait(model) { $0.map(\.id) == [second.id] }
        try await database.deleteLocalData()
        await wait(model) { $0.isEmpty }
        XCTAssertNil(model.highlightedSearchID)
        XCTAssertEqual(model.searchQuery, "встреч")
    }
    func testHoverChangesHighlightWithoutIssuingScrollRequest() async throws {
        let database = try MeetDatabase(url: nil)
        for id in ["hover-a", "hover-b"] {
            _ = try database.save(recording: syntheticRecord(id, "2026-11-05T08:00:00", title: "Card fees"), transcript: "fees")
        }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "card"
        await wait(model) { $0.count == 2 }
        let hoveredID = try XCTUnwrap(model.searchResults.last?.id)
        XCTAssertNotEqual(model.highlightedSearchID, hoveredID)
        // Observe the same event that the results view consumes for scrollTo.
        let scrollRequests = ObservedValues { model.searchScrollRequest }
        model.highlightSearchResult(hoveredID)
        XCTAssertEqual(model.highlightedSearchID, hoveredID)
        XCTAssertTrue(scrollRequests.values.compactMap { $0?.noteID }.isEmpty, "Pointer highlight must never request scrolling")
    }
    func testKeyboardRequestsScrollOnEveryNavigationEvenAtTheSameBoundaryRow() async throws {
        let database = try MeetDatabase(url: nil)
        for id in ["keyboard-a", "keyboard-b"] {
            _ = try database.save(recording: syntheticRecord(id, "2026-11-05T08:00:00", title: "Card fees"), transcript: "fees")
        }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch()
        model.moveSearchHighlight(1)
        XCTAssertNil(model.searchScrollRequest)
        model.searchQuery = "card"
        await wait(model) { $0.count == 2 }
        let first = try XCTUnwrap(model.searchResults.first?.id)
        let last = try XCTUnwrap(model.searchResults.last?.id)
        XCTAssertNotEqual(first, last)
        XCTAssertNil(model.searchScrollRequest)
        let scrollRequests = ObservedValues { model.searchScrollRequest }
        model.moveSearchHighlight(1)
        let down = try XCTUnwrap(model.searchScrollRequest)
        XCTAssertEqual(down.noteID, last)
        XCTAssertEqual(model.highlightedSearchID, last)
        model.moveSearchHighlight(1)
        let repeatedDown = try XCTUnwrap(model.searchScrollRequest)
        XCTAssertEqual(repeatedDown.noteID, last)
        XCTAssertNotEqual(down, repeatedDown, "Repeated Down must be a new scroll event even on the same row")
        model.highlightSearchResult(first)
        XCTAssertEqual(model.highlightedSearchID, first)
        XCTAssertEqual(model.searchScrollRequest, repeatedDown, "Hover must not create or replace a scroll event")
        model.moveSearchHighlight(-1)
        let up = try XCTUnwrap(model.searchScrollRequest)
        XCTAssertEqual(up.noteID, first)
        model.moveSearchHighlight(-1)
        let repeatedUp = try XCTUnwrap(model.searchScrollRequest)
        XCTAssertEqual(repeatedUp.noteID, first)
        XCTAssertNotEqual(up, repeatedUp, "Repeated Up must be a new scroll event even on the same row")
        let requests = scrollRequests.values.compactMap { $0 }
        XCTAssertEqual(requests.map(\.noteID), [last, last, first, first])
        XCTAssertEqual(Set(requests.map(\.id)).count, 4)
        model.clearSearch()
        XCTAssertNil(model.searchScrollRequest)
        model.moveSearchHighlight(1)
        XCTAssertNil(model.searchScrollRequest)
    }
    func testObservationStartsAsynchronouslyAndDeliversOnMainActor() async throws {
        let database = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(database.save(recording: syntheticRecord("async-first", "2026-11-05T08:00:00"), transcript: "needle"))
        let initial = XCTestExpectation(description: "initial Search delivery")
        let updated = XCTestExpectation(description: "live Search delivery")
        var starting = true
        var deliveries = 0
        let observation = database.observeSearch("needle", onError: { error in
            XCTFail("Search observation failed: \(error)")
        }, onChange: { results in
            MainActor.assertIsolated()
            XCTAssertFalse(starting, "Starting Search must not synchronously deliver its initial fetch")
            deliveries += 1
            if results.count == 1 {
                XCTAssertEqual(results.map(\.id), [first.id])
                initial.fulfill()
            } else if results.count == 2 {
                updated.fulfill()
            }
        })
        XCTAssertEqual(deliveries, 0, "observeSearch must return before any delivery")
        starting = false
        await fulfillment(of: [initial], timeout: 3)
        _ = try database.save(recording: syntheticRecord("async-second", "2026-11-05T08:00:00"), transcript: "needle")
        await fulfillment(of: [updated], timeout: 3)
        XCTAssertEqual(deliveries, 2)
        observation.cancel()
    }
    func testSupersededQueryNeverOverwritesNewerResults() async throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("old-query", "2026-11-05T08:00:00"), transcript: "obsolete")
        let latest = try XCTUnwrap(database.save(recording: syntheticRecord("new-query", "2026-11-05T08:00:00"), transcript: "current"))
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch()
        let delivered = ObservedValues { model.searchResults } willChange: { _ in MainActor.assertIsolated() }
        // Both edits happen before the main actor can deliver either initial value.
        model.searchQuery = "obsolete"
        model.searchQuery = "current"
        XCTAssertTrue(model.searchResults.isEmpty)
        await wait(model) { $0.map(\.id) == [latest.id] }
        // A database change also matches the cancelled query; only the current one may publish.
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE notes SET title='Changed'")
        }
        await wait(model) { $0.map(\.id) == [latest.id] && $0.first?.title.text == "Changed" }
        let deliveredIDs = delivered.values.filter { !$0.isEmpty }.map { $0.map(\.id) }
        XCTAssertGreaterThanOrEqual(deliveredIDs.count, 2)
        XCTAssertTrue(deliveredIDs.allSatisfy { $0 == [latest.id] })
        XCTAssertEqual(model.searchQuery, "current")
    }
    func testNextCharacterKeepsPreviousResultsUntilDelivery() async throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("pending", "2026-11-05T08:00:00", title: "Card fees"), transcript: "fees")
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "car"
        await wait(model) { $0.count == 1 }
        let previous = model.searchResults
        let highlight = model.highlightedSearchID
        let publications = ObservedValues { model.searchResults }
        // No suspension: the replacement observation cannot have delivered yet.
        model.searchQuery = "card"
        XCTAssertEqual(model.searchResults, previous, "Typing must retain the previous list while the new query is pending")
        XCTAssertEqual(model.highlightedSearchID, highlight)
        XCTAssertTrue(model.searchPending)
        XCTAssertFalse(publications.values.contains(where: \.isEmpty), "A query edit must not publish a transient empty result")
        // Enter never opens the previous query's list: it runs the current query at once
        // and opens its first result (here the same recording also matches «card»).
        model.openSearchResult() // Enter
        XCTAssertTrue(model.searchPresented, "CA-20: the Enter search runs off the main thread")
        for _ in 0..<400 where model.searchPresented { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.selectedID, previous[0].id)
        XCTAssertFalse(model.searchPresented)
        XCTAssertTrue(model.searchResults.isEmpty)
        withExtendedLifetime(publications) {}
    }
    func testConfirmedNoMatchesAndClearCloseResetPendingResults() async throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("clear-pending", "2026-11-05T08:00:00", title: "Card fees"), transcript: "fees")
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "card"
        await waitForDelivery(model)
        XCTAssertEqual(model.searchResults.count, 1)
        model.searchQuery = "no matches"
        XCTAssertTrue(model.searchPending)
        XCTAssertEqual(model.searchResults.count, 1)
        await waitForDelivery(model)
        XCTAssertFalse(model.searchPending)
        XCTAssertTrue(model.searchResults.isEmpty, "A completed zero-result query may show No notes match")
        model.searchQuery = "card"
        await waitForDelivery(model)
        model.searchQuery = "car"
        model.searchQuery = "   \n"
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.highlightedSearchID)
        XCTAssertFalse(model.searchPending)
        model.searchQuery = "card"
        await waitForDelivery(model)
        model.searchQuery = "car"
        model.closeSearch()
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.highlightedSearchID)
        XCTAssertFalse(model.searchPending)
        model.openSearch()
        await waitForDelivery(model)
        XCTAssertEqual(model.searchResults.count, 1)
        model.openSearchResult() // Enter is enabled again for the current delivery.
        XCTAssertFalse(model.searchPresented)
        XCTAssertNotNil(model.selectedID)
    }
    func testDatesUseEnglishLocalDayAnd24HourTime() throws {
        let database = try MeetDatabase(url: nil)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-05T08:00:00Z"))
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        XCTAssertEqual(model.searchDay(now), "Today")
        let previous = try XCTUnwrap(PlaudTime.parseUTC("2026-10-27T17:29:00Z"))
        XCTAssertEqual(model.searchDay(previous), "Tue, Oct 27")
        XCTAssertEqual(model.formatted(previous, "HH:mm"), "17:29")
    }
    private func waitForDelivery(_ model: MeetModel) async {
        let delivered = expectation(description: "current Search query completed") { !model.searchPending }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertFalse(model.searchPending)
    }
    private func wait(_ model: MeetModel, predicate: @escaping ([NoteSearchResult]) -> Bool) async {
        let delivered = expectation(description: "search observation delivered") { predicate(model.searchResults) }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertTrue(predicate(model.searchResults))
    }
}
