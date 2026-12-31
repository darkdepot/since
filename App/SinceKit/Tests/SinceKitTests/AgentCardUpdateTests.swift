import XCTest
import GRDB
import Darwin
@testable import MeetKit

@MainActor final class AgentCardUpdateTests: XCTestCase {
    private let now = calendarDate("2026-11-11T12:00:00Z")
    private func service(_ db: MeetDatabase, events: [CalendarEvent] = []) -> AgentMeetingService {
        AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(events),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
    }
    private func write(_ service: AgentMeetingService, _ args: [String: Any]) async throws -> [String: Any] {
        try await service.respond(args.merging(["operation": "update_meeting", "protocol": AgentChannel.version,
                                               "migration": MeetDatabase.latestMigration]) { _, current in current })
    }
    private func note(_ db: MeetDatabase, _ id: String = "update") throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: id, name: "Original", start: now.addingTimeInterval(-7200), duration: 60), transcript: "transcript"))
    }

    func testOmittedFieldsDoNotOverwriteOwnerAndEmptyFieldsClearThroughSocket() async throws {
        let db = try MeetDatabase(url: nil, profileColor: { .teal })
        let note = try note(db)
        let service = service(db)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("upd-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await service.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)
        func call(_ args: [String: Any]) async throws -> [String: Any] {
            try await Task.detached { try server.call("update_meeting", args) }.value
        }
        try db.rename(note.id, to: "Owner title")
        let first = try await call(["meeting": note.id.uuidString, "title": "  Agent title  ", "description": "  Agenda  ", "icon": "calendar"])
        XCTAssertEqual(first["title"] as? String, "Agent title")
        XCTAssertEqual(first["description"] as? String, "Agenda")
        XCTAssertEqual(first["icon"] as? String, "calendar")
        XCTAssertEqual(first["iconColor"] as? String, "teal")
        try db.rename(note.id, to: "Owner again")
        _ = try await call(["meeting": note.id.uuidString, "description": "Only description"])
        let read = try server.call("get_meeting", ["meeting": note.id.uuidString])
        XCTAssertEqual(read["title"] as? String, "Owner again")
        XCTAssertEqual(read["description"] as? String, "Only description")
        XCTAssertEqual(read["icon"] as? String, "calendar")
        let row = try XCTUnwrap((server.call("list_meetings", ["fields": ["id", "description", "icon", "iconColor"]])["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(row.keys), ["id", "description", "icon", "iconColor"])
        XCTAssertEqual(row["icon"] as? String, "calendar")
        XCTAssertEqual(row["iconColor"] as? String, "teal")
        let icon = try XCTUnwrap(row["icon"] as? String), color = try XCTUnwrap(row["iconColor"] as? String)
        _ = try await call(["meeting": note.id.uuidString, "icon": icon, "iconColor": color])
        let cleared = try await call(["meeting": note.id.uuidString, "title": "", "description": "", "icon": ""])
        XCTAssertEqual(cleared["title"] as? String, "Original")
        XCTAssertEqual(cleared["description"] as? String, "")
        XCTAssertEqual(cleared["icon"] as? String, "")
        XCTAssertNil(cleared["iconColor"])
        let empty = try server.call("get_meeting", ["meeting": note.id.uuidString])
        for field in ["description", "icon", "iconColor"] { XCTAssertNil(empty[field]) }
    }

    func testCustomHexRoundTripsThroughSocketStorageAndGetMeeting() async throws {
        let db = try MeetDatabase(url: nil, profileColor: { .teal })
        let note = try note(db)
        let service = service(db)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hex-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await service.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)
        for input in ["#12ab34", "#12AB34", "#F9F9FA", "teal"] {
            let saved = try await Task.detached {
                try server.call("update_meeting", ["meeting": note.id.uuidString, "icon": "calendar", "iconColor": input])
            }.value
            XCTAssertEqual(saved["iconColor"] as? String, input.lowercased())
            let read = try server.call("get_meeting", ["meeting": note.id.uuidString])
            XCTAssertEqual(read["iconColor"] as? String, input.lowercased())
            let stored = try await db.writer.read { try String.fetchOne($0, sql: "SELECT icon FROM noteProfiles WHERE id = ?", arguments: [note.id.uuidString]) }
            XCTAssertEqual(stored, "lucide:calendar:" + input.lowercased())
            let card = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString)
            XCTAssertEqual(card.tileColor, .teal)
            XCTAssertEqual(NoteIconAppearance(title: card.title, icon: card.icon, tileColor: card.tileColor).glyph, .lucide("calendar"))
        }
    }

    func testCustomHexServerValidationIsAtomicWithoutSchemaEnforcement() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try note(db)
        let service = service(db)
        let before = try db.meetingSnapshot()
        for invalid in ["#12", "#gggggg", "rgb(1,2,3)", "#12345678", " #123456", "#123456\n", "#123456:other", "TEAL"] {
            do {
                _ = try await write(service, ["meeting": note.id.uuidString, "title": "Must not write", "icon": "calendar", "iconColor": invalid])
                XCTFail("Accepted \(invalid)")
            } catch {
                for value in ["gray", "slate", "indigo", "blue", "teal", "green", "yellow", "purple", "red", "#12ab34"] {
                    XCTAssertTrue(error.localizedDescription.contains(value), error.localizedDescription)
                }
            }
            XCTAssertEqual(try db.meetingSnapshot(), before)
        }
        for icon: String? in [nil, "", "😀"] {
            var args: [String: Any] = ["meeting": note.id.uuidString, "title": "Must not write", "iconColor": "#12ab34"]
            args["icon"] = icon
            do { _ = try await write(service, args); XCTFail("Accepted color without Lucide") } catch {}
            XCTAssertEqual(try db.meetingSnapshot(), before)
        }
    }

    func testLiveEventMaterializesAndManualTitleSurvivesAllReadPathsThenClears() async throws {
        let db = try MeetDatabase(url: nil, profileColor: { .purple })
        let event = meetingEvent("live-update", now.addingTimeInterval(3600), title: "Calendar title")
        let source = MeetingTestSource([event])
        let clock = FakeCalendarClock(now)
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: clock)
        let service = AgentMeetingService(database: db, calendars: calendars)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await service.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, now: { self.now.addingTimeInterval(7200) }, timeZone: .gmt, socketDirectory: directory)
        let saved = try await Task.detached {
            try server.call("update_meeting", ["meeting": "calendar TITLE", "date": "2026-11-11", "title": "Agent agenda", "description": "Live description", "icon": "calendar"])
        }.value
        XCTAssertEqual(saved["id"] as? String, event.meetingID.uuidString)
        XCTAssertEqual(saved["iconColor"] as? String, "purple", "Default color comes from the newly materialized profile")
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [event.meetingID])
        let upcoming = try await service.respond(["operation": "upcoming"])
        let row = try XCTUnwrap((upcoming["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["title"] as? String, "Agent agenda")
        XCTAssertEqual(row["description"] as? String, "Live description")
        XCTAssertEqual(row["icon"] as? String, "calendar")
        XCTAssertEqual(row["iconColor"] as? String, "purple")
        let rows = try XCTUnwrap(server.call("list_meetings", ["query": "agen"])["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["title"] as? String, "Agent agenda")
        XCTAssertEqual(rows.first?["description"] as? String, "Live description")
        XCTAssertEqual(try server.call("get_meeting", ["meeting": "Agent agenda"])["title"] as? String, "Agent agenda")
        _ = try await write(service, ["meeting": event.meetingID.uuidString, "title": ""])
        XCTAssertEqual(try server.call("get_meeting", ["meeting": event.meetingID.uuidString])["title"] as? String, "Calendar title")
        // A linked recording keeps its own manual title and icon in live projections.
        let linked = try note(db, "live-linked")
        try await db.link(noteID: linked.id, to: event)
        _ = try await write(service, ["meeting": linked.id.uuidString, "title": "Linked owner title", "icon": "😀"])
        let linkedRows = try await service.respond(["operation": "upcoming"])
        let linkedRow = try XCTUnwrap((linkedRows["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(linkedRow["title"] as? String, "Linked owner title")
        XCTAssertEqual(linkedRow["icon"] as? String, "😀")
        XCTAssertNil(linkedRow["iconColor"])
    }

    func testInvalidInputsAreAtomicRussianErrorsAndDoNotMaterializeAnEvent() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("invalid-live", now.addingTimeInterval(3600))
        let service = service(db, events: [event])
        let invalid: [[String: Any]] = [[:], ["title": NSNull()], ["description": NSNull()], ["icon": NSNull()], ["iconColor": NSNull(), "icon": "calendar"],
            ["iconColor": "red"], ["icon": "", "iconColor": "red"], ["icon": "😀", "iconColor": "red"], ["icon": "calendar", "iconColor": "orange"],
            ["icon": "1"], ["icon": "#"], ["icon": "ab"], ["icon": "😀😀"], ["title": "bad\n"], ["description": "bad\rline"],
            ["title": String(repeating: "a", count: 201)], ["description": String(repeating: "я", count: 201)]]
        for args in invalid {
            do {
                _ = try await write(service, args.merging(["meeting": event.meetingID.uuidString]) { first, _ in first })
                XCTFail("Accepted \(args)")
            } catch {
                XCTAssertNil(error.localizedDescription.range(of: "[А-Яа-я]", options: .regularExpression), error.localizedDescription)
                if args["title"] as? String != nil || args["description"] as? String != nil {
                    XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "invalid_request")
                }
            }
            XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        }
        for key in ["meeting", "date"] {
            var args: [String: Any] = ["meeting": event.meetingID.uuidString, "date": "2026-11-11", "icon": "calendar"]
            args[key] = NSNull()
            do { _ = try await write(service, args); XCTFail("null accepted") } catch {}
        }
        for unknown in ["calendr", "calendar-999"] {
            do { _ = try await write(service, ["meeting": event.meetingID.uuidString, "icon": unknown]); XCTFail("Unknown name accepted") }
            catch { for name in IconCatalog.shared.nearestIconNames(unknown) { XCTAssertTrue(error.localizedDescription.contains(name)) } }
        }
        let accepted = try await write(service, ["meeting": event.meetingID.uuidString, "icon": "1⃣"])
        XCTAssertEqual(accepted["icon"] as? String, "1️⃣")
        XCTAssertNil(accepted["iconColor"])
        let before = try db.meetingSnapshot()
        do { _ = try await write(service, ["meeting": event.meetingID.uuidString, "title": "Must not write", "icon": "calendar", "iconColor": "orange"]); XCTFail("Invalid color accepted") } catch {}
        XCTAssertEqual(try db.meetingSnapshot(), before)
        for color in ["gray", "slate", "indigo", "blue", "teal", "green", "yellow", "purple", "red"] {
            let saved = try await write(service, ["meeting": event.meetingID.uuidString, "icon": "calendar", "iconColor": color])
            XCTAssertEqual(saved["iconColor"] as? String, color)
        }
        let maximum = try await write(service, ["meeting": event.meetingID.uuidString, "title": String(repeating: "я", count: 200)])
        XCTAssertEqual((maximum["title"] as? String)?.count, 200)
    }

    func testCalendarOnlyCardsRemainListedForEachDecorationAndDisappearAfterClearing() async throws {
        let db = try MeetDatabase(url: nil)
        let events = (0..<3).map { meetingEvent("decorated-\($0)", now.addingTimeInterval(Double($0 - 3) * 3600), title: "Calendar \($0)") }
        for (index, event) in events.enumerated() {
            _ = try db.updateCard(event.meetingID, title: index == 0 ? "Custom searchable" : nil,
                                  description: index == 1 ? "Description" : nil,
                                  icon: index == 2 ? .emoji("😀") : nil, materializing: MeetMeeting(event: event))
        }
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        XCTAssertEqual((try server.call("list_meetings", [:])["meetings"] as? [[String: Any]])?.count, 3)
        for query in ["custom", "calendar"] {
            let page = try db.search(query, from: nil, to: now, after: nil, limit: 20, includeSummaries: true)
            XCTAssertEqual(page.results.count, query == "custom" ? 1 : 2)
        }
        for event in events { _ = try db.updateCard(event.meetingID, title: "", description: "", icon: .clear) }
        XCTAssertTrue(try XCTUnwrap(server.call("list_meetings", [:])["meetings"] as? [[String: Any]]).isEmpty)
    }

    func testAppRejectsStaleWritersButUpcomingStillWorksAndAmbiguousWritesNeedNoteID() async throws {
        let db = try MeetDatabase(url: nil)
        let first = try note(db, "first"), second = try note(db, "second")
        let event = meetingEvent("ambiguous-update", now.addingTimeInterval(-1800))
        try await db.link(noteID: first.id, to: event); try await db.link(noteID: second.id, to: event)
        let service = service(db, events: [event])
        for pins: [String: Any] in [[:], ["protocol": AgentChannel.version, "migration": "v7-note-links"], ["protocol": 999, "migration": MeetDatabase.latestMigration]] {
            do { _ = try await service.respond(pins.merging(["operation": "update_meeting", "meeting": first.id.uuidString, "title": "Wrong"]) { _, current in current }); XCTFail("Stale writer accepted") }
            catch let error as AgentChannelError { XCTAssertEqual(error.code, "version_mismatch") }
        }
        XCTAssertEqual(try db.note(first.id)?.title, "Original")
        let upcoming = try await service.respond(["operation": "upcoming"])
        XCTAssertNotNil(upcoming["meetings"])
        do { _ = try await write(service, ["meeting": event.meetingID.uuidString, "title": "Wrong"]); XCTFail("Selected a recording") }
        catch MeetReadError.ambiguous(let cards) { XCTAssertEqual(Set(cards.map(\.id)), [first.id, second.id]) }
        let saved = try await write(service, ["meeting": first.id.uuidString, "title": "Right"])
        XCTAssertEqual(saved["id"] as? String, first.id.uuidString)
        XCTAssertEqual(try db.note(second.id)?.title, "Original")
        do { _ = try await write(service, ["meeting": UUID().uuidString, "title": "Missing"]); XCTFail("Missing accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Meeting not found")) }
    }

    func testLostUpdateAcknowledgementNeverRetriesAndCanBeReadBack() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try note(db)
        let service = service(db)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lost-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let finished = expectation(description: "response finished")
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { request in
            let result = try await service.respond(request)
            if request["operation"] as? String == "update_meeting" {
                try await Task.sleep(for: .seconds(2)); finished.fulfill()
            }
            return result
        }
        defer { socket.stop() }
        let client = AgentSocketClient(directory: directory, expectedPeerUID: getuid(), responseTimeoutSeconds: 1)
        do { _ = try await Task.detached { try client.updateMeeting(meeting: note.id.uuidString, title: "Committed once", icon: "😀") }.value; XCTFail("No outcome_unknown") }
        catch let error as AgentChannelError {
            XCTAssertEqual(error.code, "outcome_unknown")
            for word in ["get_meeting", "title", "description", "icon", "id"] { XCTAssertTrue(error.message.contains(word)) }
        }
        XCTAssertEqual(try db.note(note.id)?.title, "Committed once")
        let counter = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT value FROM writeCounter WHERE id=1") }
        await fulfillment(of: [finished], timeout: 4)
        let after = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT value FROM writeCounter WHERE id=1") }
        XCTAssertEqual(after, counter)
        let reader = MeetMCPServer(database: db)
        XCTAssertEqual(try reader.call("get_meeting", ["meeting": note.id.uuidString])["icon"] as? String, "😀")
    }

    func testUpdateKeepsMainActorResponsiveWhileItsWriteTransactionWaits() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try note(db)
        let service = service(db)
        let entered = expectation(description: "agent write entered")
        let gate = AgentCardWriteGate(entered: entered)
        defer { gate.release() }
        try await db.writer.write { database in
            database.add(function: DatabaseFunction("hold_agent_update", argumentCount: 0) { _ in gate.hold(); return 0 })
            try database.execute(sql: "CREATE TRIGGER hold_agent_update BEFORE INSERT ON noteTitles BEGIN SELECT hold_agent_update(); END")
        }
        let update = Task { try await self.write(service, ["meeting": note.id.uuidString, "title": "Responsive write"]) }
        await fulfillment(of: [entered], timeout: 5)
        // This continuation is the MainActor heartbeat while SQLite is held.
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertTrue(gate.isPending, "The main actor waited for the blocked writer")
        gate.release()
        let result = try await update.value
        XCTAssertEqual(result["title"] as? String, "Responsive write")
        XCTAssertEqual(try db.note(note.id)?.title, "Responsive write")
    }
}

private final class AgentCardWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let entered: XCTestExpectation
    private var pending = false
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() {
        lock.lock(); pending = true; lock.unlock()
        entered.fulfill()
        _ = semaphore.wait(timeout: .now() + 3)
        lock.lock(); pending = false; lock.unlock()
    }
    func release() { semaphore.signal() }
    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return pending }
}
