import XCTest
@testable import MeetKit

/// Synthetic transcripts in the shape Plaud MCP 0.3.14 really returns: the official
/// untrusted-data wrapper, extra `file_id`/`block`/`returned` keys and opaque base64
/// cursors. Each test covers one quirk seen in the wild.
final class PlaudTranscriptQuirksTests: XCTestCase {
    private let fileID = "f_0000000000000000000000000000quirk"

    /// One `get_transcript` reply, wrapped like the official server wraps it.
    private func reply(total: Any, offset: Int, cursor: String?, segments: [[String: Any]]) throws -> MCPToolResult {
        var body: [String: Any] = ["file_id": fileID, "block": "transaction", "total": total, "offset": offset,
                                   "limit": 500, "returned": segments.count, "segments": segments]
        body["next_cursor"] = cursor ?? NSNull()
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        return try toolResult("Transcript for the recording.\n<untrusted-user-data-0123456789abcdef source=\"plaud-recording\">\n"
            + json + "\n</untrusted-user-data-0123456789abcdef>")
    }

    private func row(_ index: Int, start: Any? = nil, speaker: Any? = "Speaker 1", text: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["segment_uid": "\(fileID)_\(index)", "start_time": start ?? index * 10_000,
                                  "end_time": index * 10_000 + 9_000, "content": text ?? "Synthetic sentence \(index)."]
        if let speaker { row["speaker"] = speaker }
        return row
    }

    private func read(_ replies: [MCPToolResult]) async throws -> [PlaudSegment] {
        try await PlaudTranscriptReader.read(source: MCPPlaudSource(transport: StubTransport(replies)), recordingID: fileID)
    }

    /// The failing recording: speaker recognition was off, so no segment had `speaker`.
    func testSegmentsWithoutSpeakerImportWithAGenericSpeaker() async throws {
        let replies = try [
            reply(total: 3, offset: 0, cursor: "eyJvIjoyfQ", segments: [row(0, start: 59_590, speaker: nil), row(1, speaker: nil)]),
            reply(total: 3, offset: 2, cursor: nil, segments: [row(2, speaker: nil)])]
        let list = #"{"data":[{"id":"f_0000000000000000000000000000quirk","name":"Synthetic","start_at":"2026-11-16T10:00:36.635000","duration":3597676}],"page":1,"page_size":100}"#
        let transport = StubTransport([try toolResult(list)] + replies)
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
        let start = try XCTUnwrap(PlaudTime.parseUTC("2026-11-16T10:00:36.635"))
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: start.addingTimeInterval(-86400), lastSync: nil, lastFullScan: nil), now: start.addingTimeInterval(3600))
        let unreadable = await importer.unreadableRecordings
        XCTAssertTrue(unreadable.isEmpty)
        let note = try XCTUnwrap(try store.notes().first)
        XCTAssertEqual(try store.transcript(for: note), .ready(
            "**Speaker** · 00:59\nSynthetic sentence 0.\n\n**Speaker** · 00:10\nSynthetic sentence 1.\n\n**Speaker** · 00:20\nSynthetic sentence 2.\n"))
    }

    func testSegmentRepeatedOnTheNextPageIsKeptOnce() async throws {
        let segments = try await read([
            reply(total: 4, offset: 0, cursor: "eyJvIjoyfQ", segments: [row(0), row(1)]),
            // Plaud restarts the page one segment early: row 1 comes again.
            reply(total: 4, offset: 1, cursor: "eyJvIjo0fQ", segments: [row(1), row(2)]),
            reply(total: 4, offset: 3, cursor: nil, segments: [row(3)])])
        XCTAssertEqual(segments.map(\.content), (0...3).map { "Synthetic sentence \($0)." })
    }

    func testTotalThatDisagreesWithDeliveredSegmentsIsAcceptedWhenPagesEnd() async throws {
        for total in [7, 1] {
            let segments = try await read([
                reply(total: total, offset: 0, cursor: "eyJvIjoyfQ", segments: [row(0), row(1)]),
                reply(total: total, offset: 2, cursor: nil, segments: [row(2)])])
            XCTAssertEqual(segments.count, 3, "total \(total)")
        }
    }

    func testFractionalStartsAreRoundedToWholeMilliseconds() async throws {
        let segments = try await read([reply(total: 2, offset: 0, cursor: nil,
            segments: [row(0, start: 59_590.6), row(1, start: 59_999.5)])])
        XCTAssertEqual(segments.map(\.startMilliseconds), [59_591, 60_000])
        XCTAssertEqual(try segments.map { try TranscriptFormat.timecode($0.start) }, ["00:59", "01:00"])
    }

    func testNullOddAndExtraFieldsAreTolerated() async throws {
        let odd: [[String: Any]] = [
            ["segment_uid": NSNull(), "start_time": "1500", "end_time": NSNull(), "content": "String start.",
             "speaker": NSNull(), "original_speaker": "Speaker 2", "confidence": 0.9],
            ["start_time": NSNull(), "content": "No start.", "speaker": "  ", "words": [["w": "No"]]],
            ["start_time": 4_000, "end_time": 5_000, "content": NSNull(), "speaker": "Speaker 1"],
            ["start_time": 6_000, "end_time": 7_000, "content": "Last.", "speaker": 3]]
        let body: [String: Any] = ["segments": odd, "total": NSNull(), "language": "ru"]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let segments = try await read([try toolResult(json)])
        XCTAssertEqual(segments.map(\.speaker), ["Speaker 2", "Speaker", "Speaker 1", "3"])
        XCTAssertEqual(segments.map(\.startMilliseconds), [1_500, 1_500, 4_000, 6_000])
        XCTAssertEqual(segments.map(\.content), ["String start.", "No start.", "", "Last."])
        XCTAssertEqual(Set(segments.map(\.id)).count, 4)
    }

    func testTranscriptWithoutAnySegmentsIsUnreadable() async throws {
        for segments in [[], [row(0, text: "  ")]] {
            do { _ = try await read([reply(total: 3, offset: 0, cursor: nil, segments: segments)]); XCTFail("Empty transcript accepted") }
            catch { XCTAssertEqual(error as? PlaudError, .unreadableTranscript) }
        }
    }

    func testCursorLoopIsUnreadable() async throws {
        do {
            _ = try await read([
                reply(total: 9, offset: 0, cursor: "eyJvIjoxfQ", segments: [row(0)]),
                reply(total: 9, offset: 1, cursor: "eyJvIjoyfQ", segments: [row(1)]),
                reply(total: 9, offset: 2, cursor: "eyJvIjoxfQ", segments: [row(2)])])
            XCTFail("Cursor loop accepted")
        } catch { XCTAssertEqual(error as? PlaudError, .unreadableTranscript) }
    }
}

