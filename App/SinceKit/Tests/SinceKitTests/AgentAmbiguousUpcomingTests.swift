import XCTest
import GRDB
@testable import MeetKit

@MainActor final class AgentAmbiguousUpcomingTests: XCTestCase {
    func testUnrenamedCandidatesKeepTheirSourceTitlesAndManualTitleStillWins() async throws {
        let now = calendarDate("2026-11-11T12:00:00Z")
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("candidate-own-title", now.addingTimeInterval(-1800), title: "Shared calendar title")
        let first = try XCTUnwrap(db.save(recording: PlaudRecording(id: "source-first", name: "Morning discussion", start: event.start, duration: 600), transcript: "First text"))
        let second = try XCTUnwrap(db.save(recording: PlaudRecording(id: "source-second", name: "Follow-up recording", start: event.start.addingTimeInterval(600), duration: 600), transcript: "Second text"))
        try await db.link(noteID: first.id, to: event)
        try await db.link(noteID: second.id, to: event)
        let calendars = CalendarModel(source: MeetingTestSource([event]), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        for renamed in [false, true] {
            if renamed { try db.rename(first.id, to: "Owner title") }
            let response = try await service.respond(["operation": "upcoming"])
            let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row["id"] as? String, event.meetingID.uuidString)
            XCTAssertEqual(row["title"] as? String, "Shared calendar title")
            XCTAssertEqual(row["ambiguous"] as? Bool, true)
            let candidates = try XCTUnwrap(row["candidates"] as? [[String: Any]])
            XCTAssertEqual(Set(candidates.compactMap { $0["id"] as? String }), [first.id.uuidString, second.id.uuidString])
            XCTAssertEqual(candidates.first { $0["id"] as? String == first.id.uuidString }?["title"] as? String, renamed ? "Owner title" : "Morning discussion")
            XCTAssertEqual(candidates.first { $0["id"] as? String == second.id.uuidString }?["title"] as? String, "Follow-up recording")
            XCTAssertTrue(candidates.allSatisfy { $0["hasSummary"] as? Bool == false && $0["writtenAt"] == nil && $0["hasTranscript"] as? Bool == true })
        }
    }

