import XCTest
import GRDB
@testable import MeetKit

/// Settings › Promise statuses: Linear-style statuses by stage, the v17 migration, the
/// app model (both stores) and the MCP read and write paths.
@MainActor final class PromiseStatusesTests: XCTestCase {
    private let now = calendarDate("2026-11-20T08:00:00Z")

    // MARK: Order

    func testDefaultsAreSeededInStageOrderWithTodoAsDefault() throws {
        let db = try MeetDatabase(url: nil)
        let statuses = try db.promiseStatuses()
        XCTAssertEqual(statuses.map(\.name), ["New", "Backlog", "Todo", "In Progress", "Done", "Canceled"])
        XCTAssertEqual(statuses.map(\.stage), PromiseStage.allCases)
        XCTAssertEqual(statuses.map(\.id), ["new", "backlog", "todo", "in_progress", "done", "canceled"])
        XCTAssertEqual(statuses.defaultStatus?.id, "todo")
        XCTAssertEqual(statuses.first { $0.id == "new" }?.description, "Agent found it in a meeting, not reviewed yet")
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT strict FROM pragma_table_list WHERE name = 'promiseStatuses'") }, 1)
    }

    func testListsGroupByStageThenPositionInBothStores() throws {
        let db = try MeetDatabase(url: nil)
        let waiting = try db.addPromiseStatus(stage: .started, name: "Waiting")
        for (title, status) in [("started", PromiseStatus.inProgress), ("todo", .todo), ("triage", .new), ("backlog", .backlog), ("waiting", waiting)] {
            try db.createPromise(PromiseDraft(title: title, status: status, direction: .owe, personName: "Alex"))
        }
        let model = PromisesModel(store: DatabasePromisesStore(database: db), now: { self.now })
        XCTAssertEqual(model.groups.flatMap(\.promises).map(\.title), ["triage", "backlog", "todo", "started", "waiting"])
        XCTAssertEqual(model.statuses.map(\.name), ["New", "Backlog", "Todo", "In Progress", "Waiting", "Done", "Canceled"])
        model.moveStatus(waiting.id, to: 0)
        XCTAssertEqual(model.statuses.map(\.name), ["New", "Backlog", "Todo", "Waiting", "In Progress", "Done", "Canceled"])
        XCTAssertEqual(model.groups.flatMap(\.promises).map(\.title), ["triage", "backlog", "todo", "waiting", "started"])

        // The in-memory store (previews, tests) follows the same order.
        let memory = PromisesModel(store: InMemoryPromisesStore(promises: [
            Promise(title: "b", status: .inProgress, direction: .owe, personName: "Alex", createdAt: now),
            Promise(title: "a", status: .backlog, direction: .owe, personName: "Alex", createdAt: now)
        ]), now: { self.now })
        XCTAssertEqual(memory.groups.flatMap(\.promises).map(\.title), ["a", "b"])
    }

    // MARK: Add, rename, colour, description

    func testAddPutsAUniqueNameAtTheEndOfTheStage() throws {
        let db = try MeetDatabase(url: nil)
        let first = try db.addPromiseStatus(stage: .unstarted)
        let second = try db.addPromiseStatus(stage: .unstarted)
        XCTAssertEqual([first.name, second.name], ["New status", "New status 2"])
        XCTAssertEqual([first.position, second.position], [1, 2])
        XCTAssertEqual(try db.promiseStatuses().ordered.filter { $0.stage == .unstarted }.map(\.name), ["Todo", "New status", "New status 2"])
        XCTAssertFalse(first.isDefault)
    }

