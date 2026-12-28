import XCTest
import GRDB
import Darwin
@testable import MeetKit

@MainActor final class AgentUpcomingTests: XCTestCase {
    let now = calendarDate("2026-11-11T12:00:00Z")
    func testLiveCalendarWindowFiltersNamesAndSummaryWithoutRequiringDatabaseRows() async throws {
        let db = try MeetDatabase(url: nil)
        let ongoing = meetingEvent("ongoing", now.addingTimeInterval(-1800), title: "Встреча хранилища")
        let soon = meetingEvent("soon", now.addingTimeInterval(2 * 86400), title: "Встреча команды")
        let distant = meetingEvent("distant", now.addingTimeInterval(29 * 86400))
        let source = MeetingTestSource([ongoing, soon, distant,
            meetingEvent("ended", now.addingTimeInterval(-7200)),
            meetingEvent("week-two", now.addingTimeInterval(8 * 86400)),
            meetingEvent("disabled", now.addingTimeInterval(86400), calendar: "b"),
            meetingEvent("all-day", now, allDay: true), meetingEvent("declined", now, declined: true)])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let preferences = CalendarPreferences(defaults: defaults)
        preferences.disabledIDs = ["b"]
        let calendars = CalendarModel(source: source, preferences: preferences, clock: FakeCalendarClock(now))
        let recording = try XCTUnwrap(db.save(recording: PlaudRecording(id: "ongoing-record", name: "Plaud", start: ongoing.start, duration: 3600), transcript: "Transcript"))
        try await db.link(noteID: recording.id, to: ongoing)
        _ = try await db.setSummary(id: recording.id, markdown: "Live summary")
        let service = AgentMeetingService(database: db, calendars: calendars)
        for invalid: [String: Any] in [["protocol": 999, "migration": MeetDatabase.latestMigration], ["protocol": AgentChannel.version, "migration": "future"], ["protocol": true, "migration": MeetDatabase.latestMigration]] {
            do { _ = try await service.respond(invalid.merging(["operation": "set_summary", "meeting": recording.id.uuidString, "content": "Must not change"]) { a, _ in a }); XCTFail("Mismatched writer accepted") } catch {}
            XCTAssertEqual(try db.summary(recording.id)?.body, "Live summary")
        }
        let response = try await service.respond(["operation": "upcoming"])
        let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [recording.id.uuidString, soon.meetingID.uuidString])
        XCTAssertEqual(rows[0]["summary"] as? String, "Live summary")
        XCTAssertEqual(rows[0]["attendees"] as? [String], ["Ellen Parker", "Robin"])
        for key in ["title", "date", "end", "calendar", "durationSeconds", "hasSummary", "hasTranscript", "writtenAt"] { XCTAssertNotNil(rows[0][key], key) }
        XCTAssertNil(rows[1]["summary"])
        XCTAssertFalse(try db.meetingSnapshot().meetings.contains { $0.id == soon.meetingID })
        let reads = await source.reads
        XCTAssertEqual(reads.first?.0, DateInterval(start: now, duration: 7 * 86400))
        XCTAssertEqual(reads.first?.1, ["a"])
        let all = try await service.respond(["operation": "upcoming", "days": 30])
        XCTAssertTrue(try XCTUnwrap(all["meetings"] as? [[String: Any]]).contains { $0["id"] as? String == distant.meetingID.uuidString })
        for invalid: [String: Any] in [["days": 31], ["days": 0], ["days": true], ["days": 1.5], ["to": MeetDatabase.timestamp(now.addingTimeInterval(31 * 86400))]] {
            do { _ = try await service.respond(invalid.merging(["operation": "upcoming"]) { a, _ in a }); XCTFail("Accepted \(invalid)") } catch {}
        }
        _ = try await service.respond(["operation": "upcoming", "days": 1])
        await source.setAccess(.denied)
        do { _ = try await service.respond(["operation": "upcoming"]); XCTFail("Denied calendar read") } catch {}
    }

    func testUpcomingCursorsSurviveCompletionAndManyConcurrentLists() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try MeetDatabase(url: nil)
        let source = MeetingTestSource([meetingEvent("first", now), meetingEvent("second", now.addingTimeInterval(3600))])
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { try await service.respond($0) }
        defer { socket.stop() }
        let s = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)
        func call(_ cursor: String? = nil) async throws -> [String: Any] {
            var args: [String: Any] = ["when": "upcoming", "limit": 1]
            if let cursor { args["cursor"] = cursor }
            let arguments = args
            return try await Task.detached { try s.call("list_meetings", arguments) }.value
        }
        func ids(_ result: [String: Any]) -> [String] { (result["meetings"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        let first = try await call()
        let completed = try XCTUnwrap(first["cursor"] as? String)
        let second = try await call(completed)
        // A cursor is a position, never an expiring handle: reusing it after the list
        // ended, or after more than eight other lists, asks Meet again and continues after that row.
        let reused = try await call(completed)
        XCTAssertEqual(ids(reused), ids(second))
        var cursors: [String] = []
        for _ in 0..<9 {
            let result = try await call()
            cursors.append(try XCTUnwrap(result["cursor"] as? String))
        }
        let oldest = try await call(cursors[0])
        XCTAssertEqual(ids(oldest), ids(second), "the oldest list continues after eviction")
        let latest = try await call(cursors[8])
        XCTAssertEqual(latest["hasNextPage"] as? Bool, false)
        do { _ = try await call("garbage"); XCTFail("Garbage cursor accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("cursor")) }
    }

    func testMCPUsesSocketForSaveAndUpcomingFreezesAppListAndFallsBackForMissingMeeting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("u-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try MeetDatabase(url: nil)
        let events = (0..<4).map { meetingEvent("future-\($0)", now.addingTimeInterval(Double($0 + 1) * 3600), title: "Встреча \($0)") }
        let source = MeetingTestSource(events)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { try await service.respond($0) }
        defer { socket.stop() }
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "write", name: "Stored", start: now.addingTimeInterval(-3600), duration: 60), transcript: "Read text"))
        let s = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)
        func call(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
            try await Task.detached { try s.call(name, args) }.value
        }
        let saved = try await call("save_summary", ["meeting": note.id.uuidString.lowercased(), "content": "First"])
        let replaced = try await call("save_summary", ["meeting": "Stored", "content": "Second"])
        XCTAssertNotEqual(saved["writtenAt"] as? String, replaced["writtenAt"] as? String)
        let details = try await call("get_meeting", ["meeting": note.id.uuidString])
        XCTAssertEqual(details["summary"] as? String, "Second")
        let first = try await call("list_meetings", ["when": "upcoming", "query": "встреч*", "limit": 2])
        let firstRows = try XCTUnwrap(first["meetings"] as? [[String: Any]])
        XCTAssertEqual(firstRows.compactMap { $0["id"] as? String }, events.prefix(2).map { $0.meetingID.uuidString })
        let cursor = try XCTUnwrap(first["cursor"] as? String)
        // A new calendar response cannot reorder or drop rows from the already assembled list.
        await source.update([events[0]])
        let second = try await call("list_meetings", ["when": "upcoming", "query": "встреч*", "limit": 2, "cursor": cursor])
        XCTAssertEqual((second["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, events.suffix(2).map { $0.meetingID.uuidString })
        XCTAssertEqual(second["hasNextPage"] as? Bool, false)
        XCTAssertNil(second["cursor"])
        let missing = try await call("get_meeting", ["meeting": events[0].meetingID.uuidString.lowercased()])
        let byTitle = try await call("get_meeting", ["meeting": events[0].title.lowercased(), "date": "2026-11-11"])
        XCTAssertEqual(missing["id"] as? String, events[0].meetingID.uuidString)
        XCTAssertEqual(try MCPJSON.string(missing), try MCPJSON.string(byTitle))
        XCTAssertEqual(missing["attendees"] as? [String], ["Ellen Parker", "Robin"])
        do { _ = try await call("save_summary", ["meeting": events[0].meetingID.uuidString, "content": "Cannot create"]); XCTFail("Created future event") } catch {}
        XCTAssertEqual(try db.summaries().count, 1)
        socket.stop()
        // Cancel handler runs on the accept queue; wait only for that observed closure.
        for _ in 0..<100 where FileManager.default.fileExists(atPath: directory.appendingPathComponent("agent.sock").path) { try await Task.sleep(for: .milliseconds(5)) }
        let before = try db.summaries()
        for (name, args): (String, [String: Any]) in [
            ("save_summary", ["meeting": note.id.uuidString, "content": "Must not write"]),
            ("list_meetings", ["when": "upcoming"]),
            ("list_meetings", ["when": "upcoming", "query": "встреч*", "limit": 2, "cursor": cursor]),
            ("get_meeting", ["meeting": events[0].meetingID.uuidString])
        ] {
            do { _ = try await call(name, args); XCTFail("Closed Meet accepted \(name)") }
            catch { XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("open Since"), error.localizedDescription) }
        }
        XCTAssertEqual(try db.summaries(), before)
        let transcript = try await call("get_transcript", ["meeting": note.id.uuidString])
        XCTAssertEqual(transcript["text"] as? String, "Read text")
    }
}

extension AgentUpcomingTests {
    func testSlowUpcomingExceedsOldFiveSecondBudgetWithoutFailing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("slow-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("slow-calendar", now.addingTimeInterval(3600))
        let source = MeetingTestSource([event])
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { request in
            if request["operation"] as? String == "upcoming" { try await Task.sleep(for: .milliseconds(5500)) }
            return try await service.respond(request)
        }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)
        let result = try await Task.detached { try server.call("list_meetings", ["when": "upcoming"]) }.value
        XCTAssertEqual((result["meetings"] as? [[String: Any]])?.first?["id"] as? String, event.meetingID.uuidString)
    }

    func testLostSummaryAcknowledgementReportsUnknownOutcomeAndNeverRetriesWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ack-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try MeetDatabase(url: nil)
        let record = try PlaudRecording(id: "lost-ack", name: "Acknowledgement", start: now, duration: 60)
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Stored"))
        let calendars = CalendarModel(source: MeetingTestSource(), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let writes = AcknowledgementWriteCounter()
        let responseFinished = expectation(description: "delayed response finished")
        let lease = try AgentInstanceLock(directory: directory)
        let socket = try AgentSocketServer(lease: lease) { request in
            let response = try await service.respond(request)
            if request["operation"] as? String == "set_summary" {
                writes.increment()
                try await Task.sleep(for: .seconds(2))
                responseFinished.fulfill()
            }
            return response
        }
        defer { socket.stop() }
        let client = AgentSocketClient(directory: directory, expectedPeerUID: getuid(), responseTimeoutSeconds: 1)
        do {
            _ = try await Task.detached { try client.setSummary(meeting: note.id.uuidString, content: "Committed exactly once") }.value
            XCTFail("Expected unknown outcome when acknowledgement is delayed")
        } catch let error as AgentChannelError {
            XCTAssertEqual(error.code, "outcome_unknown")
            for term in ["get_meeting", "writtenAt", "save_summary", "blindly"] { XCTAssertTrue(error.message.contains(term)) }
        }
        let reader = MeetMCPServer(database: db)
        let details = try reader.call("get_meeting", ["meeting": note.id.uuidString])
        XCTAssertEqual(details["summary"] as? String, "Committed exactly once")
        XCTAssertNotNil(details["writtenAt"])
        let writtenAt = details["writtenAt"] as? String
        await fulfillment(of: [responseFinished], timeout: 4)
        XCTAssertEqual(writes.value, 1)
        XCTAssertEqual(try db.summary(note.id)?.writtenAt, writtenAt)
    }
}

private final class AcknowledgementWriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
