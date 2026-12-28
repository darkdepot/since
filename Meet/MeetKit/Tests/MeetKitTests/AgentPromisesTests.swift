import XCTest
import GRDB
@testable import MeetKit

/// Meet Promises MCP: list_promises, get_promise, save_promise
/// through the helper, the socket and the app.
@MainActor final class AgentPromisesTests: XCTestCase {
    private let now = calendarDate("2026-11-20T08:00:00Z")

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase, agent: String? = "Dot") throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pr-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: agent),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }

    func testToolsAnnotationsChannelAndInstructions() {
        let tools = Dictionary(uniqueKeysWithValues: MeetMCPServer.tools.map { ($0["name"] as! String, $0) })
        for name in ["list_promises", "get_promise"] {
            XCTAssertEqual((tools[name]?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true, name)
        }
        let save = tools["save_promise"]?["annotations"] as? [String: Any]
        XCTAssertEqual(save?["readOnlyHint"] as? Bool, false); XCTAssertEqual(save?["destructiveHint"] as? Bool, false)
        XCTAssertNil(tools["delete_promise"], "agents never delete promises")
        XCTAssertTrue(AgentChannel.isWrite(["operation": "save_promise"]))
        XCTAssertEqual(AgentChannel.version, 6, "6 since Meet Spaces")
        for text in ["list_promises", "save_promise", "mention", "proof", "reason"] { XCTAssertTrue(MeetMCPServer.instructions.contains(text), text) }
        XCTAssertLessThanOrEqual(MeetMCPServer.instructions.unicodeScalars.count, 4096)
        XCTAssertTrue(AgentChannelError.unknownWriteOutcome(for: "save_promise").message.contains("list_promises"))
    }

    func testAgentNameComesFromArgumentThenClientInfoThenDefault() throws {
        XCTAssertEqual(MeetMCPServer.agentArgument(["since-mcp", "--agent", "Dot"]), "Dot")
        XCTAssertEqual(MeetMCPServer.agentArgument(["since-mcp", "--agent=Claude"]), "Claude")
        XCTAssertNil(MeetMCPServer.agentArgument(["since-mcp", "--ping-app"]))
        XCTAssertNil(MeetMCPServer.agentArgument(["since-mcp", "--agent"]))
        let db = try MeetDatabase(url: nil)
        let plain = MeetMCPServer(database: db)
        XCTAssertEqual(plain.agentName, "Agent")
        _ = plain.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code","version":"2.1"}}}"#)
        XCTAssertEqual(plain.agentName, "claude-code")
        let pinned = MeetMCPServer(database: db, agentName: "Dot")
        _ = pinned.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-mcp-client"}}}"#)
        XCTAssertEqual(pinned.agentName, "Dot", "--agent wins over clientInfo")
        XCTAssertEqual(PromiseActor.agentName(String(repeating: "x", count: 60)).count, 40)
        XCTAssertEqual(PromiseActor.agentName("  \n "), "Agent")
    }

    func testFullPromiseFlowThroughTheSocket() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try PromisesTests.recordings(db)
        let kevin = try db.savePerson(email: "kevin@example.com", PersonChanges(name: "Кевин")).person
        let rig = try rig(db); defer { rig.stop() }

        // Create with a real quote; at as a transcript timecode.
        let args: [String: Any] = ["title": "Кевин: таблица расходов на ремонт", "direction": "owed", "person": "kevin@example.com",
                                   "meeting": first.uuidString, "quote": "Я пришлю таблицу расходов на ремонт", "at": "0:40",
                                   "due": "2026-11-14", "dueText": "до пятницы"]
        let created = try await call(rig, "save_promise", args)
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual(created["status"] as? String, "New")
        XCTAssertEqual(created["stage"] as? String, "triage")
        XCTAssertEqual((created["person"] as? [String: Any])?["id"] as? String, kevin.id.uuidString)
        XCTAssertEqual(created["quoteSpeaker"] as? String, "Кевин")
        let id = try XCTUnwrap(created["id"] as? String)
        let repeated = try await call(rig, "save_promise", args)
        XCTAssertEqual(repeated["created"] as? Bool, false); XCTAssertEqual(repeated["id"] as? String, id)
        let owe = try await call(rig, "save_promise", ["title": "Выслать Лоре приглашение", "direction": "owe", "personName": "Лора",
                                                        "meeting": "Ремонт кухни", "quote": "вышлю приглашение на ужин", "at": 70])
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["title": "X", "direction": "owe", "personName": "Лора", "status": "todo"]) }
        await assertCode("person_not_found") { try await self.call(rig, "save_promise", ["title": "X", "direction": "owe", "person": "nobody@example.com"]) }
        XCTAssertEqual(try db.promises().count, 2)

        // list_promises by tab-like filters and by person.
        func ids(_ args: [String: Any]) async throws -> [String] {
            (try await call(rig, "list_promises", args)["promises"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        }
        let all = try await ids([:])
        XCTAssertEqual(all, [id, owe["id"] as! String], "dated first")
        let ids1 = try await ids(["direction": "owe"])
        XCTAssertEqual(ids1, [owe["id"] as! String])
        let ids2 = try await ids(["direction": "owed", "status": "open"])
        XCTAssertEqual(ids2, [id])
        let ids3 = try await ids(["person": "Кевин"])
        XCTAssertEqual(ids3, [id])
        let ids4 = try await ids(["person": "Лора"])
        XCTAssertEqual(ids4, [owe["id"] as! String], "a name without a card matches personName")
        let ids5 = try await ids(["meeting": first.uuidString, "query": "приглашение"])
        XCTAssertEqual(ids5, [owe["id"] as! String])
        let page = try await call(rig, "list_promises", ["limit": 1])
        XCTAssertEqual(page["hasNextPage"] as? Bool, true)
        let next = try await call(rig, "list_promises", ["limit": 1, "cursor": try XCTUnwrap(page["cursor"] as? String)])
        XCTAssertEqual((next["promises"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [owe["id"] as! String])
        let owedList = try await call(rig, "list_promises", ["direction": "owed"])
        let row = try XCTUnwrap((owedList["promises"] as? [[String: Any]])?.first)
        XCTAssertEqual((row["meeting"] as? [String: Any])?["title"] as? String, "Ремонт кухни")
        XCTAssertEqual(row["due"] as? String, "2026-11-14")

        // get_promise with anchor and the agent's name in history.
        let detail = try await call(rig, "get_promise", ["id": id])
        let anchor = try XCTUnwrap(detail["anchor"] as? [String: Any])
        XCTAssertEqual(anchor["utterance"] as? Int, 1); XCTAssertEqual(anchor["timecode"] as? String, "0:40"); XCTAssertEqual(anchor["quoteFound"] as? Bool, true)
        XCTAssertEqual((detail["events"] as? [[String: Any]])?.first?["by"] as? String, "Dot")
        XCTAssertEqual(detail["timecode"] as? String, "0:40")

        // No proof or a foreign quote: refused.
        await assertCode("proof_required") { try await self.call(rig, "save_promise", ["id": id, "status": "done"]) }
        await assertCode("proof_required") {
            try await self.call(rig, "save_promise", ["id": id, "status": "done", "proof": ["quote": "я уже скинул данные в облако вчера", "at": 40]])
        }
        XCTAssertEqual(try db.promise(UUID(uuidString: id)!)?.promise.status, .new)
        // A real line of the next meeting closes it; the owner reopens; the same proof is refused.
        let proof: [String: Any] = ["meeting": "Ремонт кухни: продолжение", "quote": "Кевин уже скинул данные в облако", "at": "5:03"]
        let done = try await call(rig, "save_promise", ["id": id, "status": "done", "proof": proof])
        XCTAssertEqual(done["status"] as? String, "Done")
        let closure = try XCTUnwrap(done["closure"] as? [String: Any])
        XCTAssertEqual(closure["by"] as? String, "Dot")
        XCTAssertEqual((closure["proof"] as? [String: Any])?["quote"] as? String, "Кевин уже скинул данные в облако")
        XCTAssertEqual(((closure["proof"] as? [String: Any])?["meeting"] as? [String: Any])?["id"] as? String, second.uuidString)
        let repeatedClose = try await call(rig, "save_promise", ["id": id, "status": "done", "proof": proof])
        XCTAssertEqual(repeatedClose["status"] as? String, "Done", "repeating the close while done is a no-op")
        XCTAssertEqual(try db.reopenPromise(UUID(uuidString: id)!).status, .new)
        await assertCode("proof_reused") { try await self.call(rig, "save_promise", ["id": id, "status": "done", "proof": proof]) }
        let byLink = try await call(rig, "save_promise", ["id": id, "status": "done", "proof": ["url": "https://linear.app/acme/issue/I-301"]])
        XCTAssertEqual(byLink["status"] as? String, "Done")
        XCTAssertEqual((byLink["links"] as? [[String: Any]])?.first?["url"] as? String, "https://linear.app/acme/issue/I-301")

        // Cancel needs a reason.
        let oweID = try XCTUnwrap(owe["id"] as? String)
        await assertCode("reason_required") { try await self.call(rig, "save_promise", ["id": oweID, "status": "canceled"]) }
        let canceled = try await call(rig, "save_promise", ["id": oweID, "status": "canceled", "reason": "Демо отменили"])
        XCTAssertEqual((canceled["closure"] as? [String: Any])?["reason"] as? String, "Демо отменили")

        // The same promise at a new meeting joins the history; the closed status stays.
        let mentioned = try await call(rig, "save_promise", ["id": id, "mention": ["meeting": second.uuidString, "quote": "Таблицу расходов на ремонт я пришлю", "at": 12]])
        XCTAssertEqual(mentioned["status"] as? String, "Done"); XCTAssertEqual(mentioned["created"] as? Bool, false)
        let reread = try await call(rig, "get_promise", ["id": id])
        let history = try XCTUnwrap(reread["events"] as? [[String: Any]])
        let mention = try XCTUnwrap(history.first { $0["kind"] as? String == "mention" })
        XCTAssertEqual((mention["meeting"] as? [String: Any])?["title"] as? String, "Ремонт кухни: продолжение")
        XCTAssertEqual(mention["by"] as? String, "Dot")
        XCTAssertEqual(try db.promises().count, 2, "no duplicates appeared")

        // Fields: one event each; empty clears; null is invalid; quote only at create.
        let edited = try await call(rig, "save_promise", ["id": oweID, "dueText": "", "description": "Через Лору"])
        XCTAssertNil(edited["dueText"]); XCTAssertEqual(edited["description"] as? String, "Через Лору")
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["id": oweID, "title": NSNull()]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["id": oweID, "quote": "x", "at": 1]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["id": oweID]) }
        await assertCode("promise_not_found") { try await self.call(rig, "get_promise", ["id": UUID().uuidString]) }
    }

    func testReadsWorkAndWritesNeedRunningMeet() async throws {
        let db = try MeetDatabase(url: nil)
        let promise = try db.createPromise(PromiseDraft(title: "Closed app read", direction: .owe, personName: "Лора")).promise
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        let list = try await Task.detached { try server.call("list_promises", [:]) }.value
        XCTAssertEqual((list["promises"] as? [[String: Any]])?.count, 1)
        await assertCode("open_since") {
            try await Task.detached { try server.call("save_promise", ["id": promise.id.uuidString, "status": "todo"]) }.value
        }
        XCTAssertEqual(try db.promise(promise.id)?.promise.status, .new)
    }

    func testPersonFilterMatchesCardAndNameOnlyPromises() async throws {
        let db = try MeetDatabase(url: nil)
        let ira = try db.savePerson(email: "emma@example.com", PersonChanges(name: "Эмма")).person
        let byCard = try db.createPromise(PromiseDraft(title: "Repo", direction: .owe, personID: ira.id)).promise.id
        let byName = try db.createPromise(PromiseDraft(title: "Bank data", direction: .owe, personName: "Эмма")).promise.id
        _ = try db.createPromise(PromiseDraft(title: "Other", direction: .owe, personName: "Лора"))
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        for person in ["Эмма", "emma@example.com", ira.id.uuidString] {
            let list = try await Task.detached { try server.call("list_promises", ["person": person]) }.value
            XCTAssertEqual(Set((list["promises"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }),
                           [byCard.uuidString, byName.uuidString], person)
        }
    }

    func testAgentWithoutNameIsWrittenAsAgent() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db, agent: nil); defer { rig.stop() }
        let saved = try await call(rig, "save_promise", ["title": "Без имени", "direction": "owe", "personName": "Эмма"])
        let id = try XCTUnwrap(saved["id"] as? String)
        XCTAssertEqual(try db.promise(UUID(uuidString: id)!)?.events.first?.agent, "Agent")
    }
}
