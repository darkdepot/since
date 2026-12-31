import XCTest
@testable import MeetKit

/// Exercises the public importer against an in-memory database and the actual MCP adapter.
final class BulkIsolationTests: XCTestCase {
    func testDistinctAllInvalidMiddlePagesKeepEarlierAndLaterRecordsInSyncAndPeriod() async throws {
        for range in [false, true] {
            let transport = BulkTransport(try [
                .success(page(id: "first", count: 100)), .success(page(id: "invalid-a", count: 100, valid: false)),
                .success(page(id: "invalid-b", count: 100, valid: false)),
                .success(page(id: "last", count: 1)), .success(toolResult("[]")), .success(toolResult("[]"))
            ])
            let store = try MeetDatabase(url: nil), importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
            let date = try syntheticRecord("date", "2026-11-03T08:00:00")
            do { try await run(importer, range: range, first: date, last: date); XCTFail("Bad page must remain visible") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
            let notes = try store.notes()
            XCTAssertEqual(Set(notes.map(\.plaudID)), ["first", "last"])
            let failures = await importer.failures
            XCTAssertEqual(failures.count, 2)
            let calls = await transport.calls
            XCTAssertEqual(calls.filter { $0.tool == .listFiles }.map { $0.arguments["page"] }, [.number(1), .number(2), .number(3), .number(4)])
        }
    }

    func testMalformedMiddlePageIsSkippedAndRangeKeepsAccumulatedResults() async throws {
        let transport = BulkTransport(try [.success(page(id: "first", count: 100)), .success(toolResult("malformed page")), .success(page(id: "last", count: 1))])
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03"))
        XCTAssertEqual(Set(result.data.map(\.id)), ["first", "last"])
        XCTAssertEqual(result.errors, [.invalidResponse])
    }

    func testRepeatedInvalidRangePageStopsWithoutDiscardingEarlierRecords() async throws {
        let invalid = try page(id: "invalid", count: 100, valid: false, number: 2)
        let repeated = try page(id: "invalid", count: 100, valid: false, number: 3)
        let wrapped = try toolResult("<untrusted-user-data-0123456789abcdef source=\"plaud-recording\">\n" + invalid.checkedText() + "\n</untrusted-user-data-0123456789abcdef>")
        let transport = BulkTransport(try [.success(page(id: "first", count: 100)), .success(wrapped), .success(repeated)])
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03"))
        XCTAssertEqual(result.data.map(\.id), ["first"])
        XCTAssertEqual(result.errors, [.invalidResponse, .invalidResponse])
        let count = await transport.calls.count
        XCTAssertEqual(count, 3)
    }

    func testLateRangeTransportErrorKeepsPriorRecordsAndErrorType() async throws {
        for expectedError in [PlaudError.network, .authenticationExpired] {
            let transport = BulkTransport(try [.success(page(id: "first", count: 100)), .failure(expectedError), .success(toolResult("[]"))])
            let store = try MeetDatabase(url: nil), importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
            let date = try syntheticRecord("date", "2026-11-03T08:00:00")
            do { try await run(importer, range: true, first: date, last: date); XCTFail("List failure must surface") }
            catch { XCTAssertEqual(error as? PlaudError, expectedError) }
            let notes = try store.notes()
            XCTAssertEqual(notes.map(\.plaudID), ["first"])
            let failures = await importer.failures
            XCTAssertEqual(failures.first?.error as? PlaudError, expectedError)
        }
    }

    func testRangeCancellationIsNotConvertedToPartialSuccess() async throws {
        let transport = BulkTransport(try [.success(page(id: "first", count: 100)), .failure(.cancelled), .success(page(id: "last", count: 1))])
        do { _ = try await MCPPlaudSource(transport: transport).recordings(.init(dateFrom: "2026-11-03")); XCTFail("Expected cancellation") }
        catch { XCTAssertEqual(error as? PlaudError, .cancelled) }
        let count = await transport.calls.count
        XCTAssertEqual(count, 2)
    }

    private func run(_ importer: PlaudImporter, range: Bool, first: PlaudRecording, last: PlaudRecording) async throws {
        if range { try await importer.importPeriod(from: first.start, through: last.start, timeZone: .gmt) }
        else { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: first.start, lastSync: nil, lastFullScan: nil), now: last.start, manual: true) }
    }

    private func page(id: String, count: Int, valid: Bool = true, number: Int = 1) throws -> MCPToolResult {
        let rows: [[String: Any]] = (0..<count).map { _ in
            ["id": id, "name": "Synthetic", "start_at": valid ? "2026-11-03T08:00:00" : "invalid", "duration": 60000]
        }
        let data = try JSONSerialization.data(withJSONObject: ["data": rows, "page": number, "page_size": 100])
        return try toolResult(String(decoding: data, as: UTF8.self))
    }
}

private actor BulkTransport: PlaudTransport {
    var calls: [StubTransport.Call] = []
    private var replies: [Result<MCPToolResult, PlaudError>]
    init(_ replies: [Result<MCPToolResult, PlaudError>]) { self.replies = replies }
    func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) async throws -> MCPToolResult {
        calls.append(.init(tool: tool, arguments: arguments, timeout: timeout))
        guard !replies.isEmpty else { throw PlaudError.invalidResponse }
        return try replies.removeFirst().get()
    }
}

extension BulkIsolationTests {
    func testFailedFetchPreservesCachedTextAndDoesNotStarveHealthyRecording() async throws {
        for range in [false, true] {
            let bad = try syntheticRecord("cached", "2026-11-03T09:00:00")
            let good = try syntheticRecord("healthy", "2026-11-03T08:00:00")
            let database = try MeetDatabase(url: nil)
            let original = try XCTUnwrap(database.save(recording: bad, transcript: "Keep cached text"))
            let source = ImportSource([[bad, good]])
            await source.failTranscript(bad.id, .network)
            await source.setTranscript(good.id, [syntheticTranscript()])
            let importer = PlaudImporter(source: source, database: database)
            do { try await run(importer, range: range, first: good, last: bad); XCTFail("Fetch failure must remain visible") }
            catch { XCTAssertEqual(error as? PlaudError, .network) }
            let notes = try database.notes()
            XCTAssertEqual(notes.first { $0.plaudID == bad.id }?.transcript, "Keep cached text")
            XCTAssertEqual(notes.first { $0.plaudID == bad.id }?.transcriptSHA256, original.transcriptSHA256)
            XCTAssertEqual(notes.first { $0.plaudID == good.id }?.transcriptStatus, .ready)
        }
    }
}