@MainActor final class PlaudFailureMessageTests: XCTestCase {
    /// Plaud keeps an original and its trimmed copy with one title and one start.
    /// Both failing used to print the same line twice; each now reads differently,
    /// and repeated syncs never add a second row for the same recording.
    func testTwoRecordingsWithOneTitleAndStartShowTwoDistinctLinesOnce() async throws {
        let start = try XCTUnwrap(PlaudTime.parseUTC("2026-11-16T10:00:36"))
        let records = try [PlaudRecording(id: "original", name: "Status sync", start: start, duration: 25_242),
                           PlaudRecording(id: "trimmed", name: "Status sync", start: start, duration: 3_597)]
        let source = ImportSource([records])
        for record in records { await source.failTranscript(record.id, .unreadableTranscript) }
        let now = start.addingTimeInterval(3600)
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(start.addingTimeInterval(-86400)), timeZone: .gmt, now: { now })
        await model.sync(manual: true)
        await model.sync(manual: true)
        XCTAssertEqual(model.unreadableRecordings.map(\.id), ["original", "trimmed"])
        let lines = model.unreadableRecordings.map(PlaudScreen(model: model).failureDescription)
        XCTAssertEqual(lines, [
            "Couldn't load \"Status sync\" (Nov 16, 2026, 10:00, 7 hr 0 min). Plaud sent a transcript Since can't read.",
            "Couldn't load \"Status sync\" (Nov 16, 2026, 10:00, 59 min). Plaud sent a transcript Since can't read."])
        await model.performImport(from: start, through: start)
        XCTAssertEqual(model.importMessage, "Import complete. 2 recordings couldn't be loaded.")
        XCTAssertEqual(model.unreadableRecordings.count, 2)
    }
}
