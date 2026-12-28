import XCTest
@testable import MeetKit

final class PaginationTests: XCTestCase {
    func testIncrementalDailyAndManualScansSaveKnownRecordsAtPage200() async throws {
        let date = try XCTUnwrap(PlaudTime.parseUTC("2026-11-03T09:00:00"))
        let records = try (1...201).map { try PlaudRecording(id: String(format: "r-%06d", $0), name: "Synthetic", start: date, duration: 60) }
        let pages = records.enumerated().map { index, record in Array(repeating: record, count: index == 200 ? 1 : 100) }
        for mode in ["incremental", "daily", "manual"] {
            let store = try MeetDatabase(url: nil)
            let cached = try XCTUnwrap(store.save(recording: records[0], transcript: "Keep cached bytes"))
            let source = ImportSource(pages)
            let importer = PlaudImporter(source: source, database: store)
            let policy = SyncPolicy(firstLaunch: date.addingTimeInterval(-86_400), lastSync: date,
                lastFullScan: mode == "daily" ? date.addingTimeInterval(-2 * 86_400) : date)
            do { _ = try await importer.sync(policy: policy, now: date, manual: mode == "manual"); XCTFail("Expected incomplete sync") }
            catch { XCTAssertEqual(error as? PlaudError, .incompleteSync) }
            let requests = await source.requests, notes = try store.notes()
            XCTAssertEqual(requests.count, 200, mode)
            XCTAssertEqual(Set(notes.map(\.plaudID)), Set(records.prefix(200).map(\.id)), mode)
            XCTAssertEqual(try store.transcript(for: XCTUnwrap(cached)), .ready("Keep cached bytes"))
            let failures = await importer.failures
            XCTAssertTrue(failures.contains { $0.error as? PlaudError == .incompleteSync })
        }
    }

    func testSyncStopsAfterThreeUnparseablePagesAndSavesEarlierRecords() async throws {
        let record = try syntheticRecord("healthy", "2026-11-03T09:00:00")
        let source = ImportSource([Array(repeating: record, count: 100), [], [], [], [record]])
        for page in 2...4 { await source.failPage(page, .invalidResponse) }
        let store = try MeetDatabase(url: nil), importer = PlaudImporter(source: source, database: store)
        do { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: record.start, lastSync: record.start, lastFullScan: record.start), now: record.start); XCTFail("Expected incomplete sync") }
        catch { XCTAssertEqual(error as? PlaudError, .incompleteSync) }
        let requests = await source.requests, notes = try store.notes()
        XCTAssertEqual(requests.map(\.page), [1, 2, 3, 4])
        XCTAssertEqual(notes.map(\.plaudID), [record.id])
    }

    func testTranscriptPage200LimitKeepsCacheAndImportsOtherRecord() async throws {
        try await checkTranscriptLimit(undecodable: false)
    }

    func testOneUnparseableTranscriptRequestKeepsCacheAndImportsOtherRecord() async throws {
        try await checkTranscriptLimit(undecodable: true)
    }

    private func checkTranscriptLimit(undecodable: Bool) async throws {
        let bad = try syntheticRecord("bounded", "2026-11-03T09:00:00"), good = try syntheticRecord("healthy", "2026-11-03T08:00:00")
        let source = ImportSource([[bad, good]])
        if undecodable { await source.failTranscript(bad.id, .unreadableTranscript) }
        else { await source.setTranscript(bad.id, cursorPages()) }
        await source.setTranscript(good.id, [syntheticTranscript()])
        let store = try MeetDatabase(url: nil)
        let cached = try XCTUnwrap(store.save(recording: bad, transcript: "Keep complete cache"))
        let importer = PlaudImporter(source: source, database: store)
        // A transcript that never ends fails only its recording; the sync completes.
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: good.start, lastSync: nil, lastFullScan: nil), now: bad.start, manual: true)
        let reasons = await importer.unreadableReasons
        XCTAssertEqual(reasons, [bad.id: undecodable ? .unreadableTranscript : .incompleteTranscript])
        let failures = await importer.failures
        XCTAssertTrue(failures.contains { $0.error as? PlaudError == (undecodable ? .unreadableTranscript : .incompleteTranscript) })
        let calls = await source.transcriptIDs, notes = try store.notes()
        XCTAssertEqual(calls.filter { $0 == bad.id }.count, undecodable ? 1 : 200)
        XCTAssertEqual(notes.first { $0.plaudID == good.id }?.transcriptStatus, .ready)
        XCTAssertEqual(try store.transcript(for: XCTUnwrap(cached)), .ready("Keep complete cache"))
    }

    func testLegacyProbeUsesSameTranscriptPageAndDecodeLimits() async throws {
        for undecodable in [false, true] {
            let record = try syntheticRecord("bounded", "2026-11-03T09:00:00")
            let source = ImportSource([[record]])
            if undecodable { await source.failTranscript(record.id, .unreadableTranscript) }
            else { await source.setTranscript(record.id, cursorPages()) }
            do { _ = try await PlaudProbe(source: source).run(); XCTFail("Expected bounded transcript") }
            catch { XCTAssertEqual(error as? PlaudError, undecodable ? .unreadableTranscript : .incompleteTranscript) }
            let calls = await source.transcriptIDs
            XCTAssertEqual(calls.count, undecodable ? 1 : 200)
        }
    }

    private func cursorPages() -> [PlaudTranscriptPage] {
        (0...200).map { index in
            PlaudTranscriptPage(total: 201, offset: index, limit: 1, nextCursor: index == 200 ? nil : String(index + 1),
                segments: [PlaudSegment(id: "s-\(index)", startMilliseconds: Double(index * 1_000), endMilliseconds: Double(index * 1_000 + 500), content: "Synthetic", speaker: "Speaker 1")])
        }
    }
}