    func testRenameColorAndDescription() throws {
        let db = try MeetDatabase(url: nil)
        let renamed = try db.updatePromiseStatus("todo", name: "  Planned ", color: "#4CB782", description: "Agreed, not started")
        XCTAssertEqual(renamed.name, "Planned"); XCTAssertEqual(renamed.hex, "#4cb782"); XCTAssertEqual(renamed.description, "Agreed, not started")
        let promise = try db.createPromise(PromiseDraft(title: "Send deck", status: .todo, direction: .owe, personName: "Alex")).promise
        XCTAssertEqual(promise.status.name, "Planned", "promises read the current status row")
        XCTAssertThrowsError(try db.updatePromiseStatus("todo", name: "done")) { XCTAssertEqual($0 as? PromiseStatusError, .nameTaken("done")) }
        XCTAssertThrowsError(try db.updatePromiseStatus("todo", name: "  ")) { XCTAssertEqual($0 as? PromiseStatusError, .emptyName) }
        XCTAssertThrowsError(try db.updatePromiseStatus("todo", color: "green"))
        XCTAssertEqual(try db.updatePromiseStatus("todo", color: "").hex, "", "empty restores the stage colour")
        XCTAssertThrowsError(try db.updatePromiseStatus("nope", name: "X")) { XCTAssertEqual($0 as? PromiseStatusError, .notFound) }
    }

    func testRenameStatusReportsRefusalKeepsDatabaseNameAndClearsErrorOnSuccess() throws {
        let db = try MeetDatabase(url: nil)
        let model = PromisesModel(store: DatabasePromisesStore(database: db), now: { self.now })
        XCTAssertFalse(model.renameStatus("todo", to: "Backlog"))
        XCTAssertEqual(try db.promiseStatuses().first { $0.id == "todo" }?.name, "Todo")
        XCTAssertEqual(model.statusError, "A status named “Backlog” already exists.")
        XCTAssertEqual(model.statusRenameErrorID, "todo")

        XCTAssertFalse(model.renameStatus("todo", to: "   "))
        XCTAssertEqual(try db.promiseStatuses().first { $0.id == "todo" }?.name, "Todo")
        XCTAssertEqual(model.statusError, "A status needs a name.")
        XCTAssertEqual(model.statusRenameErrorID, "todo")

        XCTAssertTrue(model.renameStatus("todo", to: "Planned"))
        XCTAssertEqual(try db.promiseStatuses().first { $0.id == "todo" }?.name, "Planned")
        XCTAssertNil(model.statusError)
        XCTAssertNil(model.statusRenameErrorID)
    }

    // MARK: Reorder

    func testMoveRenumbersOnlyItsStageAndClamps() throws {
        let db = try MeetDatabase(url: nil)
        let a = try db.addPromiseStatus(stage: .backlog, name: "Someday")
        let b = try db.addPromiseStatus(stage: .backlog, name: "Ideas")
        try db.movePromiseStatus(b.id, to: 0)
        XCTAssertEqual(try db.promiseStatuses().ordered.filter { $0.stage == .backlog }.map(\.name), ["Ideas", "Backlog", "Someday"])
        try db.movePromiseStatus(b.id, to: 99)
        XCTAssertEqual(try db.promiseStatuses().ordered.filter { $0.stage == .backlog }.map(\.name), ["Backlog", "Someday", "Ideas"])
        XCTAssertEqual(try db.promiseStatuses().ordered.filter { $0.stage == .backlog }.map(\.position), [0, 1, 2])
        XCTAssertEqual(try db.promiseStatuses().ordered.map(\.stage).filter { $0 != .backlog }, [.triage, .unstarted, .started, .completed, .canceled])
        _ = a
    }

    // MARK: Delete with reassignment

