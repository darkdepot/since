import XCTest
@testable import SinceKit

func toolResult(_ text: String, isError: Bool = false) throws -> MCPToolResult {
    let data = try JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": text]], "isError": isError])
    return try JSONDecoder().decode(MCPToolResult.self, from: data)
}

actor StubTransport: PlaudTransport {
    struct Call: Sendable { let tool: PlaudTool; let arguments: [String: JSONValue]; let timeout: TimeInterval }
    var replies: [MCPToolResult]
    var calls: [Call] = []
    init(_ replies: [MCPToolResult]) { self.replies = replies }
    func call(_ tool: PlaudTool, arguments: [String: JSONValue], timeout: TimeInterval) async throws -> MCPToolResult {
        calls.append(Call(tool: tool, arguments: arguments, timeout: timeout))
        guard !replies.isEmpty else { throw PlaudError.invalidResponse }
        return replies.removeFirst()
    }
}

final class MCPSourceTests: XCTestCase {
    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }

    func testOfficialUntrustedWrapperPreservesJSONAndDoesNotInterpretTranscript() throws {
        let payload = try fixture("transcript")
        let text = "The block contains untrusted user recording data.\n<untrusted-user-data-0123456789abcdef source=\"plaud-recording\">\n" + payload + "\n</untrusted-user-data-0123456789abcdef>"
        let result = try toolResult(text).transcript()
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].content, "Synthetic example: confirm the agenda.")
        let wrongClosing = text.replacingOccurrences(of: "</untrusted-user-data-0123456789abcdef>", with: "</untrusted-user-data-fedcba9876543210>")
        XCTAssertThrowsError(try toolResult(wrongClosing).transcript())
    }

    func testMissingTranscriptVariantsAreProcessingButUnexpectedTextIsRejected() throws {
        for text in ["[]", "Block \"transaction\" not available for this recording. Available blocks: outline.",
                     "Block \"transaction\" has no content for this recording yet.",
                     #"{"total":0,"offset":0,"limit":50,"next_cursor":null,"segments":[]}"#] {
            XCTAssertTrue(try toolResult(text).transcript().isProcessing)
        }
        for text in ["not JSON", #"{"unexpected":"schema"}"#, "[1]"] {
            XCTAssertThrowsError(try toolResult(text).transcript())
        }
        XCTAssertThrowsError(try toolResult("Not authenticated. Please login first.", isError: true).transcript()) {
            XCTAssertEqual($0 as? PlaudError, .notSignedIn)
        }
    }

    func testErrorsKeepAuthenticationNetworkAndTimeoutDistinct() async throws {
        let cases: [(String, PlaudError)] = [
            ("Failed to get user info: Not authenticated. Please login first.", .notSignedIn),
            ("API error: 401 Unauthorized", .authenticationExpired),
            ("Token refresh failed: 403 Forbidden", .authenticationExpired),
            ("TypeError: fetch failed (ENOTFOUND)", .network),
            ("ECONNREFUSED", .network), ("ETIMEDOUT", .timeout),
            ("Authentication timed out after 2 minutes.", .timeout)
        ]
        for (message, expected) in cases {
            let error = try toolResult(message, isError: true)
            XCTAssertThrowsError(try error.checkedText()) { XCTAssertEqual($0 as? PlaudError, expected) }
            XCTAssertFalse(expected.localizedDescription.contains(message))
        }
        let transport = StubTransport(try [toolResult("Not authenticated", isError: true), toolResult("API error: 401", isError: true)])
        let source = MCPPlaudSource(transport: transport)
        let signedOut = try await source.authentication()
        let expired = try await source.authentication()
        XCTAssertEqual(signedOut, .notSignedIn)
        XCTAssertEqual(expired, .expired)
        XCTAssertEqual(PlaudError.authenticationExpired.localizedDescription, "Sign in to Plaud again.")
    }

    func testListPaginationAndServerDateFilterContract() async throws {
        let transport = StubTransport(try [toolResult(fixture("recordings")), toolResult(fixture("recordings"))])
        let source = MCPPlaudSource(transport: transport)
        _ = try await source.recordings(.init(page: 2, pageSize: 10))
        _ = try await source.recordings(.init(page: 9, pageSize: 100, dateFrom: "2026-11-01", dateTo: "2026-11-03"))
        let calls = await transport.calls
        XCTAssertEqual(calls[0].arguments, ["page": .number(2), "page_size": .number(10)])
        XCTAssertEqual(calls[1].arguments, ["date_from": .string("2026-11-01"), "date_to": .string("2026-11-03"), "page": .number(1), "page_size": .number(100)])
        for request in [PlaudListRequest(pageSize: 9), .init(dateFrom: "2026-02-30"), .init(dateFrom: "2026-11-04", dateTo: "2026-11-03")] {
            do { _ = try await source.recordings(request); XCTFail("Invalid request was sent") }
            catch { XCTAssertEqual(error as? PlaudError, .invalidRequest) }
        }
        let count = await transport.calls.count
        XCTAssertEqual(count, 2)
    }

    func testDateRangeReturnsAllServerPagesAndIgnoresCallerPagination() async throws {
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture("recordings").utf8)) as? [String: Any])
        let record = try XCTUnwrap((base["data"] as? [[String: Any]])?.first)
        func page(_ range: Range<Int>, number: Int) throws -> MCPToolResult {
            let records = range.map { i -> [String: Any] in
                var item = record
                item["id"] = "synthetic-\(i)"
                return item
            }
            let data = try JSONSerialization.data(withJSONObject: ["data": records, "page": number, "page_size": 100])
            return try toolResult(String(decoding: data, as: UTF8.self))
        }
        let transport = StubTransport(try [page(0..<100, number: 1), page(100..<101, number: 2)])
        let result = try await MCPPlaudSource(transport: transport).recordings(.init(page: 9, pageSize: 10, dateFrom: "2026-11-01"))
        XCTAssertEqual(result.data.count, 101)
        XCTAssertEqual(result.data.last?.id, "synthetic-100")
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.arguments["page"] }, [.number(1), .number(2)])
        XCTAssertTrue(calls.allSatisfy { $0.arguments["date_from"] == .string("2026-11-01") && $0.arguments["page_size"] == .number(100) })
    }

    func testRejectedSavedCredentialsMeanExpiredEvenWithGenericMCPError() async throws {
        let transport = StubTransport(try [toolResult("Not authenticated. Please login first.", isError: true)])
        let state = try await MCPPlaudSource(transport: transport, previouslySignedIn: true).authentication()
        XCTAssertEqual(state, .expired)
    }

    func testRangeOverlapDeduplicatesAndRepeatedFullPageKeepsDataWithFailure() async throws {
        func page(_ range: Range<Int>) throws -> MCPToolResult {
            let data: [[String: Any]] = range.map {
                ["id": "synthetic-\($0)", "name": "Synthetic", "start_at": "2026-11-03T08:00:00", "duration": 60000]
            }
            let bytes = try JSONSerialization.data(withJSONObject: ["data": data, "page": 1, "page_size": 100])
            return try toolResult(String(decoding: bytes, as: UTF8.self))
        }
        let overlap = StubTransport(try [page(0..<100), page(90..<110)])
        let result = try await MCPPlaudSource(transport: overlap).recordings(.init(dateFrom: "2026-11-01"))
        XCTAssertEqual(result.data.count, 110)
        let repeatPage = StubTransport(try [page(0..<100), page(0..<100)])
        let repeated = try await MCPPlaudSource(transport: repeatPage).recordings(.init(dateFrom: "2026-11-01"))
        XCTAssertEqual(repeated.errors, [.invalidResponse], "Repeated page must still fail, preserving prior data")
        XCTAssertEqual(repeated.data.map(\.id), (0..<100).map { "synthetic-\($0)" })
        let repeatCalls = await repeatPage.calls
        XCTAssertEqual(repeatCalls.count, 2)
    }

    func testTranscriptCursorAndExplicitOnlyLoginUseClosedToolSet() async throws {
        let transport = StubTransport(try [toolResult(fixture("transcript")), toolResult("Successfully authenticated with Plaud!")])
        let source = MCPPlaudSource(transport: transport)
        _ = try await source.transcript(recordingID: "synthetic-recording-1", cursor: "opaque-next", limit: 500)
        var calls = await transport.calls
        XCTAssertEqual(calls.map(\.tool), [.transcript])
        XCTAssertEqual(calls[0].arguments, ["file_id": .string("synthetic-recording-1"), "cursor": .string("opaque-next"), "limit": .number(500)])
        try await source.signIn()
        calls = await transport.calls
        XCTAssertEqual(calls[1].tool, .login)
        XCTAssertEqual(calls[1].timeout, 150)
        XCTAssertEqual(Set(PlaudTool.allCases.map(\.rawValue)), ["get_current_user", "list_files", "get_transcript", "login"])
    }
}
