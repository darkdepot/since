import XCTest
@testable import MeetKit

final class RangeLimitTests: XCTestCase {
    @MainActor
    func testThreeConsecutiveUnparseablePagesSavePriorRecordsAndShowIncompleteRange() async throws {
        let transport = RangeTransport(try [page("first", count: 100), page("second", count: 100),
            toolResult("bad page 3"), toolResult("bad page 4"), toolResult("bad page 5"), page("must-not-fetch", count: 1)])
        let date = try XCTUnwrap(PlaudTime.parseUTC("2026-11-03T08:00:00"))
        let database = try MeetDatabase(url: nil)
        let model = MeetModel(source: MCPPlaudSource(transport: transport), database: database, preferences: MemoryFeedPreferences(date))
        await model.performImport(from: date, through: date)
        await model.waitForNotes { $0.count == 2 && $0.allSatisfy { $0.transcriptStatus == .ready } }
        XCTAssertEqual(Set(model.notes.map(\.plaudID)), ["first", "second"])
        XCTAssertEqual(model.syncError, "Plaud could not finish loading this period. Saved meetings are kept. Try a smaller date range.")
        XCTAssertNil(model.importMessage, "A capped import must not report complete")
        XCTAssertFalse(model.busy)
        let calls = await transport.calls
        XCTAssertEqual(calls.filter { $0.tool == .listFiles }.count, 5)
        for note in try database.notes() {
            XCTAssertEqual(note.transcriptStatus, .ready)
            XCTAssertEqual(note.transcript, "**Speaker 1** · 00:42\nSynthetic range transcript\n")
        }
    }

    func testDecodedPageResetsConsecutiveUnparseableCount() async throws {
        let transport = RangeTransport(try [page("first", count: 100), toolResult("bad 2"), toolResult("bad 3"),
            page("second", count: 100), toolResult("bad 5"), toolResult("bad 6"), page("last", count: 1)])
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03"))
        XCTAssertEqual(Set(result.data.map(\.id)), ["first", "second", "last"])
        XCTAssertEqual(result.errors, Array(repeating: .invalidResponse, count: 4))
        let count = await transport.calls.count
        XCTAssertEqual(count, 7)
    }

    func testTotalLimitStopsBeforePage201AndReturnsPriorRecordsWithIncompleteRange() async throws {
        var replies = try [page("first", count: 100)]
        for number in 2...200 { replies.append(try invalidRows(number)) }
        replies.append(try page("must-not-fetch", count: 1))
        let transport = RangeTransport(replies)
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03"))
        XCTAssertEqual(result.data.map(\.id), ["first"])
        XCTAssertEqual(result.errors.filter { $0 == .incompleteRange }, [.incompleteRange])
        XCTAssertEqual(result.invalidRecordCount, 19_900)
        let calls = await transport.calls
        XCTAssertEqual(calls.count, 200)
        XCTAssertEqual(calls.last?.arguments["page"], .number(200))
    }

    func testShortTerminalPage200DoesNotReportIncompleteRange() async throws {
        var replies = try [page("first", count: 100)]
        for number in 2...199 { replies.append(try invalidRows(number)) }
        replies.append(try page("last", count: 1))
        let transport = RangeTransport(replies)
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03"))
        XCTAssertEqual(Set(result.data.map(\.id)), ["first", "last"])
        XCTAssertFalse(result.errors.contains(.incompleteRange))
        XCTAssertEqual(result.invalidRecordCount, 19_800)
        let count = await transport.calls.count
        XCTAssertEqual(count, 200)
    }

    @MainActor
    func testToolLevelErrorAfterTwoGoodPagesKeepsAndSavesAccumulatedRecords() async throws {
        let nonText = try JSONDecoder().decode(MCPToolResult.self, from: Data(#"{"content":[{"type":"image"}],"isError":false}"#.utf8))
        let cases: [(MCPToolResult, PlaudError)] = try [
            (toolResult("Network fetch failed", isError: true), .network),
            (toolResult("API error: 401 Unauthorized", isError: true), .authenticationExpired),
            (nonText, .invalidResponse)
        ]
        for (errorResult, expectedError) in cases {
            let transport = RangeTransport(try [page("first", count: 100), page("second", count: 100), errorResult])
            let date = try XCTUnwrap(PlaudTime.parseUTC("2026-11-03T08:00:00"))
            let preferences = MemoryFeedPreferences(date)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("meet.sqlite")
            let database = try MeetDatabase(url: url)
            do {
                let model = MeetModel(source: MCPPlaudSource(transport: transport), database: database, preferences: preferences)
                await model.performImport(from: date, through: date)
                await model.waitForNotes { $0.count == 2 && $0.allSatisfy { $0.transcriptStatus == .ready } }
                XCTAssertEqual(Set(model.notes.map(\.plaudID)), ["first", "second"])
                XCTAssertEqual(model.syncError, expectedError.localizedDescription)
                XCTAssertNil(model.importMessage)
                XCTAssertNil(preferences.lastSync)
                XCTAssertNil(preferences.lastFullScan)
            }
            try database.writer.close()
            // A fresh pool must read committed rows and text after the failed import.
            let reopened = try MeetDatabase(url: url)
            XCTAssertFalse(reopened.wasCreated)
            let reloaded = try reopened.notes()
            XCTAssertEqual(Set(reloaded.map(\.plaudID)), ["first", "second"])
            XCTAssertTrue(reloaded.allSatisfy { $0.transcriptStatus == .ready })
            for note in reloaded {
                XCTAssertEqual(note.transcript, "**Speaker 1** · 00:42\nSynthetic range transcript\n")
            }
            let calls = await transport.calls
            XCTAssertEqual(calls.filter { $0.tool == .listFiles }.count, 3)
            let transcriptIDs = calls.filter { $0.tool == .transcript }.compactMap { call -> String? in
                if case .string(let id)? = call.arguments["file_id"] { return id }
                return nil
            }
            XCTAssertEqual(Set(transcriptIDs), ["first", "second"])
            try reopened.writer.close()
        }
    }

    private func page(_ id: String, count: Int) throws -> MCPToolResult {
        let rows: [[String: Any]] = (0..<count).map { _ in
            ["id": id, "name": "Synthetic", "start_at": "2026-11-03T08:00:00", "duration": 60000]
        }
        return try toolResult(String(decoding: JSONSerialization.data(withJSONObject: ["data": rows, "page": 1, "page_size": 100]), as: UTF8.self))
    }

    private func invalidRows(_ number: Int) throws -> MCPToolResult {
        // Distinct but decodable data arrays: exercise the total-page bound
        // independently of the consecutive undecodable-response bound.
        var rows: [Any] = Array(repeating: NSNull(), count: 100)
        rows[0] = number
        return try toolResult(String(decoding: JSONSerialization.data(withJSONObject: ["data": rows, "page": number, "page_size": 100]), as: UTF8.self))
    }
}

private actor RangeTransport: PlaudTransport {
    var calls: [StubTransport.Call] = []
    private var replies: [MCPToolResult]
    init(_ replies: [MCPToolResult]) { self.replies = replies }
    func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) async throws -> MCPToolResult {
        calls.append(.init(tool: tool, arguments: arguments, timeout: timeout))
        if tool == .transcript {
            return try toolResult(#"{"total":1,"offset":0,"limit":500,"next_cursor":null,"segments":[{"segment_uid":"synthetic","start_time":42000,"end_time":45000,"content":"Synthetic range transcript","speaker":"Speaker 1"}]}"#)
        }
        guard tool == .listFiles, !replies.isEmpty else { throw PlaudError.invalidResponse }
        return replies.removeFirst()
    }
}