    func testDeleteMovesPromisesWithHistoryAndKeepsAStageNonEmpty() throws {
        let db = try MeetDatabase(url: nil)
        let waiting = try db.addPromiseStatus(stage: .started, name: "Waiting")
        let open = try db.createPromise(PromiseDraft(title: "Open", status: waiting, direction: .owe, personName: "Alex")).promise
        let other = try db.createPromise(PromiseDraft(title: "Other", status: .todo, direction: .owe, personName: "Alex")).promise
        XCTAssertEqual(try db.promiseStatusCounts()[waiting.id], 1)

        try db.deletePromiseStatus(waiting.id, movingTo: "in_progress", at: now)
        XCTAssertEqual(try db.promise(open.id)?.promise.status.id, "in_progress")
        XCTAssertEqual(try db.promise(other.id)?.promise.status.id, "todo")
        XCTAssertFalse(try db.promiseStatuses().ordered.contains { $0.id == waiting.id })
        let last = try XCTUnwrap(try db.promise(open.id)?.events.last)
        XCTAssertEqual([last.kind.rawValue, last.oldValue, last.newValue], ["status", waiting.id, "in_progress"])

        // History still names the deleted status.
        let model = PromisesModel(store: DatabasePromisesStore(database: db), now: { self.now })
        let line = try XCTUnwrap(model.activity(try XCTUnwrap(model.store.promise(id: open.id))).last)
        XCTAssertEqual(line.text, "changed status from Waiting to In Progress")

        XCTAssertThrowsError(try db.deletePromiseStatus("in_progress", movingTo: "todo")) {
            XCTAssertEqual($0 as? PromiseStatusError, .lastInStage(.started))
        }
        XCTAssertThrowsError(try db.deletePromiseStatus("todo", movingTo: "new")) { XCTAssertEqual($0 as? PromiseStatusError, .lastInStage(.unstarted)) }
        let planned = try db.addPromiseStatus(stage: .unstarted, name: "Planned")
        XCTAssertThrowsError(try db.deletePromiseStatus("todo", movingTo: planned.id)) { XCTAssertEqual($0 as? PromiseStatusError, .deletingDefault) }
        XCTAssertThrowsError(try db.deletePromiseStatus(planned.id, movingTo: planned.id))

        // Into a closed status: the promise closes.
        let wontDo = try db.addPromiseStatus(stage: .canceled, name: "Won't do")
        let dropped = try db.createPromise(PromiseDraft(title: "Dropped", status: wontDo, direction: .owe, personName: "Alex")).promise
        try db.deletePromiseStatus(wontDo.id, movingTo: "backlog", at: now)
        let moved = try XCTUnwrap(try db.promise(dropped.id)?.promise)
        XCTAssertEqual(moved.status.id, "backlog"); XCTAssertNil(moved.closedAt)
    }

    func testInMemoryStoreDeletesAndReassigns() throws {
        let promise = Promise(title: "x", status: .inProgress, direction: .owe, personName: "Alex", createdAt: now)
        let model = PromisesModel(store: InMemoryPromisesStore(promises: [promise], now: { self.now }), now: { self.now })
        let waiting = try XCTUnwrap(model.addStatus(in: .started))
        model.renameStatus(waiting.id, to: "Waiting")
        model.deleteStatus("in_progress", movingTo: waiting.id)
        XCTAssertNil(model.statusError)
        XCTAssertEqual(model.store.promise(id: promise.id)?.status.name, "Waiting")
        XCTAssertEqual(model.statuses(in: .started).map(\.name), ["Waiting"])
        model.deleteStatus(waiting.id, movingTo: "todo")
        XCTAssertEqual(model.statusError, "Started needs at least one status.")
    }

    // MARK: Default for new promises

    func testDefaultStatusStartsNewOwnerPromisesAndReopen() throws {
        let db = try MeetDatabase(url: nil)
        let model = PromisesModel(store: DatabasePromisesStore(database: db), now: { self.now })
        model.startNew()
        XCTAssertEqual(model.draft?.status.id, "todo")
        model.makeDefaultStatus("backlog")
        XCTAssertEqual(try db.promiseStatuses().defaultStatus?.id, "backlog")
        XCTAssertEqual(try db.promiseStatuses().filter(\.isDefault).count, 1)
        model.startNew(); model.draft?.title = "Plan"; model.draft?.personName = "Alex"
        XCTAssertEqual(model.draft?.status.id, "backlog")
        let created = try XCTUnwrap(model.createDraft())
        XCTAssertEqual(created.status.id, "backlog")
        model.makeDefaultStatus("done")
        XCTAssertEqual(model.statusError, PromiseStatusError.closedDefault.localizedDescription)
        XCTAssertEqual(try db.promiseStatuses().defaultStatus?.id, "backlog")

        // Reopen goes back to the status before the close, or to the default when it was deleted.
        let doing = try db.addPromiseStatus(stage: .started, name: "Doing")
        let promise = try db.createPromise(PromiseDraft(title: "Ship", status: doing, direction: .owe, personName: "Alex")).promise
        try db.setPromiseStatus(promise.id, .done)
        XCTAssertEqual(try db.reopenPromise(promise.id).status.id, doing.id)
        try db.setPromiseStatus(promise.id, .done)
        try db.deletePromiseStatus(doing.id, movingTo: "in_progress")
        XCTAssertEqual(try db.reopenPromise(promise.id).status.id, "backlog")
    }

