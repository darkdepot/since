import XCTest
@testable import MeetKit

func syntheticRecord(_ id: String, _ start: String, title: String = "Synthetic") throws -> PlaudRecording {
    let bytes = try JSONSerialization.data(withJSONObject: ["id": id, "name": title, "start_at": start, "duration": 60000])
    return try JSONDecoder().decode(PlaudRecording.self, from: bytes)
}
func syntheticTranscript(_ text: String = "Synthetic sentence.") -> PlaudTranscriptPage {
    PlaudTranscriptPage(total: 1, offset: 0, limit: 500, nextCursor: nil,
        segments: [PlaudSegment(id: "segment-1", startMilliseconds: 42000, endMilliseconds: 45000, content: text, speaker: "Speaker 1")])
}
actor ImportSource: PlaudSource {
    var requests: [PlaudListRequest] = []
    var transcriptIDs: [String] = []
    var pages: [[PlaudRecording]]
    var transcripts: [String: [PlaudTranscriptPage]] = [:]
    var failure: PlaudError?
    var auth: PlaudAuthentication = .signedIn
    var pageFailures: [Int: PlaudError] = [:]
    var transcriptFailures: [String: PlaudError] = [:]
    var pageOverrides: [Int: PlaudRecordingsPage] = [:]
    init(_ pages: [[PlaudRecording]]) { self.pages = pages }
    func setTranscript(_ id: String, _ pages: [PlaudTranscriptPage]) { transcripts[id] = pages }
    func setFailure(_ error: PlaudError?) { failure = error }
    func setAuth(_ value: PlaudAuthentication) { auth = value }
    func replacePages(_ value: [[PlaudRecording]]) { pages = value }
    func failPage(_ page: Int, _ error: PlaudError) { pageFailures[page] = error }
    func failTranscript(_ id: String, _ error: PlaudError) { transcriptFailures[id] = error }
    func clearTranscriptFailure(_ id: String) { transcriptFailures[id] = nil }
    func overridePage(_ page: Int, _ value: PlaudRecordingsPage) { pageOverrides[page] = value }
    func authentication() async throws -> PlaudAuthentication { auth }
    func signIn() async throws { auth = .signedIn }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        if let failure { throw failure }
        requests.append(request)
        if let error = pageFailures[request.page] { throw error }
        if let override = pageOverrides[request.page] { return override }
        let index = request.dateFrom == nil ? request.page - 1 : 0
        return PlaudRecordingsPage(data: pages.indices.contains(index) ? pages[index] : [], page: request.page, pageSize: 100)
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage {
        if let failure { throw failure }
        transcriptIDs.append(recordingID)
        if let error = transcriptFailures[recordingID] { throw error }
        let index = cursor.flatMap(Int.init) ?? 0
        return transcripts[recordingID].flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? .processing
    }
}

