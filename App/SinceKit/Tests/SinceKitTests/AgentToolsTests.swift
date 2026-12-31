import XCTest
import GRDB
@testable import MeetKit

@MainActor final class AgentToolsTests: XCTestCase {
    private let now = calendarDate("2026-11-11T12:00:00Z")
    private let zone = TimeZone.gmt
    private func server(_ db: MeetDatabase) -> MeetMCPServer { MeetMCPServer(database: db, now: { self.now }, timeZone: zone) }
    private func save(_ db: MeetDatabase, _ id: String, _ date: String, title: String = "Daily", text: String = "Встреча о хранилище") throws -> MeetNote {
        try XCTUnwrap(db.save(recording: syntheticRecord(id, date, title: title), transcript: text))
    }

    func testResolverCaseInsensitiveIDsCalendarAliasExactTitleAndDateAmbiguity() async throws {
        let db = try MeetDatabase(url: nil)
        let a = try save(db, "a", "2026-11-09T08:00:00")
        let b = try save(db, "b", "2026-11-10T08:00:00")
        let event = meetingEvent("alias", a.date, title: "Linked meeting")
        try await db.link(noteID: a.id, to: event)
        var resolver = try MeetingCardResolver(snapshot: db.meetingSnapshot())
        XCTAssertEqual(try resolver.resolve(a.id.uuidString.lowercased()).id, a.id)
        XCTAssertEqual(try resolver.resolve(event.meetingID.uuidString.lowercased()).id, a.id)
        XCTAssertEqual(try resolver.resolve("linked MEETING").id, a.id)
        try db.rename(a.id, to: "Daily")
        resolver = try MeetingCardResolver(snapshot: db.meetingSnapshot())
        XCTAssertThrowsError(try resolver.resolve("daily")) {
            let message = $0.localizedDescription
            for text in [a.id.uuidString, b.id.uuidString, "2026-11-09", "2026-11-10", "Daily", "meetings match"] { XCTAssertTrue(message.contains(text), message) }
        }
        XCTAssertEqual(try resolver.resolve("DAILY", date: "2026-11-10", timeZone: zone).id, b.id)
        XCTAssertThrowsError(try resolver.resolve("Dail"))
        XCTAssertThrowsError(try resolver.resolve("daily", date: "2026-02-30", timeZone: zone))
        // A calendar-only card resolves by meetings.id; it is excluded from list in T1.
        let empty = meetingEvent("empty", now.addingTimeInterval(-1000), title: "Empty")
        try await db.writer.write { try $0.execute(sql: "INSERT INTO meetings(id,title,start,end) VALUES (?, 'Empty', ?, ?)", arguments: [empty.meetingID.uuidString, MeetDatabase.timestamp(empty.start), MeetDatabase.timestamp(empty.end)]) }
        resolver = try MeetingCardResolver(snapshot: db.meetingSnapshot())
        XCTAssertEqual(try resolver.resolve(empty.meetingID.uuidString.lowercased()).id, empty.meetingID)
        let rows = try XCTUnwrap(server(db).call("list_meetings", [:])["meetings"] as? [[String: Any]])
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? String }), [a.id.uuidString, b.id.uuidString])
    }

    func testListPrefixSnippetPeriodFieldsAndLinkedCalendarTitleCombination() async throws {
        let db = try MeetDatabase(url: nil)
        let a = try save(db, "a", "2026-11-09T08:00:00", title: "Plaud", text: "Мы обсудили встречи про storage и тарифы.")
        _ = try save(db, "b", "2026-11-10T08:00:00", text: "встреча завтра")
        _ = try save(db, "old", "2026-10-01T08:00:00", text: "встречи")
        _ = try save(db, "future", "2026-12-01T08:00:00", text: "встречи")
        let event = meetingEvent("calendar", a.date, title: "Планирование хранилища")
        try await db.link(noteID: a.id, to: event)
        let s = server(db)
        let result = try s.call("list_meetings", ["query": "встреч*", "from": "-P7D", "to": "2026-11-10"])
        let rows = try XCTUnwrap(result["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { ($0["snippet"] as? String)?.contains("встреч") == true })
        XCTAssertEqual(rows.first { $0["id"] as? String == a.id.uuidString }?["title"] as? String, event.title)
        for query in ["хранил*", "хранил storage"] {
            let matched = try XCTUnwrap(s.call("list_meetings", ["query": query])["meetings"] as? [[String: Any]])
            XCTAssertEqual(matched.compactMap { $0["id"] as? String }, [a.id.uuidString])
            XCTAssertFalse((matched[0]["snippet"] as? String ?? "").isEmpty)
        }
        let fields = try XCTUnwrap(s.call("list_meetings", ["fields": ["id", "title"]])["meetings"] as? [[String: Any]])
        XCTAssertTrue(fields.allSatisfy { Set($0.keys) == ["id", "title"] })
        for args: [String: Any] in [["when": "upcoming"], ["limit": 101], ["limit": 0], ["limit": true], ["limit": 1.5], ["fields": ["transcript"]], ["from": "bad"], ["from": "2026-11-10", "to": "2026-11-09"], ["cursor": "bad"], ["query": 1]] {
            XCTAssertThrowsError(try s.call("list_meetings", args), "\(args)")
        }
    }

    func testCursorPagesHaveNoOmissionsOrDuplicatesAndFreezeRelativeBounds() throws {
        let db = try MeetDatabase(url: nil)
        var expected = Set<String>()
        for i in 0..<45 { expected.insert(try save(db, "page-\(i)", i % 2 == 0 ? "2026-11-09T08:00:00" : "2026-11-10T08:00:00").id.uuidString) }
        var clock = now
        let s = MeetMCPServer(database: db, now: { clock }, timeZone: zone)
        var cursor: String?, seen: [String] = []
        repeat {
            var args: [String: Any] = ["query": "встреч", "from": "-P7D", "limit": 7]
            if let cursor { args["cursor"] = cursor }
            let result = try s.call("list_meetings", args)
            let rows = try XCTUnwrap(result["meetings"] as? [[String: Any]])
            seen += rows.compactMap { $0["id"] as? String }
            XCTAssertEqual(rows.count, cursor == nil ? 7 : min(7, 45 - seen.count + rows.count))
            cursor = result["cursor"] as? String
            XCTAssertEqual(result["hasNextPage"] as? Bool, cursor != nil)
            clock = now.addingTimeInterval(10 * 86400)
        } while cursor != nil
        XCTAssertEqual(seen.count, expected.count)
        XCTAssertEqual(Set(seen), expected)
    }

    func testGetMeetingReportsStoredCalendarNamesDurationStatusWithoutTranscript() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try save(db, "meta", "2026-11-09T08:00:00")
        let event = meetingEvent("meta-calendar", note.date, title: "Calendar title")
        try await db.link(noteID: note.id, to: event)
        let s = server(db)
        let result = try s.call("get_meeting", ["meeting": event.meetingID.uuidString.lowercased()])
        XCTAssertEqual(result["id"] as? String, note.id.uuidString)
        XCTAssertEqual(result["title"] as? String, event.title)
        XCTAssertEqual(result["attendees"] as? [String], ["Ellen Parker", "Robin"])
        XCTAssertEqual(result["calendar"] as? String, event.calendarTitle)
        XCTAssertEqual(result["durationSeconds"] as? Int, note.durationSeconds)
        XCTAssertEqual(result["transcriptStatus"] as? String, "ready")
        for field in ["transcript", "notes", "summary"] { XCTAssertNil(result[field]) }
        let fields = try s.call("get_meeting", ["meeting": note.id.uuidString, "fields": ["id"]])
        XCTAssertEqual(Set(fields.keys), ["id"])
    }

    func testCursorKeepsRemainingRowsWhenAppDeletesNotesBetweenPages() async throws {
        let db = try MeetDatabase(url: nil)
        var notes: [MeetNote] = []
        for hour in 0..<9 {
            notes.append(try save(db, "delete-page-\(hour)", String(format: "2026-11-10T%02d:00:00", hour)))
        }
        let ordered = notes.sorted { $0.date > $1.date }
        let trace = AgentSnapshotReadTrace()
        try await db.writer.write { database in
            database.trace { if case .statement(let statement) = $0 { trace.record(statement.sql) } }
        }
        let s = server(db)
        var cursor: String?, seen: [String] = [], pageNumber = 0
        repeat {
            var args: [String: Any] = ["limit": 3]
            if let cursor { args["cursor"] = cursor }
            let readsBefore = trace.count
            let page = try s.call("list_meetings", args)
            XCTAssertEqual(trace.count - readsBefore, 1, "Each page must use only the snapshot that produced its cursor")
            let rows = try XCTUnwrap(page["meetings"] as? [[String: Any]])
            let ids = rows.compactMap { $0["id"] as? String }
            XCTAssertEqual(ids.count, pageNumber < 2 ? 3 : 2)
            seen += ids
            cursor = page["cursor"] as? String
            XCTAssertEqual(page["hasNextPage"] as? Bool, cursor != nil)
            if pageNumber == 0 {
                XCTAssertEqual(ids, ordered.prefix(3).map { $0.id.uuidString })
                // Delete the already-returned anchor and a not-yet-returned row via the app API.
                try await db.delete(ordered[2])
                try await db.delete(ordered[5])
            }
            pageNumber += 1
        } while cursor != nil && pageNumber < 5
        XCTAssertEqual(pageNumber, 3)
        XCTAssertEqual(seen, ordered.filter { $0.id != ordered[5].id }.map { $0.id.uuidString })
        XCTAssertEqual(Set(seen).count, seen.count)
    }

    func testCachedTranscriptRemainsAvailableAfterSyncWithoutTranscriptPayload() throws {
        let db = try MeetDatabase(url: nil)
        let record = try syntheticRecord("cached-transcript", "2026-11-09T08:00:00")
        let original = try XCTUnwrap(db.save(recording: record, transcript: "Сохранённый транскрипт"))
        let s = server(db)
        for payload in [nil, ""] as [String?] {
            let cached = try XCTUnwrap(db.save(recording: record, transcript: payload))
            XCTAssertEqual(cached.transcriptStatus, .processing)
            XCTAssertEqual(cached.transcript, original.transcript)
            let rows = try XCTUnwrap(s.call("list_meetings", [:])["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.first { $0["id"] as? String == original.id.uuidString }?["hasTranscript"] as? Bool, true)
            let details = try s.call("get_meeting", ["meeting": original.id.uuidString])
            XCTAssertEqual(details["hasTranscript"] as? Bool, true)
            XCTAssertEqual(details["transcriptStatus"] as? String, "processing") // Raw sync state, not text availability.
            XCTAssertEqual(try s.call("get_transcript", ["meeting": original.id.uuidString])["text"] as? String, original.transcript)
        }
        let pending = try XCTUnwrap(db.save(recording: syntheticRecord("pending-transcript", "2026-11-09T09:00:00"), transcript: nil))
        XCTAssertEqual(try s.call("get_meeting", ["meeting": pending.id.uuidString])["hasTranscript"] as? Bool, false)
        XCTAssertEqual(try s.call("get_transcript", ["meeting": pending.id.uuidString])["text"] as? String, "")
    }

    func testDateOnlyUsesLocalDayWhileZoneLessTimestampsAreUTC() throws {
        let db = try MeetDatabase(url: nil)
        let previousUTCDate = try save(db, "local-day", "2026-11-09T23:30:00")
        let localMorning = try save(db, "local-morning", "2026-11-10T02:30:00")
        let utcMorning = try save(db, "utc-morning", "2026-11-10T10:30:00")
        let s = MeetMCPServer(database: db, now: { self.now }, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
        func ids(_ from: String, _ to: String) throws -> Set<String> {
            let rows = try XCTUnwrap(s.call("list_meetings", ["from": from, "to": to])["meetings"] as? [[String: Any]])
            return Set(rows.compactMap { $0["id"] as? String })
        }
        XCTAssertEqual(try ids("2026-11-10", "2026-11-10"), [previousUTCDate.id.uuidString, localMorning.id.uuidString, utcMorning.id.uuidString])
        XCTAssertEqual(try ids("2026-11-10T09:00:00", "2026-11-10T11:00:00"), [utcMorning.id.uuidString])
        XCTAssertEqual(try ids("2026-11-10T09:00:00+08:00", "2026-11-10T11:00:00+08:00"), [localMorning.id.uuidString])
    }

    func testStoredCalendarDetailsAreReadableButTranscriptsStillRequireRecording() throws {
        let db = try MeetDatabase(url: nil)
        for start in [now.addingTimeInterval(-3600), now.addingTimeInterval(86400)] {
            let id = UUID()
            try db.writer.write { try $0.execute(sql: "INSERT INTO meetings(id,title,start,end) VALUES (?, 'Calendar only', ?, ?)", arguments: [id.uuidString, MeetDatabase.timestamp(start), MeetDatabase.timestamp(start.addingTimeInterval(1800))]) }
            // The shared identity resolver retains calendar-only ids for the editor and T2/T3.
            XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(id.uuidString).id, id)
            XCTAssertEqual(try server(db).call("get_meeting", ["meeting": id.uuidString])["id"] as? String, id.uuidString)
            // A meeting get_meeting knows has an empty transcript, not meeting_not_found.
            XCTAssertEqual(try server(db).call("get_transcript", ["meeting": id.uuidString])["text"] as? String, "")
        }
        XCTAssertTrue(try XCTUnwrap(server(db).call("list_meetings", [:])["meetings"] as? [[String: Any]]).isEmpty)
        // get_meeting resolves all stored cards; transcript title matching remains recording-only.
        let recording = try save(db, "same-calendar-title", "2026-11-09T08:00:00", title: "Calendar only")
        XCTAssertThrowsError(try server(db).call("get_meeting", ["meeting": "Calendar only"])) { XCTAssertTrue($0.localizedDescription.contains("meetings match")) }
        XCTAssertEqual(try server(db).call("get_transcript", ["meeting": "Calendar only"])["text"] as? String, recording.transcript)
    }

    func testTranscriptBoundariesAndWholeWireResponseBudgetAndLosslessReassembly() throws {
        let db = try MeetDatabase(url: nil)
        let s = server(db)
        let texts = [
            "**Иэн** · 00:00\n" + String(repeating: "а", count: 12_000) + "\n**Оливия** · 00:15\n" + String(repeating: "б", count: 12_000),
            "**Иэн** · 00:00\n" + String(repeating: "длинная строка\n", count: 4_000),
            String(repeating: "я", count: 60_001),
            String(repeating: "я", count: 20_000),
            String(repeating: "👩🏽‍💻е\u{301}", count: 6_000),
            String(repeating: "\"\\\n\t\u{0001}", count: 6_000),
            ""
        ]
        for (index, text) in texts.enumerated() {
            let note = try save(db, "transcript-\(index)", "2026-11-09T08:00:00", text: text)
            var args: [String: Any] = ["meeting": note.id.uuidString]
            var reconstructed = "", expectedOffset = 0, pages = 0
            repeat {
                let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_transcript", "arguments": args]]
                let wire = try XCTUnwrap(s.handle(MCPJSON.string(request)))
                XCTAssertLessThanOrEqual(wire.unicodeScalars.count, 22_000)
                let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
                let result = try XCTUnwrap(envelope["result"] as? [String: Any])
                XCTAssertNil(result["isError"])
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let raw = try XCTUnwrap(content.first?["text"] as? String)
                let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                let part = try XCTUnwrap(page["text"] as? String)
                XCTAssertLessThanOrEqual(part.unicodeScalars.count, 20_000)
                XCTAssertEqual(page["offset"] as? Int, expectedOffset)
                XCTAssertEqual(page["totalChars"] as? Int, text.unicodeScalars.count)
                if page["nextCursor"] != nil { XCTAssertGreaterThan(part.unicodeScalars.count, 0) }
                if index == 0, pages == 0 { XCTAssertEqual(part, "**Иэн** · 00:00\n" + String(repeating: "а", count: 12_000) + "\n") }
                reconstructed += part; expectedOffset += part.unicodeScalars.count; pages += 1
                args["cursor"] = page["nextCursor"]
            } while args["cursor"] != nil && pages < 30
            XCTAssertEqual(reconstructed, text)
        }
        XCTAssertThrowsError(try s.call("get_transcript", ["meeting": "absent", "cursor": "0"]))
    }
}

private final class AgentSnapshotReadTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    func record(_ sql: String) {
        guard sql.contains("FROM meetings") else { return }
        lock.lock(); defer { lock.unlock() }; reads += 1
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}
