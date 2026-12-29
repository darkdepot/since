import XCTest
import Combine
@testable import MeetKit

@MainActor final class MemoryFeedPreferences: FeedPreferences {
    let firstLaunch: Date
    var lastSync: Date?
    var lastFullScan: Date?
    var automaticSync = true
    var hasConnected = false
    var plaudEnabled: Bool?
    init(_ firstLaunch: Date, plaudEnabled: Bool? = true) {
        self.firstLaunch = firstLaunch
        self.plaudEnabled = plaudEnabled
    }
}

@MainActor final class MeetModelTests: XCTestCase {
    func testStartupTimerToggleManualSyncAndEnglishLocalDayGrouping() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try syntheticRecord("ae3-id", "2026-10-28T08:29:00", title: "Synthetic consultation")
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-10-28T09:00:00"))
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-86_400))
        let source = ImportSource([[record]])
        await source.setTranscript(record.id, [syntheticTranscript()])
        let store = try MeetDatabase(url: nil)
        let model = MeetModel(source: source, database: store, preferences: preferences,
            timeZone: try XCTUnwrap(TimeZone(identifier: "Etc/GMT-8")), now: { now })
        await model.start()
        await model.waitForNotes { $0.count == 1 && $0.first?.transcriptStatus == .ready }
        XCTAssertEqual(model.notes.map(\.plaudID), [record.id])
        XCTAssertEqual(model.days.count, 1)
        XCTAssertEqual(model.formatted(model.days[0].date, "yyyy-MM-dd"), "2026-10-28")
        XCTAssertEqual(model.formatted(try XCTUnwrap(model.notes.first?.date), "HH:mm"), "16:29")
        XCTAssertEqual(preferences.lastSync, now)
        XCTAssertEqual(preferences.lastFullScan, now)
        XCTAssertEqual(MeetModel.syncInterval, 900)
        model.automaticSync = false
        await model.timerFired()
        var requests = await source.requests
        XCTAssertEqual(requests.count, 1)
        await model.sync(manual: true)
        requests = await source.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(preferences.automaticSync)
        model.automaticSync = true
        await model.timerFired()
        requests = await source.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(model.notes.count, 1)
    }

    func testExpiredAuthenticationAndNetworkErrorRetainExistingFeedAndTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try syntheticRecord("saved-id", "2026-10-28T08:29:00")
        let store = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(store.save(recording: record, transcript: "Saved text"))
        let source = ImportSource([[]])
        let preferences = MemoryFeedPreferences(record.start)
        preferences.hasConnected = true
        let model = MeetModel(source: source, database: store, preferences: preferences)
        await model.waitForNotes { $0.count == 1 }
        model.selectedID = note.id
        await model.waitForTranscript(.ready("Saved text"))
        for error in [PlaudError.authenticationExpired, .network] {
            await source.setFailure(error)
            await model.sync(manual: true)
            XCTAssertEqual(model.notes.map(\.id), [note.id])
            XCTAssertEqual(model.syncError, error.localizedDescription)
            XCTAssertFalse(model.busy)
            XCTAssertNil(preferences.lastSync)
            XCTAssertEqual(note.transcript, "Saved text")
        }
        XCTAssertEqual(model.authentication, .expired)
    }

    func testSignInIsExplicitAndSignedOutStartupDoesNotImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let source = ImportSource([[]])
        await source.setAuth(.notSignedIn)
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now))
        await model.start()
        let before = await source.requests
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(model.authentication, .notSignedIn)
        await model.connect()
        let after = await source.requests
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(model.authentication, .signedIn)
    }

    func testPartialBatchKeepsHealthyNotesAndDoesNotAdvanceSyncTimesOrHideExpiredLogin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let invalid = try syntheticRecord("invalid", "2026-11-03T09:00:00")
        let expired = try syntheticRecord("expired", "2026-11-03T08:00:00")
        let healthy = try syntheticRecord("healthy", "2026-11-03T07:00:00")
        let source = ImportSource([[invalid, expired, healthy]])
        await source.failTranscript(invalid.id, .invalidResponse)
        await source.failTranscript(expired.id, .authenticationExpired)
        await source.setTranscript(healthy.id, [syntheticTranscript()])
        let preferences = MemoryFeedPreferences(healthy.start)
        preferences.hasConnected = true
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil), preferences: preferences)
        await model.sync(manual: true)
        await model.waitForNotes { $0.first(where: { $0.plaudID == healthy.id })?.transcriptStatus == .ready }
        XCTAssertEqual(model.notes.first { $0.plaudID == healthy.id }?.transcriptStatus, .ready)
        XCTAssertEqual(model.authentication, .expired)
        XCTAssertEqual(model.syncError, PlaudError.authenticationExpired.localizedDescription)
        XCTAssertNil(preferences.lastSync)
        XCTAssertNil(preferences.lastFullScan)
    }
}

