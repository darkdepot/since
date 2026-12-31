import XCTest
import GRDB
@testable import MeetKit

final class ClassFixTests: XCTestCase {
    func testBadTranscriptDoesNotStarveHealthyRecordInSyncOrPeriodAndRetriesNextSync() async throws {
        for range in [false, true] {
            let bad = try syntheticRecord("bad", range ? "2026-11-03T08:00:00" : "2026-11-03T09:00:00")
            let good = try syntheticRecord("good", range ? "2026-11-03T09:00:00" : "2026-11-03T08:00:00")
            let source = ImportSource([[bad, good]])
            await source.setTranscript(bad.id, [.init(total: 1, offset: 0, limit: 500, nextCursor: nil, segments: [])])
            await source.setTranscript(good.id, [syntheticTranscript()])
            let store = try MeetDatabase(url: nil)
            let importer = PlaudImporter(source: source, database: store)
            let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
            let policy = SyncPolicy(firstLaunch: now.addingTimeInterval(-86_400), lastSync: now, lastFullScan: now)
            if range { try await importer.importPeriod(from: bad.start, through: good.start, timeZone: .gmt) }
            else { _ = try await importer.sync(policy: policy, now: now) }
            let failures = await importer.unreadableRecordings
            XCTAssertEqual(failures.map(\.id), [bad.id])
            let notes = try store.notes()
            XCTAssertEqual(notes.first { $0.plaudID == "good" }?.transcriptStatus, .ready)
            await source.setTranscript(bad.id, [syntheticTranscript()])
            _ = try await importer.sync(policy: policy, now: now)
            let retried = try store.notes()
            XCTAssertEqual(retried.filter { $0.transcriptStatus == .ready }.count, 2)
        }
    }

    func testBadListRowDoesNotDiscardHealthyRows() throws {
        let text = #"{"data":[{"id":"bad","name":"Bad","start_at":"broken","duration":0},{"id":"good","name":"Good","start_at":"2026-11-03T08:00:00","duration":60000}],"page":1,"page_size":100}"#
        let page = try toolResult(text).recordings()
        XCTAssertEqual(page.data.map(\.id), ["good"])
        XCTAssertEqual(page.rawCount, 2)
        XCTAssertEqual(page.invalidRecordCount, 1)
    }

    func testStorageWriteFailureDoesNotStarveOthersAndRetriesWithoutListEntry() async throws {
        for range in [false, true] {
            let database = try MeetDatabase(url: nil)
            let bad = try syntheticRecord("bad", "2026-11-03T09:00:00"), good = try syntheticRecord("good", "2026-11-03T08:00:00")
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER fail_bad BEFORE INSERT ON notes WHEN NEW.plaudID = 'bad' BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END")
            }
            let source = ImportSource([[bad, good]])
            let importer = PlaudImporter(source: source, database: database)
            let policy = SyncPolicy(firstLaunch: good.start, lastSync: good.start, lastFullScan: good.start)
            do {
                if range { try await importer.importPeriod(from: good.start, through: bad.start, timeZone: .gmt) }
                else { _ = try await importer.sync(policy: policy, now: bad.start) }
                XCTFail("Expected database write failure")
            } catch { XCTAssertTrue(error is DatabaseError, "A write error must stay distinct from an unreadable transcript") }
            XCTAssertEqual(try database.notes().map(\.plaudID), ["good"])
            let unreadable = await importer.unreadableRecordings
            XCTAssertTrue(unreadable.isEmpty)
            try await database.writer.write { try $0.execute(sql: "DROP TRIGGER fail_bad") }
            await source.replacePages([[]])
            _ = try await importer.sync(policy: policy, now: bad.start)
            XCTAssertEqual(Set(try database.notes().map(\.plaudID)), ["good", "bad"])
        }
    }
    func testLaterListPageFailureStillImportsEarlierFetchedRecords() async throws {
        let record = try syntheticRecord("healthy", "2026-11-03T09:00:00")
        let source = ImportSource([Array(repeating: record, count: 100)])
        await source.failPage(2, .network)
        await source.setTranscript(record.id, [syntheticTranscript()])
        let store = try MeetDatabase(url: nil)
        let consumer = PlaudImporter(source: source, database: store)
        do { _ = try await consumer.sync(policy: SyncPolicy(firstLaunch: record.start, lastSync: nil, lastFullScan: nil), now: record.start); XCTFail("Expected page failure") }
        catch { XCTAssertEqual(error as? PlaudError, .network) }
        let notes = try store.notes()
        XCTAssertEqual(notes.first?.transcriptStatus, .ready)
    }

    func testBadRowInFullPageDoesNotPrematurelyStopPagination() async throws {
        let jsonRows: [[String: Any]] = (0..<100).map { index in
            ["id": "v-\(index)", "name": "Synthetic", "start_at": index == 0 ? "invalid" : "2026-11-03T09:00:00", "duration": 60000]
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["data": jsonRows, "page": 1, "page_size": 100])
        let decoded = try JSONDecoder().decode(PlaudRecordingsPage.self, from: bytes)
        XCTAssertEqual(decoded.data.count, 99)
        let late = try syntheticRecord("nextpage", "2026-11-03T08:00:00")
        let source = ImportSource([[], [late]])
        await source.overridePage(1, decoded)
        let store = try MeetDatabase(url: nil), now = late.start.addingTimeInterval(86_400)
        let importer = PlaudImporter(source: source, database: store)
        do { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: late.start.addingTimeInterval(-86_400), lastSync: now, lastFullScan: now), now: now); XCTFail("Invalid row must be reported") }
        catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
        let requests = await source.requests
        XCTAssertEqual(requests.map(\.page), [1, 2])
        let notes = try store.notes()
        XCTAssertEqual(notes.count, 100)
        XCTAssertTrue(notes.contains { $0.plaudID == late.id })
    }

    func testTypedCancellationStillStopsBatchImmediately() async throws {
        let bad = try syntheticRecord("cancel", "2026-11-03T09:00:00"), good = try syntheticRecord("healthy", "2026-11-03T08:00:00")
        let source = ImportSource([[bad, good]])
        await source.failTranscript(bad.id, .cancelled)
        let store = try MeetDatabase(url: nil), now = bad.start
        let importer = PlaudImporter(source: source, database: store)
        do { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: good.start, lastSync: nil, lastFullScan: nil), now: now); XCTFail("Expected cancellation") }
        catch { XCTAssertEqual(error as? PlaudError, .cancelled) }
        let calls = await source.transcriptIDs
        XCTAssertEqual(calls, [bad.id])
        let notes = try store.notes()
        XCTAssertFalse(notes.contains { $0.plaudID == good.id })
    }
}

