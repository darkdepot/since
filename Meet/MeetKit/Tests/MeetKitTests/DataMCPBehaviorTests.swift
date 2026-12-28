import XCTest
import GRDB
@testable import MeetKit

/// Behaviour kept by the data/MCP performance changes.
@MainActor final class DataMCPBehaviorTests: XCTestCase {
    /// Narrow per-id resolution returns exactly the full index's entries.
    func testNarrowCardLookupMatchesTheFullIndex() throws {
        let (db, _) = try FeedPerformanceTests.fixture()
        try db.writer.read { db in
            let full = try MeetDatabase.cardIndex(in: db)
            let meetings = (0..<40).map { MeetDatabase.noteID(for: "meeting-\($0 * 50)") }
            let notes = (0..<40).map { MeetDatabase.noteID(for: "plaud-\($0 * 40)") }
            let ids = meetings + notes + [UUID()]
            let narrow = try MeetingCardResolver.cards(ids, in: db)
            for id in ids { XCTAssertEqual(narrow[id], full[id], id.uuidString) }
            for id in notes {
                XCTAssertEqual(try MeetingCardResolver.resolve(id.uuidString, timeZone: .gmt, in: db),
                               try MeetingCardResolver(snapshot: MeetDatabase.fetchMeetingSnapshot(db)).resolve(id.uuidString))
            }
            // A meeting id resolves to its recording, as before.
            XCTAssertEqual(try MeetingCardResolver.resolve(meetings[0].uuidString, timeZone: .gmt, in: db).recording?.id,
                           MeetDatabase.noteID(for: "plaud-0"))
            let seventh = MeetDatabase.noteID(for: "plaud-7")
            XCTAssertEqual(try MeetingCardResolver.resolve(try XCTUnwrap(full[seventh]).title, timeZone: .gmt, in: db).id, seventh)
        }
    }