    // MARK: Migration

    func testMigrationSeedsDefaultsAndMapsExistingStatuses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("statuses-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("meet.sqlite")
        let raw = ["new", "todo", "in_progress", "backlog", "done", "canceled", "unknown"]
        do {
            let writer = try DatabaseQueue(path: url.path)
            try MeetDatabase.migrator.migrate(writer, upTo: "v16-promise-comments")
            try writer.write { db in
                for status in raw {
                    try db.execute(sql: "INSERT INTO promises(id, title, status, direction, personName, createdAt, updatedAt) VALUES (?, ?, ?, 'owe', 'Alex', 't', 't')",
                                   arguments: [UUID().uuidString, status, status])
                }
            }
        }
        let db = try MeetDatabase(url: url)
        let rows = try db.promises()
        XCTAssertEqual(rows.count, raw.count, "every promise reads through its status")
        let byTitle = Dictionary(uniqueKeysWithValues: rows.map { ($0.promise.title, $0.promise.status) })
        XCTAssertEqual(byTitle["new"]?.stage, .triage); XCTAssertEqual(byTitle["backlog"]?.stage, .backlog)
        XCTAssertEqual(byTitle["todo"]?.name, "Todo"); XCTAssertEqual(byTitle["in_progress"]?.name, "In Progress")
        XCTAssertEqual(byTitle["done"]?.stage, .completed); XCTAssertEqual(byTitle["canceled"]?.stage, .canceled)
        XCTAssertEqual(byTitle["unknown"]?.id, "todo", "an unknown value becomes the default")
    }

