import XCTest
import Combine
import GRDB
@testable import MeetKit

@MainActor final class DatabaseRecoveryTests: XCTestCase {
    func testAgentChannelFailureLeavesWorkingDatabaseAndLocalEditingAvailable() async throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("agent-failure", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(database.save(recording: record, transcript: "Readable before channel failure"))
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(record.start))
        model.selectedID = note.id
        XCTAssertNil(model.databaseError)
        XCTAssertFalse(model.canRetryDatabaseObservation)
        await model.waitForTranscript(.ready("Readable before channel failure"))

        model.beginRenaming()
        model.titleDraft = "Edited locally after channel failure"
        model.saveTitle()
        await model.waitForNotes { $0.first?.title == "Edited locally after channel failure" }
        XCTAssertEqual(try database.note(note.id)?.title, "Edited locally after channel failure")
        _ = try database.save(recording: record, transcript: "Still writing and observing locally")
        await model.waitForTranscript(.ready("Still writing and observing locally"))
        XCTAssertEqual(try database.note(note.id)?.transcript, "Still writing and observing locally")
        XCTAssertNil(model.databaseError)
        XCTAssertFalse(model.canRetryDatabaseObservation)
    }

    func testTranscriptObservationErrorCanRetryWhileFeedRemainsAvailable() async throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("recover-text", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(database.save(recording: record, transcript: "Saved text"))
        try await database.writer.write { try $0.execute(sql: "ALTER TABLE notes RENAME COLUMN transcript TO unavailableTranscript") }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(record.start))
        XCTAssertEqual(model.noteCount, 1)
        XCTAssertNil(model.databaseError)
        model.selectedID = note.id
        // The transcript is read off the main actor: its error arrives a moment later.
        for _ in 0..<400 where model.transcriptError == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.transcriptError)
        XCTAssertTrue(model.canRetryDatabaseObservation)
        try await database.writer.write { try $0.execute(sql: "ALTER TABLE notes RENAME COLUMN unavailableTranscript TO transcript") }
        model.retryDatabaseObservation()
        await model.waitForTranscript(.ready("Saved text"))
        XCTAssertNil(model.transcriptError)
        XCTAssertFalse(model.canRetryDatabaseObservation)
        try await database.writer.write { try $0.execute(sql: "UPDATE notes SET transcript = 'Still live'") }
        await model.waitForTranscript(.ready("Still live"))
    }

    func testObservationRecoversAfterReadErrorEvenWhenPlaudIsOffline() async throws {
        for recovery in ["sync", "period", "explicit"] {
            let database = try MeetDatabase(url: nil)
            let record = try syntheticRecord("recover-observation", "2026-11-03T08:00:00")
            let note = try XCTUnwrap(database.save(recording: record, transcript: "Before read error"))
            let source = ImportSource([[]])
            await source.setFailure(.network)
            let model = MeetModel(source: source, database: database, preferences: MemoryFeedPreferences(record.start))
            model.selectedID = note.id
            let failed = observedExpectation("GRDB observation failed") { model.databaseError != nil }
            // Invalidate the observed SELECT in the real GRDB database, not a fake callback.
            try await database.writer.write { db in
                try db.execute(sql: "ALTER TABLE notes RENAME TO unavailableNotes")
                try db.notifyChanges(in: DatabaseRegion.fullDatabase)
            }
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertNotNil(model.databaseError)
            XCTAssertEqual(model.transcriptError, model.databaseError)
            XCTAssertTrue(model.canRetryDatabaseObservation)
            try await database.writer.write { try $0.execute(sql: "ALTER TABLE unavailableNotes RENAME TO notes") }
            _ = try database.save(recording: syntheticRecord(record.id, "2026-11-03T08:00:00", title: "Recovered title"), transcript: "Recovered text")
            _ = try database.save(recording: syntheticRecord("another", "2026-11-03T09:00:00"), transcript: "Another note")
            if recovery == "sync" { await model.sync(manual: true) }
            else if recovery == "period" { await model.performImport(from: record.start, through: record.start) }
            else { model.retryDatabaseObservation() }
            await model.waitForNotes { $0.count == 2 && $0.first(where: { $0.id == note.id })?.title == "Recovered title" }
            await model.waitForTranscript(.ready("Recovered text"))
            XCTAssertNil(model.databaseError)
            XCTAssertNil(model.transcriptError)
            XCTAssertFalse(model.canRetryDatabaseObservation)
            if recovery == "explicit" {
                XCTAssertNil(model.syncError)
                let requests = await source.requests
                XCTAssertTrue(requests.isEmpty)
            } else { XCTAssertEqual(model.syncError, PlaudError.network.localizedDescription) }
            XCTAssertEqual(model.noteCount, 2)
            XCTAssertEqual(model.selectedNote?.title, "Recovered title")
            XCTAssertEqual(model.selectedTranscript, .ready("Recovered text"))
            _ = try database.save(recording: record, transcript: "Still observing")
            await model.waitForTranscript(.ready("Still observing"))
            XCTAssertEqual(model.selectedTranscript, .ready("Still observing"))
            try await database.delete(note)
            await model.waitForNotes { $0.count == 1 }
            XCTAssertNil(model.selectedID)
        }
    }
}