@MainActor extension MeetModel {
    /// Waits for observation delivery; never reloads the model or the database.
    func waitForTranscript(_ expected: NoteTranscript, file: StaticString = #filePath, line: UInt = #line) async {
        let delivered = observedExpectation("selected transcript observation delivered") { self.selectedTranscript == expected }
        await XCTestCase().fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(selectedTranscript, expected, file: file, line: line)
    }
    func waitForNotes(_ predicate: @escaping ([MeetNoteSummary]) -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let delivered = observedExpectation("database observation delivered") { predicate(self.notes) }
        await XCTestCase().fulfillment(of: [delivered], timeout: 3)
        XCTAssertTrue(predicate(notes), file: file, line: line)
    }
}

extension MeetModelTests {
    func testObservationUpdatesFeedCountSelectedTitleAndTranscriptThenClearsDeletedSelection() async throws {
        let database = try MeetDatabase(url: nil)
        let source = ImportSource([[]]); await source.setAuth(.notSignedIn)
        let model = MeetModel(source: source, database: database, preferences: MemoryFeedPreferences(Date()))
        await model.start()
        let record = try syntheticRecord("observe", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(database.save(recording: record, transcript: "Original"))
        await model.waitForNotes { $0.count == 1 }
        XCTAssertEqual(model.noteCount, 1)
        model.selectedID = note.id
        await model.waitForTranscript(.ready("Original"))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE notes SET title = 'Remote title', transcript = 'Remote text', transcriptStatus = 'none' WHERE id = ?", arguments: [note.id.uuidString])
        }
        await model.waitForNotes { $0.first?.title == "Remote title" }
        await model.waitForTranscript(.ready("Remote text"))
        XCTAssertEqual(model.selectedNote?.title, "Remote title")
        await model.waitForTranscript(.ready("Remote text"))
        _ = try database.save(recording: record, transcript: nil)
        await model.waitForNotes { $0.first?.transcriptStatus == .processing }
        XCTAssertEqual(model.selectedTranscript, .ready("Remote text"))
        try await database.delete(note)
        await model.waitForNotes { $0.isEmpty }
        XCTAssertEqual(model.noteCount, 0)
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.selectedNote)
    }
    func testNewFileDatabaseResetsFileEraSyncDatesButKeepsFirstLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let preferences = MemoryFeedPreferences(first)
        preferences.lastSync = first; preferences.lastFullScan = first
        let url = root.appendingPathComponent("meet.sqlite")
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: url), preferences: preferences)
        XCTAssertNil(model.lastSync)
        XCTAssertNil(preferences.lastSync); XCTAssertNil(preferences.lastFullScan)
        XCTAssertEqual(preferences.firstLaunch, first)
        preferences.lastSync = first; preferences.lastFullScan = first
        let reopened = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: url), preferences: preferences)
        XCTAssertEqual(reopened.lastSync, first)
        XCTAssertEqual(preferences.lastFullScan, first)
    }
}

extension MeetModelTests {
    func testMalformedUUIDDoesNotCrashStartupOrHideHealthyLocalNote() async throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("healthy", "2026-11-03T08:00:00"), transcript: "Healthy text")
        try await database.writer.write { try $0.execute(sql: "INSERT INTO notes (id, plaudID) VALUES ('not-a-uuid', 'broken')") }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        XCTAssertEqual(model.notes.map(\.plaudID), ["healthy"])
        XCTAssertNil(model.databaseError)
        model.selectedID = model.notes.first?.id
        await model.waitForTranscript(.ready("Healthy text"))
    }
}
