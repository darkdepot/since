import XCTest
import GRDB
@testable import MeetKit

/// Regression guards for the data/MCP paths at 2,000 cards (Debug build).
/// Limits are generous (about 10x the measured cost) so a loaded machine stays green.
/// `MEET_PERF_DB=<copy of meet.sqlite>` also prints the same numbers for a real database.
@MainActor final class DataMCPPerformanceTests: XCTestCase {
    /// The fixture's newest recording, with a long transcript and a promise on it.
    static func fixture() throws -> (MeetDatabase, card: UUID, promise: UUID) {
        let (db, now) = try FeedPerformanceTests.fixture()
        let card = MeetDatabase.noteID(for: "plaud-0"), promise = UUID()
        try db.writer.write { db in
            try db.execute(sql: "UPDATE notes SET transcript = ? WHERE id = ?", arguments: [Self.transcript(utterances: 1_500), card.uuidString])
            try db.execute(sql: "INSERT INTO noteSummaries(id, body, writtenAt) VALUES (?, ?, ?)",
                           arguments: [card.uuidString, "# Decisions\n\n**Next** step", MeetDatabase.timestamp(now)])
            try db.execute(sql: """
                INSERT INTO promises(id, title, direction, cardID, quote, quoteAt, createdAt, updatedAt)
                VALUES (?, 'Send the deck', 'owe', ?, 'deck', 19, '2026-11-20T10:00:00.000Z', '2026-11-20T10:00:00.000Z')
                """, arguments: [promise.uuidString, card.uuidString])
        }
        return (db, card, promise)
    }

    /// Meet's own speaker/timecode format, about 150k characters at 1,500 lines.
    static func transcript(utterances: Int) -> String {
        (0..<utterances).map { index in
            "**Speaker \(index % 4 + 1)** · \(index / 60):\(String(format: "%02d", index % 60))\n"
                + "Угу. Так, давайте начнём обсуждать каникулы и билеты, следующий пункт про гостиницы \(index)."
        }.joined(separator: "\n\n")
    }

    func testMCPReadsByIDDoNotResolveEveryCard() throws {
        let (db, card, promise) = try Self.fixture()
        let server = MeetMCPServer(database: db)
        let meeting = try best(of: 5) { _ = try server.call("get_meeting", ["meeting": card.uuidString]) }
        let transcript = try best(of: 5) { _ = try server.call("get_transcript", ["meeting": card.uuidString]) }
        let documents = try best(of: 5) { _ = try server.call("list_documents", ["meeting": card.uuidString]) }
        let promiseRead = try best(of: 5) { _ = try server.call("get_promise", ["id": promise.uuidString]) }
        print("perf get_meeting=\(meeting) get_transcript=\(transcript) list_documents(meeting)=\(documents) get_promise=\(promiseRead) ms")
        XCTAssertLessThan(meeting, 50, "get_meeting by id took \(meeting) ms")
        XCTAssertLessThan(transcript, 50, "get_transcript by id took \(transcript) ms")
        XCTAssertLessThan(documents, 50, "list_documents(meeting) by id took \(documents) ms")
        // The quote anchor parses the 150k transcript once (about 45 ms of it).
        XCTAssertLessThan(promiseRead, 250, "get_promise took \(promiseRead) ms")
    }

    func testOpeningALongTranscriptKeepsTheMainActorFree() throws {
        let text = Self.transcript(utterances: 1_500)
        let parse = try best(of: 3) { _ = TranscriptUtterance.parse(text) }
        print("perf transcript parse(150k)=\(parse) ms")
        XCTAssertLessThan(parse, 1_500, "Parsing a 150k transcript took \(parse) ms")
    }

    func testSecondaryPathsStayCheap() throws {
        let (db, card, _) = try Self.fixture()
        // One keystroke of app search over 300 transcripts of about 30k characters.
        let text = Self.transcript(utterances: 300)
        try db.writer.write { db in
            try db.execute(sql: "UPDATE notes SET transcript = ? WHERE id IN (SELECT id FROM notes ORDER BY start DESC LIMIT 300 OFFSET 1)", arguments: [text])
        }
        let oneLetter = try firstSearch(db, "к")
        let word = try firstSearch(db, "каникулы")
        // A metadata-only update of a recording with a long transcript (Plaud re-import).
        var duration = 1800
        let metadata = try best(of: 3) {
            duration += 1
            try db.writer.write { try $0.execute(sql: "UPDATE notes SET durationSeconds = ? WHERE id = ?", arguments: [duration, card.uuidString]) }
        }
        let body = String(repeating: "## Section\n\n**Bold** point with [link](https://example.com) and `code`.\n\n", count: 80)
        let summary = try best(of: 3) { _ = SummaryDocument(summary: NoteSummary(id: card, body: body, writtenAt: "2026-11-20T10:00:00.000Z"), signature: "S") }
        print("perf search(1 letter)=\(oneLetter) search(word)=\(word) metadata update=\(metadata) summary document init=\(summary) ms")
        XCTAssertLessThan(oneLetter, 100, "One letter of search took \(oneLetter) ms")
        XCTAssertLessThan(word, 500, "A search word took \(word) ms")
        XCTAssertLessThan(metadata, 5, "A duration update re-indexed the transcript: \(metadata) ms")
    }