extension DatabaseRecoveryTests {
    func testFailedDatabaseOpenSurfacesErrorWithoutCrashingOrCallingPlaudImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("meet.sqlite")
        try Data("Synthetic corrupt database".utf8).write(to: url)
        let opening = Result { try MeetDatabase(url: url) }
        guard case .failure(let error) = opening else { return XCTFail("Expected a corrupt-file error") }
        XCTAssertTrue(error.localizedDescription.contains("file is not a database"))
        let source = ImportSource([[]])
        let preferences = MemoryFeedPreferences(Date(timeIntervalSince1970: 1_700_000_000))
        preferences.lastSync = preferences.firstLaunch
        let model = MeetModel(source: source, databaseResult: opening, preferences: preferences)
        XCTAssertEqual(model.databaseError, error.localizedDescription)
        XCTAssertFalse(model.canRetryDatabaseObservation)
        await model.sync(manual: true)
        await model.performImport(from: preferences.firstLaunch, through: preferences.firstLaunch)
        model.retryDatabaseObservation()
        XCTAssertEqual(model.databaseError, error.localizedDescription)
        XCTAssertEqual(model.syncError, error.localizedDescription)
        XCTAssertTrue(model.notes.isEmpty)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.progress)
        XCTAssertEqual(preferences.lastSync, preferences.firstLaunch)
        let requests = await source.requests
        XCTAssertTrue(requests.isEmpty)
    }
}

extension DatabaseRecoveryTests {
    func testRetryReopensFailedDatabaseThenObservesImportsAndSearchWithoutCallingPlaudOnRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parent = root.appendingPathComponent("blocked")
        try Data("A file blocks the database directory".utf8).write(to: parent)
        let url = parent.appendingPathComponent("meet.sqlite")
        var opens = 0
        let open = { opens += 1; return try MeetDatabase(url: url) }
        let initial = Result(catching: open)
        guard case .failure = initial else { return XCTFail("Expected real open failure") }
        let record = try syntheticRecord("retry-open", "2026-11-05T12:00:00", title: "Recovered planning")
        let source = ImportSource([[record]])
        await source.setTranscript(record.id, [syntheticTranscript()])
        let preferences = MemoryFeedPreferences(record.start.addingTimeInterval(-86400))
        preferences.lastSync = record.start; preferences.lastFullScan = record.start
        let model = MeetModel(source: source, databaseResult: initial, preferences: preferences,
            timeZone: .gmt, now: { record.start }, databaseOpener: open)
        XCTAssertTrue(model.canRetryDatabaseObservation)
        model.retryDatabaseObservation()
        XCTAssertEqual(opens, 2)
        XCTAssertNotNil(model.databaseError)
        XCTAssertTrue(model.notes.isEmpty)
        try FileManager.default.removeItem(at: parent)
        model.openSearch(); model.searchQuery = "planning"
        model.retryDatabaseObservation()
        XCTAssertEqual(opens, 3)
        XCTAssertNil(model.databaseError)
        XCTAssertFalse(model.canRetryDatabaseObservation)
        XCTAssertNil(preferences.lastSync); XCTAssertNil(preferences.lastFullScan); XCTAssertNil(model.lastSync)
        let beforeImport = await source.requests
        XCTAssertTrue(beforeImport.isEmpty, "Retry opening must never call Plaud")
        await model.sync(manual: true)
        await model.waitForNotes { $0.count == 1 }
        XCTAssertEqual(model.notes.first?.title, "Recovered planning")
        for _ in 0..<100 where model.searchResults.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.searchResults.count, 1, "Search must observe the reopened database")
        model.selectedID = model.notes.first?.id
        XCTAssertNotNil(model.selectedNote)
        XCTAssertNil(model.transcriptError)
    }
}


extension DatabaseRecoveryTests {
    func testAutomaticScheduleSurvivesInitialOpenFailureAndImportsAfterRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parent = root.appendingPathComponent("blocked")
        try Data("Blocks initial database opening".utf8).write(to: parent)
        let url = parent.appendingPathComponent("meet.sqlite")
        let open = { try MeetDatabase(url: url) }
        let record = try syntheticRecord("scheduled-recovery", "2026-11-05T12:00:00", title: "Scheduled recovery")
        let source = ImportSource([[record]])
        await source.setTranscript(record.id, [syntheticTranscript()])
        let model = MeetModel(source: source, databaseResult: Result(catching: open),
            preferences: MemoryFeedPreferences(record.start.addingTimeInterval(-86400)), timeZone: .gmt,
            now: { record.start }, databaseOpener: open)
        let lifetime = Task { await model.run() }
        defer { lifetime.cancel() }
        for _ in 0..<100 where model.nextAttempt == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.nextAttempt, record.start.addingTimeInterval(900))
        XCTAssertNotNil(model.databaseError)
        try FileManager.default.removeItem(at: parent)
        model.retryDatabaseObservation()
        XCTAssertNil(model.databaseError)
        XCTAssertEqual(model.nextAttempt, record.start.addingTimeInterval(900))
        let beforeTick = await source.requests
        XCTAssertTrue(beforeTick.isEmpty)
        // Exercise the actual scheduled-tick consumer, not the manual Sync now path.
        await model.timerFired()
        await model.waitForNotes { $0.count == 1 }
        XCTAssertEqual(model.notes.first?.title, "Scheduled recovery")
        XCTAssertNil(model.syncError)
        let afterTick = await source.requests
        XCTAssertEqual(afterTick.count, 1)
    }
}