    func testOwnerAutosavesKeepAVersionAtMostEveryFiveMinutes() throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("doc", "2026-11-05T08:00:00"), transcript: "Text"))
        let document = try db.createDocument(meeting: note.id.uuidString, body: "v1")
        let start = try XCTUnwrap(PlaudTime.parseUTC("2026-11-20T10:00:00Z"))
        func ownerSave(_ body: String, after seconds: TimeInterval, agentRevision: Int64? = nil) throws {
            _ = try db.writer.write { try MeetDatabase.saveDocumentBody(document.id, body: body, at: start.addingTimeInterval(seconds),
                                                                        versions: .throttled(agentRevision: agentRevision), in: $0) }
        }
        func versions() throws -> [Int64] {
            try db.writer.read { try Int64.fetchAll($0, sql: "SELECT revision FROM documentVersions WHERE documentID = ? ORDER BY revision", arguments: [document.id.uuidString]) }
        }
        try ownerSave("v2", after: 0)
        try ownerSave("v3", after: 1)
        try ownerSave("v4", after: 2)
        XCTAssertEqual(try versions(), [1], "Autosaves within five minutes keep one copy")
        try ownerSave("v5", after: 301)
        XCTAssertEqual(try versions(), [1, 4])
        // An agent write always keeps the replaced body; the revision it wrote is kept when the owner replaces it.
        let agent = try db.writer.write { try MeetDatabase.saveDocumentBody(document.id, body: "agent", at: start.addingTimeInterval(302), in: $0) }
        XCTAssertEqual(try versions(), [1, 4, 5])
        try ownerSave("owner", after: 303, agentRevision: agent.revision)
        XCTAssertEqual(try versions(), [1, 4, 5, agent.revision])
        XCTAssertEqual(try db.document(document.id)?.body, "owner")
    }

    func testDocumentChipsAreNotRepublishedByAutosaves() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("chips", "2026-11-05T08:00:00"), transcript: "Text"))
        let document = try db.createDocument(meeting: note.id.uuidString, title: "Plan", body: "v1")
        var deliveries: [[MeetDocument]] = []
        let token = db.observeDocuments(forCard: note.id, onError: { XCTFail("\($0)") }, onChange: { deliveries.append($0) })
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.last?.first?.body, "", "Chips never carry the body")
        for index in 0..<3 { try db.saveDocumentBody(document.id, body: "v\(index + 2)") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(deliveries.count, 1, "Autosaves change no chip field")
        try db.updateDocument(document.id, title: "Renamed")
        for _ in 0..<200 where deliveries.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(deliveries.last?.first?.title, "Renamed")
        token.cancel()
    }

    func testShortQueriesMatchTitlesOnlyAndResultsAreCapped() async throws {
        let db = try MeetDatabase(url: nil)
        _ = try db.save(recording: syntheticRecord("title", "2026-11-05T08:00:00", title: "Kickoff"), transcript: "text")
        _ = try db.save(recording: syntheticRecord("body", "2026-11-04T08:00:00", title: "Other"), transcript: "kitchen talk")
        for index in 0..<60 {
            _ = try db.save(recording: syntheticRecord("many-\(index)", "2026-10-01T08:00:00", title: "Many \(index)"), transcript: "budget")
        }
        func search(_ query: String) async throws -> [NoteSearchResult] {
            var value: [NoteSearchResult]?
            let token = db.observeSearch(query, onError: { XCTFail("\($0)") }, onChange: { value = $0 })
            for _ in 0..<400 where value == nil { try await Task.sleep(for: .milliseconds(5)) }
            token.cancel()
            return try XCTUnwrap(value)
        }
        let one = try await search("k"), two = try await search("ki"), many = try await search("budget")
        XCTAssertEqual(one.map(\.title.text), ["Kickoff"], "One letter: titles only")
        XCTAssertEqual(Set(two.map(\.title.text)), ["Kickoff", "Other"])
        XCTAssertEqual(many.count, MeetDatabase.appSearchLimit)
    }

    func testTypingRunsOneSearchPerPause() async throws {
        let db = try MeetDatabase(url: nil)
        _ = try db.save(recording: syntheticRecord("debounce", "2026-11-05T08:00:00", title: "Card fees"), transcript: "fees")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
        model.openSearch()
        for query in ["c", "ca", "car", "card"] { model.searchQuery = query }
        XCTAssertTrue(model.searchPending)
        XCTAssertTrue(model.searchResults.isEmpty, "Nothing runs before the pause")
        for _ in 0..<400 where model.searchResults.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.searchResults.map(\.title.text), ["Card fees"])
        XCTAssertFalse(model.searchPending)
    }

    /// Enter during the typing pause searches at once and opens the first result.
    func testEnterDuringThePauseOpensTheFirstResultAtOnce() async throws {
        let db = try MeetDatabase(url: nil)
        let newest = try XCTUnwrap(db.save(recording: syntheticRecord("enter-a", "2026-11-05T08:00:00", title: "Card fees"), transcript: "card fees"))
        _ = try db.save(recording: syntheticRecord("enter-b", "2026-11-03T08:00:00", title: "Card"), transcript: "other")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
        model.openSearch()
        model.searchQuery = "card fees"
        XCTAssertTrue(model.searchPending, "Still inside the pause")
        model.openSearchResult()
        // The search runs off the main thread; the result opens when it lands.
        XCTAssertTrue(model.searchPresented, "Enter did not search on the main thread")
        for _ in 0..<40 where model.searchPresented { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.searchPresented, "Enter opened a result without waiting for the pause")
        XCTAssertEqual(model.selectedID, newest.id)
        // A query with no match leaves the overlay open, as before.
        model.openSearch(); model.searchQuery = "nothingmatches"
        model.openSearchResult()
        for _ in 0..<40 where model.searchPending { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.searchPresented)
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertFalse(model.searchPending)
    }

    func testMigrationAddsLookupIndexesAndNarrowsTheTranscriptIndexTrigger() throws {
        let db = try MeetDatabase(url: nil)
        try db.writer.read { db in
            let indexes = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
            XCTAssertTrue(indexes.isSuperset(of: ["notes_plaudID", "deletedPlaudIDs_plaudID", "noteMeetings_meetingID"]))
            let trigger = try XCTUnwrap(String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'notes_fts_update'"))
            XCTAssertTrue(trigger.contains("AFTER UPDATE OF title, transcript ON notes"))
        }
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("fts", "2026-11-05T08:00:00", title: "Budget"), transcript: "alpha"))
        try db.writer.write { try $0.execute(sql: "UPDATE notes SET durationSeconds = 99, transcript = 'omega' WHERE id = ?", arguments: [note.id.uuidString]) }
        try db.writer.write { try $0.execute(sql: "UPDATE notes SET durationSeconds = 100 WHERE id = ?", arguments: [note.id.uuidString]) }
        XCTAssertEqual(try db.search("omega").map(\.id), [note.id])
        XCTAssertTrue(try db.search("alpha").isEmpty)
        try db.writer.write { try $0.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)") }
    }

    /// The helper keeps one pool and notices a replaced database file.
    func testHelperReusesOnePoolAndReopensAReplacedFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meet-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("meet.sqlite")
        try MeetDatabase(url: url).writer.close()
        let shared = SharedReadOnlyDatabase(url: url)
        let first = try shared.get()
        XCTAssertTrue(first === (try shared.get()))
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        let replacement = try MeetDatabase(url: url)
        _ = try replacement.save(recording: syntheticRecord("new", "2026-11-05T08:00:00"), transcript: "Text")
        try replacement.writer.close()
        let reopened = try shared.get()
        XCTAssertFalse(first === reopened)
        XCTAssertEqual(try reopened.notes().count, 1)
    }
}
