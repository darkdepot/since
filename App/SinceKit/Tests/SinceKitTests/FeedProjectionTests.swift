import XCTest
import Combine
import GRDB
@testable import MeetKit

@MainActor final class FeedProjectionTests: XCTestCase {
    func testUnchangedReadyNoteSyncReadsOnlyMetadataInIncrementalAndManualPaths() async throws {
        for manual in [false, true] {
            let database = try MeetDatabase(url: nil)
            let record = try syntheticRecord("unchanged-ready", "2026-11-03T08:00:00")
            let note = try XCTUnwrap(database.save(recording: record, transcript: "Keep the stored body"))
            XCTAssertEqual(note.transcriptStatus, .ready)
            // Outside the manual seven-day refresh window: neither path needs a body.
            let now = record.start.addingTimeInterval(14 * 86_400)
            let source = ImportSource([[]])
            let importer = PlaudImporter(source: source, database: database)
            let trace = ReadTrace()
            try await database.writer.write { db in
                db.trace { if case .statement(let statement) = $0 { trace.append(statement.sql) } }
            }
            let result = try await importer.sync(policy: SyncPolicy(firstLaunch: record.start,
                lastSync: now.addingTimeInterval(-900), lastFullScan: now), now: now, manual: manual)
            let reads = trace.reads
            XCTAssertFalse(reads.isEmpty, "Sync must actually read the saved metadata")
            XCTAssertTrue(reads.allSatisfy { !$0.contains("*") && ($0.range(of: #"(?i)\btranscript\b"#, options: .regularExpression) == nil) }, "Unchanged sync read full text (manual=\(manual)): \(reads)")
            XCTAssertEqual(result.fullScan, manual)
            let requests = await source.requests
            let transcriptIDs = await source.transcriptIDs
            let failures = await importer.failures
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue(transcriptIDs.isEmpty)
            XCTAssertTrue(failures.isEmpty)
            // Inspect the body only after capturing the sync trace. Genuine saves may read it.
            XCTAssertEqual(try database.notes(), [note])
        }
    }

    func testFeedAndCountNeverReadTranscriptAndTextOnlyChangesDoNotPublishFeed() async throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("projection", "2026-11-03T08:00:00")
        _ = try database.save(recording: record, transcript: "Original text")
        let trace = ReadTrace()
        try await database.writer.write { db in
            db.trace { if case .statement(let statement) = $0 { trace.append(statement.sql) } }
        }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(record.start))
        XCTAssertEqual(model.noteCount, 1)
        XCTAssertEqual(model.notes.map(\.plaudID), [record.id])
        XCTAssertFalse(trace.reads.isEmpty)
        XCTAssertTrue(trace.reads.allSatisfy { !$0.contains("*") && ($0.range(of: #"(?i)\btranscript\b"#, options: .regularExpression) == nil) }, "Feed read full text: \(trace.reads)")
        let feedChanged = expectation(description: "Text-only update must not publish the feed")
        feedChanged.isInverted = true
        let subscription = ObservedValues({ model.notes }, willChange: { _ in feedChanged.fulfill() })
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE notes SET transcript = 'Changed while closed' WHERE plaudID = ?", arguments: [record.id])
        }
        await fulfillment(of: [feedChanged], timeout: 0.2)
        XCTAssertEqual(model.noteCount, 1)
        XCTAssertEqual(model.selectedTranscript, .processing)
        withExtendedLifetime(subscription) {}
    }

    func testOpenTranscriptStaysLiveWithoutHashChangesAndFollowsSelection() async throws {
        let database = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(database.save(recording: syntheticRecord("first", "2026-11-03T08:00:00"), transcript: "First text"))
        let second = try XCTUnwrap(database.save(recording: syntheticRecord("second", "2026-11-03T09:00:00"), transcript: "Second text"))
        let trace = ReadTrace()
        try await database.writer.write { db in
            db.trace { if case .statement(let statement) = $0 { trace.append(statement.sql) } }
        }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        XCTAssertEqual(model.notes.map(\.id), [second.id, first.id])
        model.selectedID = first.id
        await model.waitForTranscript(.ready("First text"))
        let feedChanged = expectation(description: "Open text changes must not publish the feed")
        feedChanged.isInverted = true
        let subscription = ObservedValues({ model.notes }, willChange: { _ in feedChanged.fulfill() })
        try await database.writer.write { db in
            // Deliberately leave hash/status/metadata untouched: text is the observed value.
            try db.execute(sql: "UPDATE notes SET transcript = 'Live first text' WHERE id = ?", arguments: [first.id.uuidString])
        }
        await model.waitForTranscript(.ready("Live first text"))
        await fulfillment(of: [feedChanged], timeout: 0.2)
        model.selectedID = second.id
        await model.waitForTranscript(.ready("Second text"))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE notes SET transcript = 'Closed first text' WHERE id = ?", arguments: [first.id.uuidString])
            try db.execute(sql: "UPDATE notes SET transcript = 'Live second text' WHERE id = ?", arguments: [second.id.uuidString])
        }
        await model.waitForTranscript(.ready("Live second text"))
        let textReads = trace.reads.filter { $0.hasPrefix("SELECT transcript ") }
        XCTAssertFalse(textReads.isEmpty)
        XCTAssertTrue(textReads.allSatisfy { $0.contains("WHERE id = ?") })
        model.selectedID = nil
        let readsBefore = trace.reads.count
        try await database.writer.write { try $0.execute(sql: "UPDATE notes SET transcript = 'All closed'") }
        XCTAssertEqual(trace.reads.count, readsBefore, "Closing the note must cancel its text observation")
        XCTAssertEqual(model.selectedTranscript, .processing)
        XCTAssertEqual(model.noteCount, 2)
        withExtendedLifetime(subscription) {}
    }
}

private final class ReadTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []
    func append(_ sql: String) { lock.lock(); defer { lock.unlock() }; statements.append(sql) }
    var reads: [String] {
        lock.lock(); defer { lock.unlock() }
        return statements.filter { $0.uppercased().hasPrefix("SELECT") && $0.lowercased().contains("from notes") }
    }
}
