import XCTest
@testable import SinceKit

final class ProbeTests: XCTestCase {
    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }

    func testProbeReadsEveryTranscriptPageAndReportsRecordingMetadata() async throws {
        let last = #"{"total":3,"offset":2,"limit":500,"next_cursor":null,"segments":[{"segment_uid":"synthetic-segment-3","start_time":52000,"end_time":55000,"content":"Synthetic closing sentence.","speaker":"Speaker 1","original_speaker":null}]}"#
        let transport = StubTransport(try [toolResult(fixture("recordings")), toolResult(fixture("transcript")), toolResult(last)])
        let result = try await PlaudProbe(source: MCPPlaudSource(transport: transport)).run()
        XCTAssertEqual(result.recordingsReceived, 1)
        XCTAssertEqual(result.latest?.duration, 1868.04)
        XCTAssertEqual(result.segments.count, 3)
        XCTAssertFalse(result.transcriptProcessing)
        let calls = await transport.calls
        XCTAssertEqual(calls.map(\.tool), [.listFiles, .transcript, .transcript])
        XCTAssertEqual(calls[2].arguments["cursor"], .string("eyJvIjoyfQ"))
    }

    func testProcessingAndEmptyAccountAreSuccessfulDistinctResults() async throws {
        let processing = StubTransport(try [toolResult(fixture("recordings")), toolResult("[]")])
        let processingResult = try await PlaudProbe(source: MCPPlaudSource(transport: processing)).run()
        XCTAssertTrue(processingResult.transcriptProcessing)
        XCTAssertEqual(processingResult.segments.count, 0)
        let empty = StubTransport(try [toolResult(#"{"data":[],"page":1,"page_size":20}"#)])
        let emptyResult = try await PlaudProbe(source: MCPPlaudSource(transport: empty)).run()
        XCTAssertNil(emptyResult.latest)
        XCTAssertFalse(emptyResult.transcriptProcessing)
        let calls = await empty.calls
        XCTAssertEqual(calls.map(\.tool), [.listFiles])
    }

    func testIncompleteOrRepeatedTranscriptPageFailsInsteadOfReportingSuccess() async throws {
        for text in [try fixture("transcript"), #"{"total":3,"offset":0,"limit":500,"next_cursor":null,"segments":[]}"#] {
            let transport = StubTransport(try [toolResult(fixture("recordings")), toolResult(text), toolResult(text)])
            do { _ = try await PlaudProbe(source: MCPPlaudSource(transport: transport)).run(); XCTFail("Incomplete transcript accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .unreadableTranscript) }
        }
    }

    func testExtremePeerTranscriptCountersAreIgnoredWithoutArithmeticTrap() async throws {
        let first = "{\"total\":\(Int.max),\"offset\":0,\"limit\":500,\"next_cursor\":\"synthetic-next\",\"segments\":[{\"segment_uid\":\"synthetic-1\",\"start_time\":0,\"end_time\":1,\"content\":\"Synthetic\",\"speaker\":\"Speaker 1\"}]}"
        for total in [Int.min, Int.max] {
            let second = "{\"total\":\(total),\"offset\":1,\"limit\":500,\"next_cursor\":null,\"segments\":[]}"
            let transport = StubTransport(try [toolResult(fixture("recordings")), toolResult(first), toolResult(second)])
            let result = try await PlaudProbe(source: MCPPlaudSource(transport: transport)).run()
            XCTAssertEqual(result.segments.map(\.content), ["Synthetic"])
        }
    }

    @MainActor
    func testHugePeerDurationBecomesPanelErrorBeforeFormatting() async throws {
        let payload = #"{"data":[{"id":"synthetic","name":"Synthetic","start_at":"2026-11-03T12:32:00","duration":1e300}],"page":1,"page_size":20}"#
        let transport = StubTransport(try [toolResult(payload)])
        let model = PlaudProbeModel(source: MCPPlaudSource(transport: transport))
        await model.check()
        XCTAssertEqual(model.error, PlaudError.invalidResponse.localizedDescription)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testPanelShowsMissingNodeAuthAndNetworkErrorsWithoutCrashing() async throws {
        for error in [PlaudError.nodeMissing, .notSignedIn, .authenticationExpired, .network, .timeout] {
            let model = PlaudProbeModel(source: FailingSource(error: error))
            await model.check()
            XCTAssertEqual(model.error, error.localizedDescription)
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.result)
            if error == .notSignedIn { XCTAssertEqual(model.authentication, .notSignedIn) }
            if error == .authenticationExpired { XCTAssertEqual(model.authentication, .expired) }
        }
    }

    @MainActor
    func testNetworkFailureDoesNotDiscardKnownAuthenticationOrStartLogin() async throws {
        let transport = StubTransport(try [toolResult(#"{"id":"synthetic-user"}"#), toolResult("fetch failed", isError: true)])
        let model = PlaudProbeModel(source: MCPPlaudSource(transport: transport))
        await model.refreshAuthentication()
        await model.check()
        XCTAssertEqual(model.authentication, .signedIn)
        XCTAssertEqual(model.error, PlaudError.network.localizedDescription)
        let calls = await transport.calls
        XCTAssertEqual(calls.map(\.tool), [.currentUser, .listFiles])
    }
}

private struct FailingSource: PlaudSource {
    let error: PlaudError
    func authentication() async throws -> PlaudAuthentication { throw error }
    func signIn() async throws { throw error }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage { throw error }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage { throw error }
}
