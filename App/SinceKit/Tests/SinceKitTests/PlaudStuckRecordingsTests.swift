import XCTest
@testable import MeetKit

/// Recordings that stayed "processing" forever, and the sync that kept failing with
/// "Plaud stopped responding". Synthetic fixtures match the @plaud-ai/mcp 0.3.14 reply shapes:
/// `plaud-no-transcript` is get_transcript for a recording Plaud never transcribed
/// (empty source_list), `plaud-not-found` is get_transcript for a recording deleted in
/// Plaud, `plaud-untranscribed-list` is list_files for such recordings.
final class PlaudStuckRecordingsTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }
    private func reply(_ name: String) throws -> MCPToolResult { try JSONDecoder().decode(MCPToolResult.self, from: fixture(name)) }
    private func listReply(_ name: String) throws -> MCPToolResult { try toolResult(String(decoding: fixture(name), as: UTF8.self)) }
    private func date(_ text: String) throws -> Date { try XCTUnwrap(PlaudTime.parseUTC(text)) }
    private func text(_ content: String) throws -> MCPToolResult {
        try toolResult(#"{"total":1,"offset":0,"limit":500,"next_cursor":null,"segments":[{"segment_uid":"s_0","start_time":0,"end_time":1000,"content":"\#(content)","speaker":"Speaker 1"}]}"#)
    }
    private func list(_ records: [(id: String, start: String, durationMilliseconds: Int)]) throws -> MCPToolResult {
        let rows = records.map { #"{"id":"\#($0.id)","name":"Synthetic \#($0.id)","created_at":"\#($0.start)","serial_number":null,"start_at":"\#($0.start)","duration":\#($0.durationMilliseconds)}"# }
        return try toolResult(#"{"type":"list","data":["# + rows.joined(separator: ",") + #"],"page":1,"page_size":100}"#)
    }
    private let fullScan = SyncPolicy(firstLaunch: PlaudTime.parseUTC("2026-10-01T00:00:00")!, lastSync: nil, lastFullScan: nil)

    func testRecordingsPlaudNeverTranscribedEndAsNoTranscript() async throws {
        let notTranscribed = try reply("plaud-no-transcript")
        let transport = StubTransport(try [listReply("plaud-untranscribed-list")] + Array(repeating: notTranscribed, count: 4))
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
        _ = try await importer.sync(policy: fullScan, now: try date("2026-11-22T09:00:00"))
        let notes = try store.noteSummaries()
        XCTAssertEqual(notes.count, 4)
        XCTAssertEqual(Set(notes.map(\.transcriptStatus)), [.none])
        for note in try store.notes() {
            XCTAssertEqual(note.presentedTranscript, .unavailable)
            XCTAssertEqual(try store.transcript(for: note), .unavailable)
        }
        let unreadable = await importer.unreadableRecordings
        XCTAssertTrue(unreadable.isEmpty)
    }

    func testEmptyTranscriptRightAfterTheRecordingStaysProcessing() async throws {
        // 14 s recording, Plaud answers [] an hour later: it may still be transcribing.
        let transport = StubTransport(try [list([("of_fresh", "2026-11-22T08:00:00", 14_000)]), reply("plaud-no-transcript")])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
        _ = try await importer.sync(policy: fullScan, now: try date("2026-11-22T09:00:00"))
        XCTAssertEqual(try store.noteSummaries().map(\.transcriptStatus), [.processing])
        XCTAssertEqual(try store.notes().first?.presentedTranscript, .processing)
    }

    func testNoTranscriptIsCheckedAgainOnlyOnTheDailyFullScan() async throws {
        let store = try MeetDatabase(url: nil)
        let start = try date("2026-10-04T09:00:00.000")
        let recording = try PlaudRecording(id: "of_synthetic_short_2", name: "Synthetic Short 2", start: start, duration: 180)
        try store.save(recording: recording, transcript: nil, empty: .notTranscribed)
        XCTAssertEqual(try store.noteSummaries().first?.transcriptStatus, TranscriptStatus.none)
        let now = try date("2026-11-22T09:00:00")
        // A regular sync: the list window holds nothing old and the note is not retried.
        let quiet = StubTransport(try [list([])])
        let regular = SyncPolicy(firstLaunch: start.addingTimeInterval(-86_400), lastSync: now.addingTimeInterval(-900), lastFullScan: now.addingTimeInterval(-3_600))
        _ = try await PlaudImporter(source: MCPPlaudSource(transport: quiet), database: store).sync(policy: regular, now: now)
        let quietCalls = await quiet.calls
        XCTAssertEqual(quietCalls.map(\.tool), [.listFiles])
        // The full scan looks again and picks up a transcript made later in Plaud.
        let full = StubTransport(try [list([]), text("Transcribed later.")])
        let fullPolicy = SyncPolicy(firstLaunch: regular.firstLaunch, lastSync: regular.lastSync, lastFullScan: now.addingTimeInterval(-90_000))
        _ = try await PlaudImporter(source: MCPPlaudSource(transport: full), database: store).sync(policy: fullPolicy, now: now)
        XCTAssertEqual(try store.noteSummaries().first?.transcriptStatus, .ready)
        let note = try XCTUnwrap(try store.notes().first)
        XCTAssertEqual(try store.transcript(for: note), .ready("**Speaker 1** · 00:00\nTranscribed later.\n"))
    }

    /// Meet Dev's failing sync: the full scan refreshed a recent note whose recording was
    /// deleted in Plaud; the 404 became "Plaud stopped responding" and failed every sync.
    func testRecordingDeletedInPlaudKeepsItsNoteAndDoesNotFailTheSync() async throws {
        let store = try MeetDatabase(url: nil)
        let now = try date("2026-11-22T09:00:00")
        let gone = try PlaudRecording(id: "f_gone", name: "Deleted in Plaud", start: now.addingTimeInterval(-2 * 86_400), duration: 1_600)
        try store.save(recording: gone, transcript: "**Speaker 1** · 00:00\nKept text.\n")
        let goneEmpty = try PlaudRecording(id: "of_gone_empty", name: "Deleted, never transcribed", start: now.addingTimeInterval(-10 * 86_400), duration: 60)
        try store.save(recording: goneEmpty, transcript: nil)
        let transport = StubTransport(try [list([("f_new", "2026-11-22T05:00:00", 60_000)]), text("New recording."),
                                           reply("plaud-not-found"), reply("plaud-not-found")])
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
        let result = try await importer.sync(policy: fullScan, now: now)
        XCTAssertTrue(result.fullScan)
        let status = Dictionary(uniqueKeysWithValues: try store.noteSummaries().map { ($0.plaudID, $0.transcriptStatus) })
        XCTAssertEqual(status, ["f_new": .ready, "f_gone": .ready, "of_gone_empty": TranscriptStatus.none])
        let kept = try XCTUnwrap(try store.notes().first { $0.plaudID == "f_gone" })
        XCTAssertEqual(try store.transcript(for: kept), .ready("**Speaker 1** · 00:00\nKept text.\n"))
        let unreadable = await importer.unreadableRecordings
        XCTAssertTrue(unreadable.isEmpty)
    }

    func testPlaud404IsRecordingNotFound() throws {
        XCTAssertThrowsError(try reply("plaud-not-found").transcript()) { XCTAssertEqual($0 as? PlaudError, .recordingNotFound) }
        XCTAssertEqual(MCPToolResult.classify("Failed to get file: Error: API error: 404 "), .recordingNotFound)
        XCTAssertEqual(MCPToolResult.classify("Failed to get transcript: Error: API error: 401"), .authenticationExpired)
        XCTAssertTrue(PlaudError.recordingNotFound.isRecordingScoped)
        XCTAssertFalse(PlaudError.network.isRecordingScoped)
    }

    func testOneBrokenRecordingDoesNotFailTheSyncAndShowsWhy() async throws {
        let transport = StubTransport(try [
            list([("f_broken", "2026-11-22T06:00:00", 60_000), ("f_fine", "2026-11-22T05:00:00", 60_000)]),
            toolResult("Failed to get transcript: Error: API error: 500 ", isError: true), text("Fine.")])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: store)
        _ = try await importer.sync(policy: fullScan, now: try date("2026-11-22T09:00:00"))
        let status = Dictionary(uniqueKeysWithValues: try store.noteSummaries().map { ($0.plaudID, $0.transcriptStatus) })
        XCTAssertEqual(status, ["f_broken": .processing, "f_fine": .ready])
        let unreadable = await importer.unreadableRecordings, reasons = await importer.unreadableReasons
        XCTAssertEqual(unreadable.map(\.id), ["f_broken"])
        XCTAssertEqual(reasons, ["f_broken": .processFailed])
        XCTAssertEqual(PlaudScreen.reason(.processFailed), "Plaud returned an error for this recording. Since will try again.")
    }

    func testSignInFailureOnARecordingStillFailsTheSync() async throws {
        let transport = StubTransport(try [list([("f_one", "2026-11-22T06:00:00", 60_000)]),
                                           toolResult("Failed to get transcript: Not authenticated", isError: true)])
        let importer = PlaudImporter(source: MCPPlaudSource(transport: transport), database: try MeetDatabase(url: nil))
        do { _ = try await importer.sync(policy: fullScan, now: try date("2026-11-22T09:00:00")); XCTFail("Expected an error") }
        // The list call signed in first, so Meet reads it as an expired sign-in.
        catch { XCTAssertEqual(error as? PlaudError, .authenticationExpired) }
    }

    func testSlowRecordingTimesOutAloneWhileTheOthersImport() async throws {
        let now = try date("2026-11-22T09:00:00")
        let source = SlowSource(records: [
            try PlaudRecording(id: "slow", name: "Slow", start: now.addingTimeInterval(-3_600), duration: 60),
            try PlaudRecording(id: "fast", name: "Fast", start: now.addingTimeInterval(-7_200), duration: 60)], slowID: "slow")
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: source, database: store, recordingTimeout: 0.2)
        let started = Date()
        _ = try await importer.sync(policy: fullScan, now: now)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let status = Dictionary(uniqueKeysWithValues: try store.noteSummaries().map { ($0.plaudID, $0.transcriptStatus) })
        XCTAssertEqual(status, ["slow": .processing, "fast": .ready])
        let reasons = await importer.unreadableReasons
        XCTAssertEqual(reasons, ["slow": .timeout])
        XCTAssertEqual(PlaudScreen.reason(.timeout), "Plaud took too long to send the transcript. Since will try again.")
    }

    /// A 10-hour synthetic recording (36 000 s): 40 pages of 500 segments.
    func testVeryLongRecordingLoadsEveryPage() async throws {
        let pages = 40, perPage = 500, total = pages * perPage
        var replies = [try list([("of_synthetic_long", "2026-10-01T09:00:00.000000", 36_000_000)])]
        for page in 0..<pages {
            let rows = (0..<perPage).map { index -> String in
                let n = page * perPage + index, start = n * 36_000_000 / total
                return #"{"segment_uid":"of_long_\#(n)","start_time":\#(start),"end_time":\#(start + 3_000),"content":"Line \#(n).","speaker":"Speaker \#(n % 3 + 1)"}"#
            }
            let cursor = page + 1 < pages ? "\"c\(page + 1)\"" : "null"
            replies.append(try toolResult(#"{"total":\#(total),"offset":\#(page * perPage),"limit":500,"next_cursor":\#(cursor),"segments":["# + rows.joined(separator: ",") + "]}"))
        }
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: MCPPlaudSource(transport: StubTransport(replies)), database: store)
        _ = try await importer.sync(policy: fullScan, now: try date("2026-11-22T09:00:00"))
        let note = try XCTUnwrap(try store.notes().first)
        XCTAssertEqual(note.transcriptStatus, .ready)
        guard case .ready(let text) = try store.transcript(for: note) else { return XCTFail("Expected text") }
        XCTAssertEqual(text.components(separatedBy: "\n\n").count, total)
        XCTAssertTrue(text.hasSuffix("· 599:58\nLine \(total - 1).\n"))
    }
}

/// Lists fixed recordings; one recording's transcript never answers until cancelled.
private struct SlowSource: PlaudSource {
    let records: [PlaudRecording]
    let slowID: String
    func authentication() async throws -> PlaudAuthentication { .signedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        PlaudRecordingsPage(data: records, page: 1, pageSize: 100)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        if recordingID == slowID {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw PlaudError.cancelled
        }
        return PlaudTranscriptPage(total: 1, offset: 0, limit: limit, nextCursor: nil,
                                   segments: [PlaudSegment(id: "\(recordingID)_0", startMilliseconds: 0, endMilliseconds: 1_000, content: "Fast.", speaker: "Speaker 1")])
    }
}