final class PlaudImportTests: XCTestCase {
    func testMeetingMatchingRunsOncePerImportWhileMetadataIsAlreadyVisible() async throws {
        for ready in [false, true] {
            let record = try syntheticRecord("matching-once", "2026-11-03T08:00:00")
            let source = ImportSource([[record]])
            if ready { await source.setTranscript(record.id, [syntheticTranscript()]) }
            let database = try MeetDatabase(url: nil)
            let probe = MatchingInvocationProbe()
            let importer = PlaudImporter(source: source, database: database, matchRecording: { recording in
                if let status = try? database.notes().first?.transcriptStatus {
                    await probe.record(recording.id, status: status)
                }
            })
            try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt, now: record.start)
            let firstIDs = await probe.ids
            let firstStates = await probe.states
            XCTAssertEqual(firstIDs, [record.id])
            XCTAssertEqual(firstStates, [.processing], "New metadata must match before the potentially slow transcript request")
            try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt, now: record.start)
            let ids = await probe.ids
            let states = await probe.states
            XCTAssertEqual(ids, [record.id, record.id])
            XCTAssertEqual(states, [.processing, ready ? .ready : .processing])
        }
    }
    func testManualFullSweepFindsLateUploadsAndDeduplicates() async throws {
        let record = try syntheticRecord("late-id", "2026-10-28T08:29:00")
        let source = ImportSource([[record, record]])
        await source.setTranscript(record.id, [syntheticTranscript()])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: source, database: store)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
        let first = try XCTUnwrap(PlaudTime.parseUTC("2026-10-01T00:00:00"))
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: first, lastSync: now.addingTimeInterval(-900), lastFullScan: now), now: now, manual: true)
        let notes = try store.notes()
        XCTAssertEqual(notes.map(\.plaudID), ["late-id"])
        XCTAssertEqual(notes.first?.transcriptStatus, .ready)
        let calls = await source.transcriptIDs
        XCTAssertEqual(calls, ["late-id"])
        let requests = await source.requests
        XCTAssertNil(requests.first?.dateFrom)
    }

    func testIncrementalStopsAtThreeDayLookbackWhileDailySweepContinuesToFirstLaunch() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
        let first = try XCTUnwrap(PlaudTime.parseUTC("2026-10-01T00:00:00"))
        let page1 = try (0..<100).map { try syntheticRecord("new-\($0)", "2026-11-03T00:00:00") }
        let page2 = try (0..<100).map { try syntheticRecord("mid-\($0)", "2026-11-02T12:00:00") }
        let page3 = try (0..<100).map { try syntheticRecord("edge-\($0)", "2026-10-30T23:59:59") }
        let page4 = [try syntheticRecord("late-upload", "2026-10-10T00:00:00"), try syntheticRecord("before-first", "2026-09-30T23:59:59")]
        for mode in ["incremental", "daily", "manual"] {
            let full = mode != "incremental"
            let source = ImportSource([page1, page2, page3, page4])
            let store = try MeetDatabase(url: nil)
            let importer = PlaudImporter(source: source, database: store)
            _ = try await importer.sync(policy: SyncPolicy(firstLaunch: first, lastSync: now,
                lastFullScan: mode == "daily" ? now.addingTimeInterval(-86_400) : now), now: now, manual: mode == "manual")
            let requests = await source.requests
            XCTAssertEqual(requests.map(\.page), full ? [1, 2, 3, 4] : [1, 2, 3])
            XCTAssertTrue(requests.allSatisfy { $0.dateFrom == nil && $0.dateTo == nil })
            let ids = try store.notes().map(\.plaudID)
            XCTAssertEqual(ids.contains("late-upload"), full)
            XCTAssertFalse(ids.contains("before-first"))
        }
    }

    func testProcessingOutsideListWindowRetriesAndRecentReadyRefreshesOnlyDailyOrManual() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
        let old = try syntheticRecord("old-processing", "2026-10-10T00:00:00")
        let recent = try syntheticRecord("recent-ready", "2026-11-03T00:00:00")
        let oldReady = try syntheticRecord("old-ready", "2026-10-11T00:00:00")
        let store = try MeetDatabase(url: nil)
        _ = try store.save(recording: old, transcript: nil)
        _ = try store.save(recording: recent, transcript: "earlier")
        _ = try store.save(recording: oldReady, transcript: "unchanged")
        let source = ImportSource([[]])
        await source.setTranscript(old.id, [syntheticTranscript()])
        await source.setTranscript(recent.id, [syntheticTranscript("Changed sentence.")])
        let importer = PlaudImporter(source: source, database: store)
        let policy = SyncPolicy(firstLaunch: now.addingTimeInterval(-40 * 86_400), lastSync: now, lastFullScan: now)
        _ = try await importer.sync(policy: policy, now: now)
        var calls = await source.transcriptIDs
        XCTAssertEqual(calls, [old.id])
        _ = try await importer.sync(policy: policy, now: now, manual: true)
        calls = await source.transcriptIDs
        XCTAssertEqual(calls, [old.id, recent.id])
        let refreshed = try store.notes().first { $0.plaudID == recent.id }
        let transcript = try store.transcript(for: XCTUnwrap(refreshed))
        XCTAssertEqual(transcript, .ready("**Speaker 1** · 00:42\nChanged sentence.\n"))
    }

    func testAllTranscriptCursorsAreConsumedAndInvalidRepeatedCursorDoesNotCommitPartialText() async throws {
        let record = try syntheticRecord("paged-id", "2026-10-28T08:29:00")
        let first = PlaudTranscriptPage(total: 2, offset: 0, limit: 1, nextCursor: "1", segments: syntheticTranscript().segments)
        let second = PlaudTranscriptPage(total: 2, offset: 1, limit: 1, nextCursor: nil,
            segments: [PlaudSegment(id: "segment-2", startMilliseconds: 3723000, endMilliseconds: 3724000, content: "Closing.", speaker: "Speaker 2")])
        let source = ImportSource([[record]])
        await source.setTranscript(record.id, [first, second])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: source, database: store)
        try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt)
        let stored = try store.notes()
        let note = try XCTUnwrap(stored.first)
        XCTAssertEqual(note.transcriptStatus, .ready)
        let text = try store.transcript(for: note)
        XCTAssertEqual(text, .ready("**Speaker 1** · 00:42\nSynthetic sentence.\n\n**Speaker 2** · 62:03\nClosing.\n"))
        await source.setTranscript(record.id, [first, first])
        try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt)
        let failures = await importer.failures
        XCTAssertEqual(failures.first?.error as? PlaudError, .unreadableTranscript)
        let after = try store.transcript(for: note)
        XCTAssertEqual(after, text)
    }

    func testPeriodPadsDatesFiltersLocallyAndReimportDoesNotDuplicate() async throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8"))
        let records = try [syntheticRecord("outside-before", "2026-08-31T15:59:59"),
            syntheticRecord("lower", "2026-08-31T16:00:00"), syntheticRecord("upper", "2026-10-19T15:59:59"),
            syntheticRecord("outside-after", "2026-10-19T16:00:00")]
        let source = ImportSource([records + [records[1]]])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: source, database: store)
        for _ in 0..<2 {
            try await importer.importPeriod(from: records[1].start, through: records[2].start, timeZone: zone)
        }
        let requests = await source.requests
        XCTAssertEqual(requests.map(\.dateFrom), ["2026-08-31", "2026-08-31"])
        XCTAssertEqual(requests.map(\.dateTo), ["2026-10-20", "2026-10-20"])
        let notes = try store.notes()
        XCTAssertEqual(Set(notes.map(\.plaudID)), ["lower", "upper"])
    }

    func testCancelStopsBeforeNextRecordingAndKeepsSavedNotes() async throws {
        let records = try [syntheticRecord("first", "2026-10-28T08:29:00"), syntheticRecord("second", "2026-10-28T09:00:00")]
        let source = ImportSource([records])
        await source.setTranscript("first", [syntheticTranscript()])
        let store = try MeetDatabase(url: nil)
        let importer = PlaudImporter(source: source, database: store)
        let saved = expectation(description: "first note saved")
        let task = Task {
            try await importer.importPeriod(from: records[0].start, through: records[0].start, timeZone: .gmt,
                progress: { progress in
                    if progress.completed == 1 {
                        saved.fulfill()
                        try? await Task.sleep(for: .seconds(30))
                    }
                })
        }
        await fulfillment(of: [saved], timeout: 3)
        task.cancel()
        do { try await task.value; XCTFail("Import ignored cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let notes = try store.notes()
        XCTAssertEqual(notes.map(\.plaudID), ["first"])
        XCTAssertEqual(notes.first?.transcriptStatus, .ready)
        let calls = await source.transcriptIDs
        XCTAssertEqual(calls, ["first"])
    }

    func testEmptyRereadPreservesSavedTranscriptAndRetriesProcessingInSyncAndRangeImport() async throws {
        for rangeImport in [false, true] {
            let record = try syntheticRecord("cached-id", "2026-11-03T08:29:00")
            let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
            let store = try MeetDatabase(url: nil)
            let original = try XCTUnwrap(store.save(recording: record, transcript: "Saved complete transcript."))
            let source = ImportSource([[record]])
            let importer = PlaudImporter(source: source, database: store)
            let policy = SyncPolicy(firstLaunch: record.start, lastSync: now, lastFullScan: now)
            if rangeImport {
                try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt)
            } else {
                _ = try await importer.sync(policy: policy, now: now, manual: true)
            }
            let pending = try store.notes()
            XCTAssertEqual(pending.first?.transcriptStatus, .processing)
            XCTAssertEqual(pending.first?.transcriptSHA256, original.transcriptSHA256)
            XCTAssertEqual(try store.transcript(for: XCTUnwrap(original)), .ready("Saved complete transcript."))
            // Processing must retry on the next incremental sync, not wait for another daily full scan.
            await source.setTranscript(record.id, [syntheticTranscript("Updated complete transcript.")])
            _ = try await importer.sync(policy: policy, now: now)
            let updated = try store.notes()
            XCTAssertEqual(updated.first?.transcriptStatus, .ready)
            XCTAssertEqual(try store.transcript(for: XCTUnwrap(original)), .ready("**Speaker 1** · 00:42\nUpdated complete transcript.\n"))
        }
    }
}

extension PlaudImportTests {
    @MainActor func testTombstoneSkipsSyncAndPeriodWithoutFetchingTranscript() async throws {
        for range in [false, true] {
            let database = try MeetDatabase(url: nil)
            let record = try syntheticRecord("deleted", "2026-11-03T08:00:00")
            let note = try XCTUnwrap(database.save(recording: record, transcript: "Delete me"))
            try await database.delete(note)
            let source = ImportSource([[record]])
            let importer = PlaudImporter(source: source, database: database)
            if range { try await importer.importPeriod(from: record.start, through: record.start, timeZone: .gmt) }
            else { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: record.start, lastSync: nil, lastFullScan: nil), now: record.start) }
            XCTAssertTrue(try database.notes().isEmpty)
            let calls = await source.transcriptIDs
            XCTAssertTrue(calls.isEmpty)
        }
    }
}

private actor MatchingInvocationProbe {
    var ids: [String] = []
    var states: [TranscriptStatus] = []
    func record(_ id: String, status: TranscriptStatus) { ids.append(id); states.append(status) }
}
