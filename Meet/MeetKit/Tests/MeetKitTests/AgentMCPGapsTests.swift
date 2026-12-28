import XCTest
import GRDB
@testable import MeetKit

/// MCP gaps after the agent audit: company outcomes, due/company/sort filters,
/// promise links, meeting promises, error codes, title references, hints, instructions.
@MainActor final class AgentMCPGapsTests: XCTestCase {
    private let now = calendarDate("2026-11-21T12:00:00Z")

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase, events: [CalendarEvent] = []) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(events),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gp-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: "Dot"),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    private func failure(_ body: () async throws -> Any) async -> [String: Any] {
        do { _ = try await body(); XCTFail("Expected an error"); return [:] }
        catch { return AgentChannel.failure(error) }
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }
    private func reconcile(_ db: MeetDatabase, _ events: [CalendarEvent]) async throws {
        _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(
            .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: []))
    }
    nonisolated private func owner(_ db: MeetDatabase, _ email: String) throws {
        try db.writer.write { try $0.execute(sql: "INSERT INTO ownerEmails(email) VALUES (?)", arguments: [email]) }
    }
    /// Pages through a list tool and returns one string field of every row.
    private func pages(_ rig: Rig, _ tool: String, _ args: [String: Any], rows: String, field: String) async throws -> [String] {
        var values: [String] = [], cursor: String?
        repeat {
            var page = args; page["cursor"] = cursor
            let result = try await call(rig, tool, page)
            values += (result[rows] as? [[String: Any]] ?? []).compactMap { $0[field] as? String }
            cursor = result["cursor"] as? String
            XCTAssertEqual(result["hasNextPage"] as? Bool, cursor != nil)
        } while cursor != nil
        return values
    }

    // MARK: 1. outcome_unknown for company writes

    func testLostCompanyAcknowledgementPointsAtCompanyReads() async throws {
        for operation in ["save_company", "merge_companies", "delete_company"] {
            let message = AgentChannelError.unknownWriteOutcome(for: operation).message
            XCTAssertTrue(message.contains("get_company"), operation)
            XCTAssertFalse(message.contains("get_meeting"), operation)
        }
        XCTAssertTrue(AgentChannelError.unknownWriteOutcome(for: "save_company").message.contains("list_companies"))
        // A response lost after sending (timeout) is a transport failure, not a malformed reply.
        let db = try MeetDatabase(url: nil)
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gl-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { request in
            let response = try await app.respond(request)
            if request["operation"] as? String == "save_company" { try await Task.sleep(for: .seconds(2)) }
            return response
        }
        defer { socket.stop() }
        let client = AgentSocketClient(directory: directory, expectedPeerUID: getuid(), responseTimeoutSeconds: 1)
        do { _ = try await Task.detached { try client.saveCompany(["name": "Bayside Ventures"]) }.value; XCTFail("No outcome_unknown") }
        catch let error as AgentChannelError {
            XCTAssertEqual(error.code, "outcome_unknown")
            XCTAssertTrue(error.message.contains("list_companies"), error.message)
            XCTAssertFalse(error.message.contains("get_meeting"), error.message)
        }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(try db.companySummaries(now: now).filter { $0.company.name == "Bayside Ventures" }.count, 1, "committed once, never retried")
    }

    // MARK: 2. list_promises due filters

    func testListPromisesDueFilters() async throws {
        let db = try MeetDatabase(url: nil)
        for (title, due, status) in [("Past open", "2026-11-18", PromiseStatus.todo), ("Yesterday", "2026-11-20", .new), ("Today", "2026-11-21", .new),
                                     ("Next week", "2026-11-28", .new), ("Past done", "2026-11-10", .done), ("Undated", "", .new)] {
            _ = try db.createPromise(PromiseDraft(title: title, status: status, direction: .owe, personName: "Лора", dueDate: due))
        }
        let rig = try rig(db); defer { rig.stop() }
        func titles(_ args: [String: Any]) async throws -> [String] {
            try await pages(rig, "list_promises", args.merging(["limit": 1]) { a, _ in a }, rows: "promises", field: "title")
        }
        let overdue = try await titles(["overdue": true])
        XCTAssertEqual(overdue, ["Past open", "Yesterday"], "open and due before today; today is not overdue, done is not")
        let window = try await titles(["dueAfter": "2026-11-20", "dueBefore": "2026-11-28"])
        XCTAssertEqual(window, ["Yesterday", "Today", "Next week"], "inclusive bounds")
        let before = try await titles(["dueBefore": "2026-11-18"])
        XCTAssertEqual(before, ["Past done", "Past open"], "undated never matches a due filter")
        let after = try await titles(["dueAfter": "2026-11-21", "status": "open"])
        XCTAssertEqual(after, ["Today", "Next week"])
        let all = try await titles([:])
        XCTAssertEqual(all.count, 6, "no filter keeps undated")
        await assertCode("invalid_request") { try await self.call(rig, "list_promises", ["dueBefore": "21.11.2026"]) }
        await assertCode("invalid_request") { try await self.call(rig, "list_promises", ["dueAfter": ""]) }
        await assertCode("invalid_request") { try await self.call(rig, "list_promises", ["overdue": "yes"]) }
        await assertCode("invalid_request") { try await self.call(rig, "list_promises", ["dueAfter": "2026-11-29", "dueBefore": "2026-11-28"]) }
        let first = try await call(rig, "list_promises", ["overdue": true, "limit": 1])
        await assertCode("invalid_request") {
            try await self.call(rig, "list_promises", ["limit": 1, "cursor": try XCTUnwrap(first["cursor"] as? String)])
        }
    }

    // MARK: 3. list_meetings(company)

    func testListMeetingsByCompanyCountsLikeGetCompanyAndPagesWithCursor() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin@silverline.test")
        let day: TimeInterval = 86_400
        try await reconcile(db, [
            peopleEvent("t0", now.addingTimeInterval(-5 * day), title: "Trellis 0", participants: [person("vs@trellis.example"), person("kim@trellis.example")]),
            peopleEvent("t1", now.addingTimeInterval(-4 * day), title: "Trellis 1", participants: [person("vs@trellis.example")]),
            peopleEvent("t2", now.addingTimeInterval(-3 * day), title: "Trellis 2", participants: [person("kim@trellis.example")]),
            peopleEvent("t3", now.addingTimeInterval(-2 * day), title: "Trellis declined", participants: [person("kim@trellis.example", declined: true)]),
            peopleEvent("o1", now.addingTimeInterval(-1 * day), title: "Other", participants: [person("a@other.io")]),
            peopleEvent("t4", now.addingTimeInterval(2 * day), title: "Trellis future", participants: [person("vs@trellis.example")])
        ])
        let rig = try rig(db, events: [peopleEvent("t4", now.addingTimeInterval(2 * day), title: "Trellis future", participants: [person("vs@trellis.example")]),
                                       peopleEvent("o2", now.addingTimeInterval(3 * day), title: "Other future", participants: [person("a@other.io")])])
        defer { rig.stop() }
        let titles = try await pages(rig, "list_meetings", ["company": "trellis.example", "limit": 2], rows: "meetings", field: "title")
        XCTAssertEqual(titles, ["Trellis 2", "Trellis 1", "Trellis 0"], "newest first; a meeting with two of its people once; declined and future left out")
        let company = try await call(rig, "get_company", ["company": "trellis.example"])
        XCTAssertEqual(company["meetingsCount"] as? Int, titles.count, "the same unit as get_company")
        let byID = try await call(rig, "list_meetings", ["company": try XCTUnwrap(company["id"] as? String), "query": "trellis", "from": "2026-11-17"])
        XCTAssertEqual((byID["meetings"] as? [[String: Any]])?.compactMap { $0["title"] as? String }, ["Trellis 2", "Trellis 1"])
        let first = try await call(rig, "list_meetings", ["company": "trellis.example", "limit": 2])
        await assertCode("invalid_request") {
            try await self.call(rig, "list_meetings", ["company": "other.io", "limit": 2, "cursor": try XCTUnwrap(first["cursor"] as? String)])
        }
        await assertCode("invalid_request") { try await self.call(rig, "list_meetings", ["company": "trellis.example", "person": "vs@trellis.example"]) }
        await assertCode("company_not_found") { try await self.call(rig, "list_meetings", ["company": "ghost.io"]) }
        let upcoming = try await call(rig, "list_meetings", ["when": "upcoming", "company": "trellis.example"])
        XCTAssertEqual((upcoming["meetings"] as? [[String: Any]])?.compactMap { $0["title"] as? String }, ["Trellis future"])

        // 6. list_people: company filter and lastMeetingAt sort, with a cursor.
        let trellis = try await pages(rig, "list_people", ["company": "trellis.example", "limit": 1], rows: "people", field: "email")
        XCTAssertEqual(trellis, ["kim@trellis.example", "vs@trellis.example"])
        let recent = try await pages(rig, "list_people", ["sort": "lastMeetingAt", "limit": 1], rows: "people", field: "email")
        XCTAssertEqual(recent.prefix(3), ["a@other.io", "kim@trellis.example", "vs@trellis.example"], "latest meeting first")
        let byName = try await pages(rig, "list_people", ["limit": 1], rows: "people", field: "email")
        XCTAssertEqual(byName, byName.sorted(), "name is the default")
        await assertCode("invalid_request") { try await self.call(rig, "list_people", ["sort": "meetings"]) }
        let sorted = try await call(rig, "list_people", ["sort": "lastMeetingAt", "limit": 1])
        await assertCode("invalid_request") {
            try await self.call(rig, "list_people", ["limit": 1, "cursor": try XCTUnwrap(sorted["cursor"] as? String)])
        }
    }

    // MARK: 4, 5, 8. promise links, meeting promises, title references

    func testRemoveLinksMeetingPromisesAndTitleReferences() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let rig = try rig(db); defer { rig.stop() }
        let created = try await call(rig, "save_promise", ["title": "Отправить таблицу ремонта", "direction": "owed", "personName": "Кевин",
                                                           "meeting": first.uuidString, "url": "linear.app/x/issue/I-1"])
        let id = try XCTUnwrap(created["id"] as? String)
        let other = try await call(rig, "save_promise", ["title": "Invite Laura", "direction": "owe", "personName": "Лора", "url": "example.com/other"])
        let otherLink = try XCTUnwrap((other["links"] as? [[String: Any]])?.first?["id"] as? String)
        let link = try XCTUnwrap((created["links"] as? [[String: Any]])?.first?["id"] as? String)

        await assertCode("link_not_found") { try await self.call(rig, "save_promise", ["id": id, "removeLinks": [otherLink]]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["id": id, "removeLinks": ["nope"]]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["title": "X", "direction": "owe", "personName": "Y", "removeLinks": [link]]) }
        let removed = try await call(rig, "save_promise", ["id": id, "removeLinks": [link]])
        XCTAssertEqual((removed["links"] as? [[String: Any]])?.count, 0)
        await assertCode("link_not_found") { try await self.call(rig, "save_promise", ["id": id, "removeLinks": [link]]) }
        let detail = try await call(rig, "get_promise", ["id": id])
        let event = try XCTUnwrap((detail["events"] as? [[String: Any]])?.last)
        XCTAssertEqual(event["kind"] as? String, "link"); XCTAssertEqual(event["by"] as? String, "Dot")
        XCTAssertEqual(event["from"] as? String, "https://linear.app/x/issue/I-1")
        XCTAssertEqual(try db.promise(try XCTUnwrap(UUID(uuidString: other["id"] as? String ?? "")))?.links.count, 1, "the other promise keeps its link")

        // get_meeting lists the meeting's promises.
        let meeting = try await call(rig, "get_meeting", ["meeting": first.uuidString])
        let promises = try XCTUnwrap(meeting["promises"] as? [[String: Any]])
        XCTAssertEqual(promises.count, 1)
        XCTAssertEqual(Set(promises[0].keys), ["id", "title", "status", "stage", "direction"])
        XCTAssertEqual(promises[0]["id"] as? String, id); XCTAssertEqual(promises[0]["direction"] as? String, "owed")
        let projected = try await call(rig, "get_meeting", ["meeting": first.uuidString, "fields": ["promises"]])
        XCTAssertEqual(Set(projected.keys), ["promises"])

        // get_promise and get_document by exact title.
        let byTitle = try await call(rig, "get_promise", ["title": "отправить таблицу ремонта"])
        XCTAssertEqual(byTitle["id"] as? String, id)
        _ = try db.createPromise(PromiseDraft(title: "Отправить таблицу ремонта", direction: .owe, personName: "Эмма"))
        let ambiguous = await failure { try await self.call(rig, "get_promise", ["title": "Отправить таблицу ремонта"]) }
        XCTAssertEqual(ambiguous["code"] as? String, "ambiguous")
        XCTAssertEqual((ambiguous["candidates"] as? [[String: Any]])?.count, 2)
        await assertCode("promise_not_found") { try await self.call(rig, "get_promise", ["title": "Nothing like it"]) }
        await assertCode("invalid_request") { try await self.call(rig, "get_promise", ["id": id, "title": "Отправить таблицу ремонта"]) }
        await assertCode("invalid_request") { try await self.call(rig, "get_promise", [:]) }

        let document = try db.createDocument(meeting: first.uuidString, title: "Brief", body: "text")
        let doc = try await call(rig, "get_document", ["title": "brief"])
        XCTAssertEqual(doc["id"] as? String, document.id.uuidString); XCTAssertEqual(doc["content"] as? String, "text")
        _ = try db.createDocument(meeting: first.uuidString, title: "Brief", body: "other")
        let docs = await failure { try await self.call(rig, "get_document", ["title": "Brief"]) }
        XCTAssertEqual(docs["code"] as? String, "ambiguous")
        XCTAssertEqual(Set((docs["candidates"] as? [[String: Any]])?.first?.keys ?? [:].keys), ["id", "title", "updatedAt"])
        await assertCode("document_not_found") { try await self.call(rig, "get_document", ["title": "Missing"]) }
    }

    // MARK: 7. meeting and link error codes

    func testMeetingReadErrorsAndLinkErrorsHaveCodes() async throws {
        let db = try MeetDatabase(url: nil)
        _ = try XCTUnwrap(db.save(recording: PlaudRecording(id: "twin-1", name: "Weekly", start: now.addingTimeInterval(-7200), duration: 60), transcript: "a"))
        _ = try XCTUnwrap(db.save(recording: PlaudRecording(id: "twin-2", name: "Weekly", start: now.addingTimeInterval(-3600), duration: 60), transcript: "b"))
        let rig = try rig(db); defer { rig.stop() }
        await assertCode("meeting_not_found") { try await self.call(rig, "get_transcript", ["meeting": UUID().uuidString]) }
        await assertCode("meeting_not_found") { try await self.call(rig, "list_documents", ["meeting": "No such meeting"]) }
        let ambiguous = await failure { try await self.call(rig, "get_transcript", ["meeting": "Weekly"]) }
        XCTAssertEqual(ambiguous["code"] as? String, "ambiguous")
        let candidates = try XCTUnwrap(ambiguous["candidates"] as? [[String: Any]])
        XCTAssertEqual(candidates.count, 2); XCTAssertEqual(Set(candidates[0].keys), ["id", "title", "date"])
        await assertCode("invalid_request") { try await self.call(rig, "get_meeting", ["meeting": ""]) }
        await assertCode("invalid_request") { try await self.call(rig, "get_meeting", ["meeting": "Weekly", "date": "21.11.2026"]) }
        await assertCode("invalid_request") { try await self.call(rig, "list_meetings", ["limit": 0]) }
        await assertCode("link_not_found") { try await self.call(rig, "delete_link", ["id": UUID().uuidString]) }
        await assertCode("link_not_found") { try await self.call(rig, "save_link", ["id": UUID().uuidString, "title": "x"]) }
    }

    // MARK: 9, 10. descriptions, hints, instructions

    func testDescriptionsLeadWithTheRuleAndHintsAreSet() {
        let tools = Dictionary(uniqueKeysWithValues: MeetMCPServer.tools.map { ($0["name"] as! String, $0) })
        XCTAssertEqual(tools.count, 30)
        func lead(_ name: String) -> String {
            String(String.UnicodeScalarView((tools[name]?["description"] as? String ?? "").unicodeScalars.prefix(512)))
        }
        for text in ["list_promises", "mention", "proof", "canceled needs reason", "no deletion"] {
            XCTAssertTrue(lead("save_promise").lowercased().contains(text.lowercased()), text)
        }
        for text in ["cannot delete", "conflict", "stale", "editing"] { XCTAssertTrue(lead("save_document").contains(text), text) }
        XCTAssertTrue(lead("save_person").contains("never relinks"))
        func hints(_ name: String) -> [String: Any] { tools[name]?["annotations"] as? [String: Any] ?? [:] }
        for name in ["list_meetings", "get_meeting", "get_transcript", "list_documents", "get_document", "list_people", "get_person",
                     "list_promises", "get_promise", "list_promise_statuses", "list_companies", "get_company", "list_labels"] {
            XCTAssertEqual(hints(name)["readOnlyHint"] as? Bool, true, name)
        }
        for name in ["save_notes", "save_link", "save_document", "save_person", "save_promise", "save_company"] {
            XCTAssertEqual(hints(name)["destructiveHint"] as? Bool, false, name)
        }
        for name in ["save_summary", "delete_link", "delete_person", "delete_company", "merge_companies", "update_meeting"] {
            XCTAssertEqual(hints(name)["destructiveHint"] as? Bool, true, name)
        }
        for name in ["save_notes", "save_link", "save_promise", "save_person", "save_summary", "update_meeting"] {
            XCTAssertEqual(hints(name)["idempotentHint"] as? Bool, true, name)
        }
        for name in ["save_document", "save_company", "merge_companies"] {
            XCTAssertEqual(hints(name)["idempotentHint"] as? Bool, false, name)
        }
        for name in tools.keys where hints(name)["readOnlyHint"] as? Bool == false { XCTAssertNotNil(hints(name)["idempotentHint"], name) }
    }

    func testInstructionsKeepThreeHundredScalarsSpareAndNameCompanyTools() {
        let instructions = MeetMCPServer.instructions
        XCTAssertLessThanOrEqual(instructions.unicodeScalars.count, 4096 - 300)
        for text in ["list_companies", "get_company", "list_meetings(company)", "overdue", "dueBefore", "removeLinks", "meeting_not_found"] {
            XCTAssertTrue(instructions.contains(text), text)
        }
        XCTAssertFalse(instructions.contains("delete_link and upcoming"), "upcoming is a list_meetings mode, not a tool")
        XCTAssertTrue(instructions.contains("when=upcoming"))
    }
}