    /// Selecting a meeting returns at once; the 150k transcript arrives parsed a moment later.
    func testSelectingALongTranscriptDoesNotParseOnTheMainActor() async throws {
        let (db, card, _) = try Self.fixture()
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
        for _ in 0..<2000 where model.feedItems.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        PreparedTranscript.cache.removeAll()
        let start = CFAbsoluteTimeGetCurrent()
        model.selectedID = card
        let select = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertTrue(model.transcriptLoading)
        for _ in 0..<2000 where model.selectedUtterances == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.selectedUtterances?.count, 1_500)
        XCTAssertFalse(model.transcriptLoading)
        print("perf select long transcript (main actor)=\(select) ms")
        XCTAssertLessThan(select, 60, "Selecting a meeting with a 150k transcript took \(select) ms on the main actor")
    }

    /// The summary is parsed once per write, not on every render of the page.
    func testSummaryIsPreparedOncePerWrite() async throws {
        let (db, card, _) = try Self.fixture()
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
        for _ in 0..<2000 where model.feedItems.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selectedID = card
        let first = try XCTUnwrap(model.preparedSummary)
        XCTAssertEqual(first.document.markdown, SummaryDisplay.document("# Decisions\n\n**Next** step").markdown)
        let render = try best(of: 3) { for _ in 0..<100 { _ = SummaryDocument(prepared: first, signature: "S") } }
        XCTAssertLessThan(render, 50, "100 page renders took \(render) ms")
        _ = try await db.setSummary(id: card, markdown: "# Other")
        for _ in 0..<2000 where model.preparedSummary?.summary.body != "# Other" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotEqual(model.preparedSummary?.key, first.key)
    }

    func testRealDatabaseNumbers() throws {
        guard let path = ProcessInfo.processInfo.environment["MEET_PERF_DB"] else { throw XCTSkip("MEET_PERF_DB is not set") }
        // A private copy, migrated to this build like Meet would (the given file is never written).
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meet-perf-\(UUID().uuidString).sqlite")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: url)
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        try MeetDatabase(url: url).writer.close()
        let db = try MeetDatabase(readOnlyAt: url)
        let longest = try XCTUnwrap(db.writer.read { try String.fetchOne($0, sql: "SELECT id FROM notes ORDER BY length(transcript) DESC LIMIT 1") })
        let helper = MeetMCPServer(url: url, socketDirectory: URL(fileURLWithPath: "/nonexistent-meet-test"))
        let server = MeetMCPServer(database: db)
        let meeting = try best(of: 5) { _ = try server.call("get_meeting", ["meeting": longest]) }
        let helperMeeting = try best(of: 5) { _ = try helper.call("get_meeting", ["meeting": longest]) }
        let transcript = try best(of: 5) { _ = try helper.call("get_transcript", ["meeting": longest]) }
        let list = try best(of: 5) { _ = try helper.call("list_meetings", ["query": "кани"]) }
        let text = try XCTUnwrap(db.writer.read { try String.fetchOne($0, sql: "SELECT transcript FROM notes WHERE id = ?", arguments: [longest]) })
        let parse = try best(of: 3) { _ = TranscriptUtterance.parse(text) }
        print("perf real get_meeting(shared db)=\(meeting) helper get_meeting=\(helperMeeting) get_transcript=\(transcript) list_meetings(query)=\(list) parse=\(parse) ms")
    }

    /// Time from starting the observation to its first value on the main actor.
    private func firstSearch(_ db: MeetDatabase, _ query: String) throws -> Double {
        var result = Double.infinity
        for _ in 0..<3 {
            let done = expectation(description: query)
            let start = CFAbsoluteTimeGetCurrent()
            var elapsed = 0.0
            let token = db.observeSearch(query, onError: { _ in done.fulfill() }, onChange: { _ in elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000; done.fulfill() })
            wait(for: [done], timeout: 30)
            token.cancel()
            result = min(result, elapsed)
        }
        return result
    }

    private func best(of runs: Int, _ body: () throws -> Void) throws -> Double {
        var result = Double.infinity
        for _ in 0..<runs {
            let start = CFAbsoluteTimeGetCurrent(); try body()
            result = min(result, (CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        return result
    }
}