    func testAmbiguousUpcomingKeepsCalendarRowAndCandidatesWithoutBreakingOtherEventsOrAllowingCalendarWrites() async throws {
        let now = calendarDate("2026-11-11T12:00:00Z")
        let db = try MeetDatabase(url: nil)
        let shared = meetingEvent("two-recordings", now.addingTimeInterval(-1800), title: "Shared meeting")
        let normal = meetingEvent("one-recording", now.addingTimeInterval(3600))
        let absent = meetingEvent("not-in-database", now.addingTimeInterval(7200))
        let first = try XCTUnwrap(db.save(recording: PlaudRecording(id: "candidate-first", name: "First", start: shared.start, duration: 600), transcript: "First transcript"))
        let second = try XCTUnwrap(db.save(recording: PlaudRecording(id: "candidate-second", name: "Second", start: shared.start.addingTimeInterval(600), duration: 600), transcript: nil))
        let other = try XCTUnwrap(db.save(recording: PlaudRecording(id: "candidate-other", name: "Other", start: normal.start, duration: 600), transcript: "Other transcript"))
        try await db.link(noteID: first.id, to: shared)
        try await db.link(noteID: second.id, to: shared)
        try await db.link(noteID: other.id, to: normal)
        try db.rename(first.id, to: "First recording")
        try db.rename(second.id, to: "Second recording")
        let firstSummary = try await db.setSummary(id: first.id, markdown: "First summary")
        _ = try await db.setSummary(id: other.id, markdown: "Other summary")
        let trace = AmbiguousSummaryReadTrace()
        try await db.writer.write { database in
            database.trace { if case .statement(let statement) = $0 { trace.record(statement.sql, expanded: statement.expandedSQL) } }
        }
        let calendars = CalendarModel(source: MeetingTestSource([shared, normal, absent]), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let response = try await service.respond(["operation": "upcoming"])
        let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [shared.meetingID.uuidString, other.id.uuidString, absent.meetingID.uuidString])
        let ambiguous = rows[0]
        XCTAssertEqual(ambiguous["ambiguous"] as? Bool, true)
        XCTAssertEqual(ambiguous["title"] as? String, shared.title)
        XCTAssertNil(ambiguous["summary"], "No recording may be picked as the calendar card's Summary")
        let candidates = try XCTUnwrap(ambiguous["candidates"] as? [[String: Any]])
        XCTAssertEqual(Set(candidates.compactMap { $0["id"] as? String }), [first.id.uuidString, second.id.uuidString])
        let a = try XCTUnwrap(candidates.first { $0["id"] as? String == first.id.uuidString })
        let b = try XCTUnwrap(candidates.first { $0["id"] as? String == second.id.uuidString })
        XCTAssertEqual(a["title"] as? String, "First recording")
        XCTAssertEqual(a["hasSummary"] as? Bool, true)
        XCTAssertEqual(a["writtenAt"] as? String, firstSummary.writtenAt)
        XCTAssertEqual(a["hasTranscript"] as? Bool, true)
        XCTAssertEqual(b["title"] as? String, "Second recording")
        XCTAssertEqual(b["hasSummary"] as? Bool, false)
        XCTAssertNil(b["writtenAt"])
        XCTAssertEqual(b["hasTranscript"] as? Bool, false)
        XCTAssertTrue(candidates.allSatisfy { $0["summary"] == nil && $0["body"] == nil })
        XCTAssertNil(rows[1]["ambiguous"])
        XCTAssertEqual(rows[1]["summary"] as? String, "Other summary")
        XCTAssertNil(rows[2]["ambiguous"])
        XCTAssertNil(rows[2]["candidates"])
        XCTAssertEqual(rows[2]["hasSummary"] as? Bool, false)
        XCTAssertFalse(try db.meetingSnapshot().meetings.contains { $0.id == absent.meetingID })
        let metadataReads = trace.reads.filter { $0.sql.hasPrefix("SELECT id, writtenAt FROM noteSummaries") }
        XCTAssertEqual(metadataReads.count, 1)
        let metadata = try XCTUnwrap(metadataReads.first)
        for id in [first.id, second.id] { XCTAssertTrue(metadata.expanded.contains(id.uuidString)) }
        XCTAssertEqual(metadata.sql.filter { $0 == "?" }.count, 2)
        let bodyReads = trace.reads.filter { $0.sql.hasPrefix("SELECT id, body, writtenAt FROM noteSummaries") }
        XCTAssertEqual(bodyReads.count, 1)
        XCTAssertTrue(bodyReads.allSatisfy { !$0.expanded.contains(first.id.uuidString) && !$0.expanded.contains(second.id.uuidString) })

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amb-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { try await service.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, now: { now }, timeZone: .gmt, socketDirectory: directory)
        func call(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
            try await Task.detached { try server.call(name, args) }.value
        }
        let page = try await call("list_meetings", ["when": "upcoming", "limit": 1, "fields": ["id", "ambiguous", "candidates"]])
        let projected = try XCTUnwrap((page["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(projected.keys), ["id", "ambiguous", "candidates"])
        let projectedCandidates = try XCTUnwrap(projected["candidates"] as? [[String: Any]])
        XCTAssertEqual(try MCPJSON.string(projectedCandidates), try MCPJSON.string(candidates))
        let cursor = try XCTUnwrap(page["cursor"] as? String)
        let rest = try await call("list_meetings", ["when": "upcoming", "limit": 2, "fields": ["id", "ambiguous", "candidates"], "cursor": cursor])
        XCTAssertEqual((rest["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [other.id.uuidString, absent.meetingID.uuidString])
        XCTAssertEqual(rest["hasNextPage"] as? Bool, false)
        let before = try db.summaries()
        do {
            _ = try await call("get_meeting", ["meeting": shared.meetingID.uuidString])
            XCTFail("Calendar id selected one of two linked recordings")
        } catch MeetReadError.ambiguous(let cards) {
            XCTAssertEqual(Set(cards.map(\.id)), [first.id, second.id])
        }
        do {
            _ = try await call("save_summary", ["meeting": shared.meetingID.uuidString, "content": "Must not be written"])
            XCTFail("Ambiguous calendar id allowed a Summary write")
        } catch let error as AgentChannelError {
            XCTAssertTrue(error.message.contains("meetings match"))
            for id in [first.id, second.id] { XCTAssertTrue(error.message.contains(id.uuidString)) }
        }
        XCTAssertEqual(try db.summaries(), before)
        let details = try await call("get_meeting", ["meeting": first.id.uuidString])
        XCTAssertEqual(details["summary"] as? String, firstSummary.body)
        XCTAssertEqual(details["writtenAt"] as? String, firstSummary.writtenAt)
        let saved = try await call("save_summary", ["meeting": second.id.uuidString, "content": "Second summary"])
        XCTAssertEqual(saved["id"] as? String, second.id.uuidString)
        let after = try await call("list_meetings", ["when": "upcoming"])
        let newCandidates = try XCTUnwrap(((after["meetings"] as? [[String: Any]])?.first?["candidates"]) as? [[String: Any]])
        XCTAssertTrue(newCandidates.allSatisfy { $0["hasSummary"] as? Bool == true })
        XCTAssertEqual(newCandidates.first { $0["id"] as? String == second.id.uuidString }?["writtenAt"] as? String, saved["writtenAt"] as? String)
    }
}

private final class AmbiguousSummaryReadTrace: @unchecked Sendable {
    struct Read { let sql: String; let expanded: String }
    private let lock = NSLock()
    private var statements: [Read] = []
    func record(_ sql: String, expanded: String) { lock.lock(); defer { lock.unlock() }; statements.append(Read(sql: sql, expanded: expanded)) }
    var reads: [Read] { lock.lock(); defer { lock.unlock() }; return statements.filter { $0.sql.hasPrefix("SELECT") && $0.sql.contains("FROM noteSummaries") } }
}