extension ClassFixTests {
    func testDurationOutsideSQLiteIntegerRangeDoesNotCrashOrStarveHealthyRecording() async throws {
        for range in [false, true] {
            let good = try syntheticRecord("healthy", "2026-11-03T08:00:00")
            // The Plaud display formatter accepts this many minutes, but seconds exceed Int64.
            let oversized = try PlaudRecording(id: "oversized", name: "Synthetic", start: good.start.addingTimeInterval(60), duration: 1e19)
            let database = try MeetDatabase(url: nil)
            let source = ImportSource([[oversized, good]])
            await source.setTranscript(good.id, [syntheticTranscript()])
            let importer = PlaudImporter(source: source, database: database)
            do {
                if range { try await importer.importPeriod(from: good.start, through: oversized.start, timeZone: .gmt) }
                else { _ = try await importer.sync(policy: SyncPolicy(firstLaunch: good.start, lastSync: nil, lastFullScan: nil), now: oversized.start) }
                XCTFail("An out-of-range integer must be rejected")
            } catch { XCTAssertEqual(error as? PlaudError, .invalidResponse) }
            XCTAssertEqual(try database.notes().map(\.plaudID), [good.id])
            let failures = await importer.failures
            XCTAssertEqual(failures.map(\.recordingID), [oversized.id])
            let unreadable = await importer.unreadableRecordings
            XCTAssertTrue(unreadable.isEmpty)
        }
    }
    func testDuplicatePlaudIDsPermittedBySchemaDoNotTrapSync() async throws {
        let database = try MeetDatabase(url: nil)
        try await database.writer.write { db in
            for id in [UUID().uuidString, UUID().uuidString] {
                try db.execute(sql: "INSERT INTO notes (id, plaudID, transcriptStatus) VALUES (?, 'duplicate', 'ready')", arguments: [id])
            }
        }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let importer = PlaudImporter(source: ImportSource([[]]), database: database)
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: now, lastSync: now, lastFullScan: now), now: now)
        XCTAssertEqual(try database.notes().count, 2, "Importer must not delete rows to repair schema-permitted duplicates")
    }
}

extension ClassFixTests {
    @MainActor
    func testEmptyPlaudIDRowIsHiddenAndDoesNotFailFullOrIncrementalSync() async throws {
        for fullScan in [false, true] {
            let database = try MeetDatabase(url: nil)
            let record = try syntheticRecord("healthy-plaud-id", "2026-11-03T08:00:00")
            let emptyRowID = UUID().uuidString
            try await database.writer.write { db in
                // Omitted plaudID and status use the schema's empty/processing defaults.
                try db.execute(sql: "INSERT INTO notes (id, title, start) VALUES (?, 'No Plaud recording', ?)",
                    arguments: [emptyRowID, MeetDatabase.timestamp(record.start)])
            }
            let source = ImportSource([[record]])
            await source.setTranscript(record.id, [syntheticTranscript()])
            let model = MeetModel(source: source, database: database, preferences: MemoryFeedPreferences(record.start))
            XCTAssertTrue(model.notes.isEmpty)
            XCTAssertTrue(model.days.isEmpty)
            XCTAssertEqual(model.noteCount, 0)
            XCTAssertTrue(try database.notes().isEmpty)
            let importer = PlaudImporter(source: source, database: database)
            let policy = SyncPolicy(firstLaunch: record.start, lastSync: record.start,
                lastFullScan: fullScan ? nil : record.start)
            do {
                let result = try await importer.sync(policy: policy, now: record.start)
                XCTAssertEqual(result.fullScan, fullScan)
                XCTAssertEqual(result.completedAt, record.start)
            } catch { XCTFail("Empty plaudID must not fail sync: \(error)") }
            let failures = await importer.failures
            let unreadable = await importer.unreadableRecordings
            let transcriptIDs = await source.transcriptIDs
            XCTAssertTrue(failures.isEmpty)
            XCTAssertTrue(unreadable.isEmpty)
            XCTAssertEqual(transcriptIDs, [record.id])
            await model.waitForNotes { $0.contains { $0.plaudID == record.id && $0.transcriptStatus == .ready } }
            XCTAssertEqual(model.notes.map(\.plaudID), [record.id])
            XCTAssertEqual(model.noteCount, 1)
            XCTAssertEqual(try database.notes().map(\.plaudID), [record.id])
            let rawCount = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM notes") }
            XCTAssertEqual(rawCount, 2, "Filtering must preserve the row for its owning feature")
        }
    }
}
