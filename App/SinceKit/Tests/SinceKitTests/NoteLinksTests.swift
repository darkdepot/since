import XCTest
import GRDB
@testable import MeetKit

@MainActor final class NoteLinksTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private func note(_ db: MeetDatabase, _ name: String = "links") throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: name, name: name, start: now.addingTimeInterval(-3600), duration: 60), transcript: "Text"))
    }
    func testLinksTableIsRegisteredByLatestMigration() throws {
        let db = try MeetDatabase(url: nil)
        try db.writer.read { database in
            XCTAssertTrue(try database.tableExists("noteLinks"), "The shipped schema must store links")
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT strict FROM pragma_table_list WHERE name = 'noteLinks'"), 1)
            XCTAssertEqual(try String.fetchOne(database, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), MeetDatabase.latestMigration)
            XCTAssertTrue(MeetDatabase.latestMigration == expectedLatestMeetMigrationID)
            let columns = try Row.fetchAll(database, sql: "PRAGMA index_info(noteLinks_card_created)")
            XCTAssertEqual(columns.map { $0["name"] as String }, ["cardID", "createdAt"])
            XCTAssertTrue(try Row.fetchAll(database, sql: "PRAGMA foreign_key_list(noteLinks)").isEmpty)
        }
    }
    func testNormalizationPreservesAcceptedURLAndOnlyCanonicalizesSchemeHostAndOnePathSlash() throws {
        let first = try NormalizedNoteLink.normalize("  HTTPS://GitHub.com/org/repo/pull/7/\n")
        XCTAssertEqual(first.url, "HTTPS://GitHub.com/org/repo/pull/7/")
        XCTAssertEqual(first.urlKey, "https://github.com/org/repo/pull/7")
        XCTAssertEqual(first.urlKey, try NormalizedNoteLink.normalize("https://github.com/org/repo/pull/7").urlKey)
        XCTAssertEqual(try NormalizedNoteLink.normalize("github.com/").url, "https://github.com/")
        XCTAssertEqual(try NormalizedNoteLink.normalize("localhost:5173", savedURL: "https://localhost:5173").url, "https://localhost:5173")
        XCTAssertEqual(try NormalizedNoteLink.normalize("Example.com:8080/path").urlKey, "https://example.com:8080/path")
        XCTAssertEqual(try NormalizedNoteLink.normalize("http://[::1]:5173/a/", savedURL: "http://[::1]:5173/a/").urlKey, "http://[::1]:5173/a")
        XCTAssertEqual(try NormalizedNoteLink.normalize("http://EXAMPLE.com//").urlKey, "http://example.com/")
        XCTAssertEqual(try NormalizedNoteLink.normalize("HTTPS://Example.com/A%2fb/?Q=%2F#Top").urlKey, "https://example.com/A%2fb?Q=%2F#Top")
        let distinct = try ["https://example.com", "http://example.com", "https://example.com?q=a", "https://example.com?q=A", "https://example.com#one", "https://example.com#One"].map { try NormalizedNoteLink.normalize($0).urlKey }
        XCTAssertEqual(Set(distinct).count, distinct.count)
    }
    func testUnicodeURLsKeepAcceptedTextAndRawCanonicalKey() throws {
        for (input, expectedURL, expectedKey) in [
            (" HTTPS://Ru.Wikipedia.org/wiki/Заглавная_страница/ ", "HTTPS://Ru.Wikipedia.org/wiki/Заглавная_страница/", "https://ru.wikipedia.org/wiki/Заглавная_страница"),
            ("https://ПРИМЕР.РФ/Путь/?Вопрос=Да#Раздел", "https://ПРИМЕР.РФ/Путь/?Вопрос=Да#Раздел", "https://пример.рф/Путь?Вопрос=Да#Раздел"),
            ("пример.рф/😀?q=👩🏽‍💻#🚀", "https://пример.рф/😀?q=👩🏽‍💻#🚀", "https://пример.рф/😀?q=👩🏽‍💻#🚀"),
            ("https://example.com/😀/%2f/?q=%2F#Я", "https://example.com/😀/%2f/?q=%2F#Я", "https://example.com/😀/%2f?q=%2F#Я")
        ] {
            do {
                let normalized = try NormalizedNoteLink.normalize(input)
                XCTAssertEqual(normalized.url, expectedURL)
                XCTAssertEqual(normalized.urlKey, expectedKey)
                XCTAssertEqual(try NormalizedNoteLink.normalize(normalized.url), normalized)
            } catch { XCTFail("Valid Unicode URL rejected: \(input): \(error)") }
        }
        for input in ["https://пример.рф/a b", "https://пример.рф/я\nб", "https://user:pass@пример.рф/путь", "https://пример.рф/%", "https://пример.рф/%2", "https://пример.рф/%GG", "https://пример.рф/я%ZZ", "https://пример.рф/я\u{0001}", "https://пример.рф/я\u{0080}"] {
            XCTAssertThrowsError(try NormalizedNoteLink.normalize(input)) { XCTAssertEqual($0.localizedDescription, "Enter a valid link", input) }
        }
        for input in ["javascript:я", "file:///путь", "mailto:я@пример.рф", "custom:я@пример.рф"] {
            XCTAssertThrowsError(try NormalizedNoteLink.normalize(input)) { XCTAssertEqual($0.localizedDescription, "Only http and https links can be added", input) }
        }
    }
    func testNormalizationRejectsUnsupportedSchemesAndInvalidAddressesWithExactReasons() throws {
        for url in ["javascript:alert(1)", "file:///tmp/a", "mailto:user@example.com", "custom:user@example.com", "CUSTOM:user@example.com", "ftp://example.com", "git+ssh://example.com"] {
            XCTAssertThrowsError(try NormalizedNoteLink.normalize(url)) { XCTAssertEqual($0.localizedDescription, "Only http and https links can be added", url) }
        }
        for url in ["", " \n", "https://", "https:///path", "http:example.com", "https://user@example.com", "https://user:pass@example.com", "https://example.com/a b", "https://example.com/a\nb", "https://example.com:99999", "https://example.com/%ZZ"] {
            XCTAssertThrowsError(try NormalizedNoteLink.normalize(url)) { XCTAssertEqual($0.localizedDescription, "Enter a valid link", url) }
        }
        let maximum = "https://example.com/" + String(repeating: "a", count: 2048 - "https://example.com/".count)
        XCTAssertEqual(try NormalizedNoteLink.normalize(maximum, title: String(repeating: "я", count: 200)).url.count, 2048)
        XCTAssertThrowsError(try NormalizedNoteLink.normalize(maximum + "a")) { XCTAssertEqual($0 as? NoteLinkError, .urlTooLong) }
        XCTAssertThrowsError(try NormalizedNoteLink.normalize("example.com", title: String(repeating: "a", count: 201))) { XCTAssertEqual($0 as? NoteLinkError, .titleTooLong) }
        XCTAssertThrowsError(try NormalizedNoteLink.normalize("example.com", title: "a\nb")) { XCTAssertEqual($0 as? NoteLinkError, .titleNotOneLine) }
    }
    func testAddIsIdempotentPreservesTitleAndCreatesStrictlyIncreasingTimes() async throws {
        let db = try MeetDatabase(url: nil), card = try note(db)
        let first = try await db.addLink(meeting: card.id.uuidString, url: "https://github.com/repo", title: "First")
        let duplicate = try await db.addLink(meeting: "LINKS", url: " HTTPS://GitHub.com/repo/ ", title: "Ignored")
        XCTAssertTrue(first.created); XCTAssertFalse(duplicate.created); XCTAssertEqual(first.link, duplicate.link)
        // Exercise a clock behind the latest stored value, including a millisecond boundary.
        try await db.writer.write { try $0.execute(sql: "UPDATE noteLinks SET createdAt = '2099-01-01T00:00:00.999Z'") }
        var last = "2099-01-01T00:00:00.999Z"
        for index in 0..<15 {
            let next = try await db.addLink(meeting: card.id.uuidString, url: "https://example.com/\(index)")
            XCTAssertGreaterThan(next.link.createdAt, last); last = next.link.createdAt
        }
        let links = try db.links(for: card.id)
        XCTAssertEqual(links.count, 16); XCTAssertEqual(links.first?.id, first.link.id)
        try await db.writer.write { database in
            XCTAssertThrowsError(try database.execute(sql: "INSERT INTO noteLinks SELECT ?, cardID, url, urlKey, title, createdAt FROM noteLinks LIMIT 1", arguments: [UUID().uuidString])) { error in
                XCTAssertEqual((error as? DatabaseError)?.extendedResultCode, .SQLITE_CONSTRAINT_UNIQUE)
            }
        }
    }
    func testUpdateDuplicateAndUnknownDeleteDoNotModifyRowsOrCreateMissingMeetings() async throws {
        let db = try MeetDatabase(url: nil), card = try note(db)
        let a = try await db.addLink(meeting: card.id.uuidString, url: "example.com/a", title: "Original").link
        let b = try await db.addLink(meeting: card.id.uuidString, url: "example.com/b").link
        do { _ = try await db.updateLink(id: a.id, url: b.url, title: "Bad"); XCTFail("Expected duplicate") }
        catch { XCTAssertEqual(error as? NoteLinkError, .exists(b.id)) }
        XCTAssertEqual(try db.links(for: card.id), [a, b])
        let edited = try await db.updateLink(id: a.id, title: "Renamed")
        XCTAssertFalse(edited.created); XCTAssertEqual(edited.link.url, a.url); XCTAssertEqual(edited.link.createdAt, a.createdAt)
        let reset = try await db.updateLink(id: a.id, url: "https://example.com/new/", title: "")
        XCTAssertEqual(reset.link.title, ""); XCTAssertEqual(reset.link.url, "https://example.com/new/")
        try await db.deleteLink(id: a.id)
        for operation in ["update", "delete"] {
            do {
                if operation == "delete" { try await db.deleteLink(id: a.id) }
                else { _ = try await db.updateLink(id: a.id, title: "Missing") }
                XCTFail("Unknown id must fail")
            } catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "link_not_found") }
        }
        do { _ = try await db.addLink(meeting: UUID().uuidString, url: "example.com"); XCTFail("Must not create meeting") } catch MeetReadError.notFound { }
        do { _ = try await db.addLink(meeting: card.id.uuidString, url: "javascript:alert(1)"); XCTFail("Must reject invalid link") } catch { }
        XCTAssertEqual(try db.links(for: card.id), [b])
    }
    func testAllIdentityChangesMergeDuplicatesAndPreserveIDsTimesAndRowidOrder() async throws {
        for path in ["link", "attach", "import", "reconcile"] {
            let db = try MeetDatabase(url: nil), recording = try note(db, path)
            let event = meetingEvent(path, recording.date)
            try AgentSummaryTests().seed(db, event: event)
            let target = try await db.addLink(meeting: recording.id.uuidString, url: "example.com/duplicate", title: "Target").link
            let duplicate = try await db.addLink(meeting: event.meetingID.uuidString, url: "HTTPS://EXAMPLE.COM/duplicate/", title: "Source").link
            let source = try await db.addLink(meeting: event.meetingID.uuidString, url: "example.com/source").link
            let time = "2026-11-14T00:00:00.000Z"
            try await db.writer.write { try $0.execute(sql: "UPDATE noteLinks SET createdAt = ?", arguments: [time]) }
            let reconciler = MeetingReconciler(source: MeetingTestSource([event]), database: db)
            switch path {
            case "link": try await db.link(noteID: recording.id, to: event)
            case "attach": try await db.attach(noteID: recording.id, to: event.meetingID)
            case "import": try await reconciler.linkImported(noteID: recording.id, start: recording.date, timeZone: .gmt, disabledIDs: [])
            default: _ = try await reconciler.reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: []))
            }
            let merged = try db.links(for: recording.id)
            XCTAssertEqual(merged.map(\.id), [target.id, source.id], path)
            XCTAssertEqual(merged.map(\.createdAt), [time, time]); XCTAssertEqual(merged.map(\.title), ["Target", ""])
            XCTAssertTrue(try db.links(for: event.meetingID).isEmpty)
            // Calendar aliases resolve in the same transaction after a move.
            let after = try await db.addLink(meeting: event.meetingID.uuidString, url: "example.com/after").link
            XCTAssertEqual(after.cardID, recording.id)
            let updated = try await db.updateLink(id: source.id, title: "Moved")
            XCTAssertEqual(updated.link.cardID, recording.id)
            do { try await db.deleteLink(id: duplicate.id); XCTFail("Merged duplicate must disappear") } catch NoteLinkError.notFound { }
            try await db.delete(recording)
            XCTAssertTrue(try db.links(for: recording.id).isEmpty)
        }
    }
    func testReconcileKeepsCalendarOnlyLinksAndEraseAllClearsEveryCard() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("kept", now.addingTimeInterval(-7 * 86400)), empty = meetingEvent("empty", now.addingTimeInterval(-7 * 86400))
        for event in [event, empty] { try AgentSummaryTests().seed(db, event: event) }
        let link = try await db.addLink(meeting: event.meetingID.uuidString, url: "example.com").link
        _ = try await MeetingReconciler(source: MeetingTestSource(), database: db).reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86400), lastReconcile: nil, startup: true, disabledIDs: []))
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [event.meetingID])
        XCTAssertEqual(try db.links(for: event.meetingID), [link])
        let recording = try note(db)
        _ = try await db.addLink(meeting: recording.id.uuidString, url: "example.com/other")
        try await db.deleteLocalData()
        let count = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteLinks") }
        XCTAssertEqual(count, 0)
    }
    func testFailedMoveAndEraseRollBackLinksWithTheirCard() async throws {
        let db = try MeetDatabase(url: nil), recording = try note(db)
        let event = meetingEvent("rollback", recording.date)
        try AgentSummaryTests().seed(db, event: event)
        let link = try await db.addLink(meeting: event.meetingID.uuidString, url: "example.com").link
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_move BEFORE UPDATE ON noteLinks BEGIN SELECT RAISE(ABORT, 'refused'); END") }
        do { try await db.attach(noteID: recording.id, to: event.meetingID); XCTFail("Expected rollback") } catch { }
        XCTAssertEqual(try db.links(for: event.meetingID), [link]); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_move") }
        try await db.attach(noteID: recording.id, to: event.meetingID)
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_erase BEFORE DELETE ON noteLinks BEGIN SELECT RAISE(ABORT, 'refused'); END") }
        do { try await db.delete(recording); XCTFail("Expected rollback") } catch { }
        XCTAssertNotNil(try db.note(recording.id)); XCTAssertEqual(try db.links(for: recording.id).map(\.id), [link.id])
        do { try await db.deleteLocalData(); XCTFail("Expected rollback") } catch { }
        XCTAssertEqual(try db.links(for: recording.id).map(\.id), [link.id])
    }
}