    // MARK: MCP read and write

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ps-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: "Dot"),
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

    func testMCPListsStatusesAndReadsCustomOnes() async throws {
        let db = try MeetDatabase(url: nil)
        let waiting = try db.addPromiseStatus(stage: .started, name: "Waiting")
        _ = try db.updatePromiseStatus(waiting.id, color: "#bb87fc", description: "Blocked on the other side")
        try db.movePromiseStatus(waiting.id, to: 0)
        let promise = try db.createPromise(PromiseDraft(title: "Contract", status: waiting, direction: .owed, personName: "Alex")).promise
        try db.createPromise(PromiseDraft(title: "Deck", status: .todo, direction: .owe, personName: "Alex"))
        let rig = try rig(db); defer { rig.stop() }

        let tools = Dictionary(uniqueKeysWithValues: MeetMCPServer.tools.map { ($0["name"] as! String, $0) })
        XCTAssertEqual((tools["list_promise_statuses"]?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        XCTAssertTrue(MeetMCPServer.instructions.contains("list_promise_statuses"))
        let statusList = try await call(rig, "list_promise_statuses", [:])
        let listed = try XCTUnwrap(statusList["statuses"] as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["name"] as? String }, ["New", "Backlog", "Todo", "Waiting", "In Progress", "Done", "Canceled"])
        let row = try XCTUnwrap(listed.first { $0["name"] as? String == "Waiting" })
        XCTAssertEqual(row["stage"] as? String, "started"); XCTAssertEqual(row["position"] as? Int, 0)
        XCTAssertEqual(row["isDefault"] as? Bool, false); XCTAssertEqual(row["color"] as? String, "#bb87fc")
        XCTAssertEqual(row["description"] as? String, "Blocked on the other side")
        XCTAssertEqual(listed.first { $0["isDefault"] as? Bool == true }?["name"] as? String, "Todo")
        await assertCode("invalid_request") { try await self.call(rig, "list_promise_statuses", ["stage": "started"]) }

        func titles(_ args: [String: Any]) async throws -> [String] {
            (try await call(rig, "list_promises", args)["promises"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
        }
        let byName = try await titles(["status": "waiting"])
        XCTAssertEqual(byName, ["Contract"])
        let byStage = try await titles(["status": "started"])
        XCTAssertEqual(byStage, ["Contract"])
        let byID = try await titles(["status": "todo"])
        XCTAssertEqual(byID, ["Deck"])
        let open = try await titles(["status": "open"])
        XCTAssertEqual(Set(open), ["Contract", "Deck"])
        await assertCode("invalid_request") { try await self.call(rig, "list_promises", ["status": "nope"]) }

        let detail = try await call(rig, "get_promise", ["id": promise.id.uuidString])
        XCTAssertEqual(detail["status"] as? String, "Waiting"); XCTAssertEqual(detail["stage"] as? String, "started")
        XCTAssertEqual((detail["events"] as? [[String: Any]])?.first?["to"] as? String, "Waiting", "history names statuses")
    }

    func testMCPSaveAcceptsAnyStatusNameWithStageRules() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let shipped = try db.addPromiseStatus(stage: .completed, name: "Shipped")
        _ = try db.addPromiseStatus(stage: .canceled, name: "Dropped")
        _ = try db.addPromiseStatus(stage: .triage, name: "Inbox")
        let rig = try rig(db); defer { rig.stop() }

        let created = try await call(rig, "save_promise", ["title": "Send pricing", "direction": "owe", "personName": "Alex", "meeting": first.uuidString])
        XCTAssertEqual(created["status"] as? String, "New"); XCTAssertEqual(created["stage"] as? String, "triage")
        let inbox = try await call(rig, "save_promise", ["title": "Send terms", "direction": "owe", "personName": "Alex", "status": "inbox"])
        XCTAssertEqual(inbox["status"] as? String, "Inbox", "an agent may name another triage status")
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["title": "X", "direction": "owe", "personName": "Alex", "status": "Todo"]) }
        let id = try XCTUnwrap(created["id"] as? String)

        let moved = try await call(rig, "save_promise", ["id": id, "status": "in progress"])
        XCTAssertEqual(moved["status"] as? String, "In Progress")
        await assertCode("invalid_request") { try await self.call(rig, "save_promise", ["id": id, "status": "Someday"]) }
        await assertCode("proof_required") { try await self.call(rig, "save_promise", ["id": id, "status": "Shipped"]) }
        await assertCode("reason_required") { try await self.call(rig, "save_promise", ["id": id, "status": "Dropped"]) }
        await assertCode("invalid_request") {
            try await self.call(rig, "save_promise", ["id": id, "status": "Todo", "proof": ["url": "https://example.com/pr/1"]])
        }
        let done = try await call(rig, "save_promise", ["id": id, "status": "Shipped", "proof": ["url": "https://example.com/pr/1"]])
        XCTAssertEqual(done["status"] as? String, "Shipped"); XCTAssertEqual(done["stage"] as? String, "completed")
        XCTAssertEqual((done["closure"] as? [String: Any])?["status"] as? String, "Shipped")
        XCTAssertEqual(try db.promise(UUID(uuidString: id)!)?.promise.status.id, shipped.id)
        XCTAssertNotNil(try db.promise(UUID(uuidString: id)!)?.promise.closedAt)
        let reopened = try db.reopenPromise(UUID(uuidString: id)!)
        XCTAssertEqual(reopened.status.id, "in_progress")
        let dropped = try await call(rig, "save_promise", ["id": id, "status": "Dropped", "reason": "No longer needed"])
        XCTAssertEqual(dropped["stage"] as? String, "canceled")
    }
}
