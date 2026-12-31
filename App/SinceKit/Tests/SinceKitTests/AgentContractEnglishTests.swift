import XCTest
import GRDB
@testable import MeetKit

/// Agent-facing text is English with one set of snake_case codes, and the
/// MCP contract edge cases.
@MainActor final class AgentContractEnglishTests: XCTestCase {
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("en-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: server(db, directory), socket: socket, directory: directory)
    }
    private func server(_ db: MeetDatabase, _ directory: URL) -> MeetMCPServer {
        MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: "Dot")
    }
    private func call(_ server: MeetMCPServer, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try await Task.detached { try server.call(name, args) }.value
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try await call(rig.server, name, args)
    }
    private func failure(_ body: () async throws -> Any) async -> [String: Any] {
        do { _ = try await body(); XCTFail("Expected an error"); return [:] }
        catch { return AgentChannel.failure(error) }
    }
    private static let cyrillic = "[\u{0400}-\u{04FF}]"
    private func assertEnglish(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(text.range(of: Self.cyrillic, options: .regularExpression), text, file: file, line: line)
    }

    // MARK: English everywhere agents read

    /// Every string literal of the agent layer and the error definitions it returns
    /// is English; the only Cyrillic left is the icon search fold of ё (data, not text).
    func testAgentSourcesHoldNoRussianText() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit")
        let agent = try FileManager.default.contentsOfDirectory(at: sources.appendingPathComponent("Agent"), includingPropertiesForKeys: nil)
        let shared = ["AgentInput", "MeetingCardResolver", "NoteLinks", "NoteProfile", "Documents", "DocumentWrites", "PromisesDatabase",
                      "PromiseComments", "PeopleDatabase", "CompaniesDatabase", "SpacesDatabase", "IconCatalog", "PersonPhoto",
                      "CalendarModel", "Spaces", "Companies", "DatabasePeopleStore", "DatabasePromisesStore", "MeetDatabase", "MeetModel",
                      "NotesModel", "DesignSystem/MeetLinkEditor"].map { sources.appendingPathComponent($0 + ".swift") }
        var checked = 0
        for file in agent + shared where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.range(of: Self.cyrillic, options: .regularExpression) != nil {
                if line.contains(#"replacingOccurrences(of: "ё", with: "е")"#) { continue }
                XCTFail("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 25)
        assertEnglish(MeetMCPServer.instructions)
        for tool in MeetMCPServer.tools {
            assertEnglish(String(describing: tool))
        }
    }

    /// One code set; every code is snake_case, the card field error included.
    func testEveryErrorCodeIsSnakeCase() throws {
        let errors: [Error] = [
            CardUpdateError.invalidField("description"), MeetReadError.notFound, MeetReadError.invalid("x"), MeetReadError.ambiguous([]),
            MeetReadError.openMeet, MeetReadError.updateDatabase, MeetReadError.updateHelper,
            DocumentError.notFound, DocumentError.iconColorWithoutLucide, DocumentEditError.conflict, DocumentEditError.stale,
            DocumentEditError.anchorNotFound(0), DocumentEditError.lastMeeting, DocumentEditError.editing,
            PersonError.notFound, PersonError.hasMeetings(1), PersonError.photo("x"), PromiseError.notFound, PromiseError.proofReused,
            PromiseError.reasonRequired, PromiseError.proofRequired(""), PromiseCommentError.notOwn, PromiseCommentError.notFound,
            CompanyError.notFound, CompanyError.hasPeople(1), CompanyError.labelTaken("x"), CompanyError.logo("x"),
            CompanyError.nameTaken("Acme", UUID()), CompanyError.domainTaken(domain: "acme.com", company: UUID()),
            SpaceError.notFound([]), SpaceError.nameTaken("x"), SpaceError.conflict("context"), SpaceError.resourceNotFound,
            NoteLinkError.notFound, NoteLinkError.exists(UUID()), NoteLinkError.titleTooLong, NoteLinkError.urlTooLong,
            NoteLinkError.titleNotOneLine, NoteLinkError.invalid, AgentChannelError.closed("Meet"), AgentChannelError.unauthorized,
            AgentChannelError.unknownWriteOutcome(for: "set_summary")
        ]
        for error in errors {
            let result = AgentChannel.failure(error)
            let code = try XCTUnwrap(result["code"] as? String)
            XCTAssertNotNil(code.range(of: "^[a-z]+(_[a-z]+)*$", options: .regularExpression), "\(error): \(code)")
            XCTAssertNotEqual(code, "request_failed", "\(error) needs its own code")
            assertEnglish(result["message"] as? String ?? "")
        }
        XCTAssertEqual(AgentChannel.failure(CardUpdateError.invalidField("title"))["code"] as? String, "invalid_request")
        XCTAssertEqual(AgentChannel.failure(MeetReadError.updateHelper)["code"] as? String, "version_mismatch")
    }

    // MARK: Protocol edges

    func testProtocolEdges() throws {
        let db = try MeetDatabase(url: nil)
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        func json(_ line: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(server.handle(line)).utf8)) as? [String: Any])
        }
        // null arguments mean no arguments.
        let null = try json(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_spaces","arguments":null}}"#)
        XCTAssertNil(null["error"]); XCTAssertNil((null["result"] as? [String: Any])?["isError"])
        // A parse failure still answers with the request's id.
        let surrogate = try json(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"get_meeting","arguments":{"meeting":"\ud800"}}}"#)
        XCTAssertEqual(surrogate["id"] as? Int, 7); XCTAssertEqual((surrogate["error"] as? [String: Any])?["code"] as? Int, -32700)
        let big = try json(#"{"jsonrpc":"2.0","id":"a-1","method":"tools/call","params":{"name":"list_meetings","arguments":{"limit":1e400}}}"#)
        XCTAssertEqual(big["id"] as? String, "a-1")
        // Unknown arguments are named.
        let unknown = try json(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_meeting","arguments":{"meeting":"x","meetingId":"y"}}}"#)
        let text = try XCTUnwrap((((unknown["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String)
        XCTAssertTrue(text.contains("meetingId") && text.contains("get_meeting") && text.contains("invalid_request"), text)
        let tool = try json(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_meetings","arguments":{}}}"#)
        XCTAssertTrue(((tool["error"] as? [String: Any])?["message"] as? String ?? "").contains("get_meetings"))
    }

    // MARK: save_company

    func testSaveCompanyNamesAreUniqueAndARepeatedCreateIsSafe() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db); defer { rig.stop() }
        let first = try await call(rig, "save_company", ["name": "QA Conc Co"])
        let id = try XCTUnwrap(first["id"] as? String)
        for name in ["QA Conc Co", "qa conc co", "  QA CONC CO "] {
            let repeated = await failure { try await self.call(rig, "save_company", ["name": name]) }
            XCTAssertEqual(repeated["code"] as? String, "company_name_taken", name)
            XCTAssertEqual(repeated["companyId"] as? String, id, "the existing company's id reaches the agent")
        }
        let other = try await call(rig, "save_company", ["name": "QA Other"])
        let otherID = try XCTUnwrap(other["id"] as? String)
        let rename = await failure { try await self.call(rig, "save_company", ["id": otherID, "name": "qa conc co"]) }
        XCTAssertEqual(rename["code"] as? String, "company_name_taken")
        // A case change of its own name is fine.
        let recased = try await call(rig, "save_company", ["id": id, "name": "QA CONC Co"])
        XCTAssertEqual(recased["name"] as? String, "QA CONC Co")
        XCTAssertEqual(try db.companySummaries(now: now).filter { $0.company.name.lowercased() == "qa conc co" }.count, 1)
        // The owner reads plain English.
        XCTAssertEqual(CompaniesStoreError.owner(CompanyError.nameTaken("Acme", UUID())), .rejected("A company named “Acme” already exists."))
        XCTAssertThrowsError(try db.createCompany(name: "qa other")) { XCTAssertEqual(($0 as? CompanyError)?.code, "company_name_taken") }
    }

    // MARK: Proposals only in the Inbox; no UUID-shaped names

    func testProposeSpaceOnAPlacedMeetingIsRefused() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let a = try db.createSpace(name: "QA Space A"), b = try db.createSpace(name: "QA Space B")
        let rig = try rig(db); defer { rig.stop() }
        _ = try await call(rig, "update_meeting", ["meeting": first.uuidString, "space": a.name])
        let refused = await failure {
            try await self.call(rig, "update_meeting", ["meeting": first.uuidString, "proposeSpace": b.name, "proposeReason": "Looks like B"])
        }
        XCTAssertEqual(refused["code"] as? String, "invalid_request")
        XCTAssertTrue((refused["message"] as? String ?? "").contains("pass space"), refused["message"] as? String ?? "")
        let meeting = try await call(rig, "get_meeting", ["meeting": first.uuidString])
        XCTAssertNil(meeting["spaceProposal"])
        let proposals = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM cardSpaceProposals") }
        XCTAssertEqual(proposals, 0, "nothing hidden is stored")
        // Back in the Inbox, a proposal works and is visible.
        _ = try await call(rig, "update_meeting", ["meeting": first.uuidString, "space": "none"])
        let proposed = try await call(rig, "update_meeting", ["meeting": first.uuidString, "proposeSpace": b.name, "proposeReason": "Looks like B"])
        XCTAssertEqual(((proposed["spaceProposal"] as? [String: Any])?["space"] as? [String: Any])?["name"] as? String, b.name)

        let uuidName = await failure { try await self.call(rig, "save_space", ["name": b.id.uuidString.lowercased()]) }
        XCTAssertEqual(uuidName["code"] as? String, "invalid_request")
        XCTAssertThrowsError(try db.createSpace(name: UUID().uuidString))
    }

    // MARK: Live events resolve in every meeting read

    func testLiveEventResolvesInTranscriptDocumentsAndPromises() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db, events: [peopleEvent("live-1", now.addingTimeInterval(2 * 86_400), title: "QA Live Sync", participants: [])])
        defer { rig.stop() }
        let upcoming = try await call(rig, "list_meetings", ["when": "upcoming"])
        let id = try XCTUnwrap((upcoming["meetings"] as? [[String: Any]])?.first?["id"] as? String)
        let meeting = try await call(rig, "get_meeting", ["meeting": id])
        XCTAssertEqual(meeting["title"] as? String, "QA Live Sync")
        let transcript = try await call(rig, "get_transcript", ["meeting": id])
        XCTAssertEqual(transcript["text"] as? String, ""); XCTAssertNil(transcript["nextCursor"])
        let byTitle = try await call(rig, "get_transcript", ["meeting": "QA Live Sync"])
        XCTAssertEqual(byTitle["text"] as? String, "")
        let documents = try await call(rig, "list_documents", ["meeting": id])
        XCTAssertEqual((documents["documents"] as? [Any])?.count, 0)
        let promises = try await call(rig, "list_promises", ["meeting": id])
        XCTAssertEqual((promises["promises"] as? [Any])?.count, 0)
        for tool in ["get_transcript", "list_documents", "list_promises"] {
            let missing = await failure { try await self.call(rig, tool, ["meeting": UUID().uuidString]) }
            XCTAssertEqual(missing["code"] as? String, "meeting_not_found", tool)
        }
    }

    // MARK: save_link

    func testSaveLinkNamesTheFieldAndReturnsTheExistingLink() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let rig = try rig(db); defer { rig.stop() }
        let long = await failure {
            try await self.call(rig, "save_link", ["meeting": first.uuidString, "url": "https://example.com/t", "title": String(repeating: "t", count: 300)])
        }
        XCTAssertEqual(long["code"] as? String, "invalid_request"); XCTAssertTrue((long["message"] as? String ?? "").hasPrefix("title"))
        let url = await failure {
            try await self.call(rig, "save_link", ["meeting": first.uuidString, "url": "https://example.com/" + String(repeating: "u", count: 2100)])
        }
        XCTAssertTrue((url["message"] as? String ?? "").hasPrefix("url"), url["message"] as? String ?? "")
        let newline = await failure {
            try await self.call(rig, "save_link", ["meeting": first.uuidString, "url": "https://example.com/n", "title": "line1\nline2"])
        }
        XCTAssertEqual(newline["code"] as? String, "invalid_request")
        XCTAssertTrue(try db.links(for: first).isEmpty)

        let a = try await call(rig, "save_link", ["meeting": first.uuidString, "url": "https://example.com/a"])
        let b = try await call(rig, "save_link", ["meeting": first.uuidString, "url": "https://example.com/b"])
        let exists = await failure { try await self.call(rig, "save_link", ["id": try XCTUnwrap(b["id"] as? String), "url": "https://example.com/a/"]) }
        XCTAssertEqual(exists["code"] as? String, "link_exists")
        XCTAssertEqual(exists["id"] as? String, a["id"] as? String)
        XCTAssertEqual(NoteLinkEditor.message(for: NoteLinkError.exists(UUID())), "This link is already in this meeting")
    }

    // MARK: Upcoming cursors work in any helper process

    func testUpcomingCursorWorksInAnotherHelperProcess() async throws {
        let db = try MeetDatabase(url: nil)
        let events = (1...5).map { peopleEvent("u\($0)", now.addingTimeInterval(Double($0) * 3600), title: "Upcoming \($0)", participants: []) }
        let rig = try rig(db, events: events); defer { rig.stop() }
        let page = try await call(rig, "list_meetings", ["when": "upcoming", "limit": 2])
        let cursor = try XCTUnwrap(page["cursor"] as? String)
        var titles = (page["meetings"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
        // A second helper (another process in production) continues the same list.
        let other = server(db, rig.directory)
        var next: String? = cursor
        while let current = next {
            let result = try await call(other, "list_meetings", ["when": "upcoming", "limit": 2, "cursor": current])
            titles += (result["meetings"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
            next = result["cursor"] as? String
        }
        XCTAssertEqual(titles, (1...5).map { "Upcoming \($0)" })
        let changed = await failure { try await self.call(other, "list_meetings", ["when": "upcoming", "limit": 2, "query": "x", "cursor": cursor]) }
        XCTAssertTrue((changed["message"] as? String ?? "").contains("other filters"))
    }

    // MARK: iconColor

    func testIconColorIsCheckedFirstAndRecolorsALucideIconAlone() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let rig = try rig(db); defer { rig.stop() }
        let pink = await failure { try await self.call(rig, "update_meeting", ["meeting": first.uuidString, "iconColor": "pink"]) }
        XCTAssertTrue((pink["message"] as? String ?? "").contains("Unknown iconColor pink"), pink["message"] as? String ?? "")
        let none = await failure { try await self.call(rig, "update_meeting", ["meeting": first.uuidString, "iconColor": "red"]) }
        XCTAssertTrue((none["message"] as? String ?? "").contains("has none"), none["message"] as? String ?? "")
        _ = try await call(rig, "update_meeting", ["meeting": first.uuidString, "icon": "calendar"])
        let recolored = try await call(rig, "update_meeting", ["meeting": first.uuidString, "iconColor": "red"])
        XCTAssertEqual(recolored["icon"] as? String, "calendar"); XCTAssertEqual(recolored["iconColor"] as? String, "red")
        // save_document still takes iconColor only with icon, now with the right reason.
        let document = await failure { try await self.call(rig, "save_document", ["meeting": first.uuidString, "title": "Doc", "iconColor": "red"]) }
        XCTAssertTrue((document["message"] as? String ?? "").contains("together with icon"))
    }

    // MARK: Hints that can work

    func testAmbiguousAndDateMessagesNameWhatToPass() async throws {
        let db = try MeetDatabase(url: nil)
        let day = calendarDate("2026-11-20T09:00:00Z")
        _ = try XCTUnwrap(db.save(recording: PlaudRecording(id: "twin-1", name: "Weekly", start: day, duration: 60), transcript: "a"))
        _ = try XCTUnwrap(db.save(recording: PlaudRecording(id: "twin-2", name: "Weekly", start: day.addingTimeInterval(600), duration: 60), transcript: "b"))
        let rig = try rig(db); defer { rig.stop() }
        let same = await failure { try await self.call(rig, "get_meeting", ["meeting": "Weekly"]) }
        let message = same["message"] as? String ?? ""
        XCTAssertTrue(message.contains("Pass one of these ids:"), message); XCTAssertFalse(message.contains("date"), message)

        let from = await failure { try await self.call(rig, "list_meetings", ["from": "2026-02-30"]) }
        XCTAssertTrue((from["message"] as? String ?? "").hasPrefix("Pass from"), from["message"] as? String ?? "")
        let hours = await failure { try await self.call(rig, "list_meetings", ["from": "-PT5H"]) }
        XCTAssertTrue((hours["message"] as? String ?? "").contains("-P7D"))
        let past = await failure { try await self.call(rig, "list_meetings", ["when": "upcoming", "from": "2026-11-01", "to": "2026-11-05"]) }
        XCTAssertTrue((past["message"] as? String ?? "").contains("ends before now"), past["message"] as? String ?? "")
        let far = await failure { try await self.call(rig, "list_meetings", ["when": "upcoming", "to": "2027-03-01"]) }
        XCTAssertTrue((far["message"] as? String ?? "").contains("at most 30 days"))
        let future = await failure { try await self.call(rig, "list_meetings", ["from": "2099-12-31"]) }
        XCTAssertTrue((future["message"] as? String ?? "").contains("defaults to now"))
    }

    // MARK: save_promise

    func testPromiseQuoteIsCheckedOnCreateAndPersonIsOneOfTwo() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let rig = try rig(db); defer { rig.stop() }
        let base: [String: Any] = ["title": "Send table", "direction": "owed", "personName": "Kevin", "meeting": first.uuidString]
        var wrong = base; wrong["quote"] = "never said this"; wrong["at"] = 39
        let refused = await failure { try await self.call(rig, "save_promise", wrong) }
        XCTAssertEqual(refused["code"] as? String, "invalid_request"); XCTAssertTrue((refused["message"] as? String ?? "").contains("get_transcript"))
        var noAt = base; noAt["quote"] = "Я пришлю таблицу расходов на ремонт"
        let missing = await failure { try await self.call(rig, "save_promise", noAt) }
        XCTAssertTrue((missing["message"] as? String ?? "").contains("Pass at with quote"))
        var right = noAt; right["at"] = "0:40"
        let created = try await call(rig, "save_promise", right)
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertTrue(try db.allPromisesCount() == 1)

        let person = try db.savePerson(email: "kevin@example.com", PersonChanges(name: "Kevin Card")).person
        let both = await failure {
            try await self.call(rig, "save_promise", ["title": "X", "direction": "owe", "person": person.id.uuidString, "personName": "Bob"])
        }
        XCTAssertEqual(both["code"] as? String, "invalid_request")
    }

    // MARK: save_document revision

    func testFutureRevisionIsAWrongValueNotAConflict() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let document = try db.createDocument(meeting: first.uuidString, title: "Brief", body: "text")
        let rig = try rig(db); defer { rig.stop() }
        let future = await failure {
            try await self.call(rig, "save_document", ["id": document.id.uuidString, "content": "future", "revision": document.revision + 100])
        }
        XCTAssertEqual(future["code"] as? String, "invalid_request")
        XCTAssertTrue((future["message"] as? String ?? "").contains("at revision \(document.revision)"), future["message"] as? String ?? "")
        let patch = await failure {
            try await self.call(rig, "save_document", ["id": document.id.uuidString, "patch": [["op": "append", "text": "x"]], "revision": document.revision + 1])
        }
        XCTAssertEqual(patch["code"] as? String, "invalid_request")
    }

    // MARK: save_notes and live events match the description

    func testSaveNotesDescriptionMatchesItsLiveEventBehaviour() {
        let tool = MeetMCPServer.tools.first { $0["name"] as? String == "save_notes" }
        let description = tool?["description"] as? String ?? ""
        XCTAssertFalse(description.contains("does not create meetings"))
        XCTAssertTrue(description.contains("live calendar event"))
        XCTAssertTrue(MeetMCPServer.instructions.contains("update_meeting, save_notes, save_document and save_promise store a live event"))
    }

    // MARK: The owner never reads agent wording

    func testSpacesOwnerMessagesNeverEchoAgentText() {
        let cases: [(Error, String)] = [
            (SpaceError.invalid("resources.title must be one line of at most 200 characters."), "Keep the resource title to one line of at most 200 characters."),
            (SpaceError.invalid("Pass every space exactly once."), "The spaces changed in the meantime. Try again."),
            (SpaceError.invalid("A space has at most \(SpaceFieldLimit.resources) resources."), "A space holds at most \(SpaceFieldLimit.resources) resources."),
            (SpaceError.invalid("Something new from the data layer."), "Not saved. Check the text and try again."),
            (MeetReadError.notFound, "This meeting is no longer in Since.")
        ]
        for (error, expected) in cases {
            XCTAssertEqual(SpacesStoreError.owner(error), .rejected(expected))
        }
        for (error, expected) in [(CompanyError.invalid("gmail.com is a personal mailbox domain and doesn't identify a company."), "A personal email domain can't identify a company."),
                                  (CompanyError.invalid("“acme” is not a domain."), "Enter an email domain, like acme.com."),
                                  (CompanyError.invalid("A company without domains needs a name."), "A company without a domain needs a name.")] {
            XCTAssertEqual(CompaniesStoreError.owner(error), .rejected(expected))
        }
    }
}

private extension MeetDatabase {
    func allPromisesCount() throws -> Int { try writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM promises") ?? 0 } }
}
