import XCTest
import GRDB
import Darwin
@testable import MeetKit

@MainActor final class AgentLinksTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private func service(_ db: MeetDatabase) -> AgentMeetingService {
        AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
    }
    private func note(_ db: MeetDatabase) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: "agent-links", name: "Links", start: now.addingTimeInterval(-3600), duration: 60), transcript: "Stored"))
    }
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("nl-" + UUID().uuidString.prefix(8)) }

    func testMCPCreateEditDeleteAndReadOrderedLinksOverAppSocket() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = try MeetDatabase(url: nil), recording = try note(db), app = service(db)
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { try await app.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: dir)
        func call(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
            try await Task.detached { try server.call(name, args) }.value
        }
        let first = try await call("save_link", ["meeting": recording.id.uuidString, "url": "HTTPS://GitHub.com/org/repo/", "title": "PR"])
        let id = try XCTUnwrap(first["id"] as? String)
        XCTAssertNotNil(UUID(uuidString: id)); XCTAssertEqual(first["created"] as? Bool, true)
        XCTAssertEqual(first["url"] as? String, "HTTPS://GitHub.com/org/repo/")
        let repeated = try await call("save_link", ["meeting": "Links", "url": "https://github.com/org/repo", "title": "Ignored"])
        XCTAssertEqual(repeated["id"] as? String, id); XCTAssertEqual(repeated["created"] as? Bool, false); XCTAssertEqual(repeated["title"] as? String, "PR")
        let second = try await call("save_link", ["meeting": recording.id.uuidString, "url": "пример.рф/😀?q=A#Я"])
        XCTAssertEqual(second["title"] as? String, "")
        XCTAssertEqual(second["url"] as? String, "https://пример.рф/😀?q=A#Я")
        let details = try server.call("get_meeting", ["meeting": recording.id.uuidString, "fields": ["links"]])
        XCTAssertEqual(Set(details.keys), ["links"])
        let links = try XCTUnwrap(details["links"] as? [[String: Any]])
        XCTAssertEqual(links.compactMap { $0["id"] as? String }, [id, second["id"] as! String])
        XCTAssertEqual(links.first?["title"] as? String, "PR"); XCTAssertNil(links[1]["title"])
        XCTAssertEqual(Set(links[1].keys), ["id", "url"])
        XCTAssertEqual(links[1]["url"] as? String, "https://пример.рф/😀?q=A#Я")
        let edited = try await call("save_link", ["id": id, "title": "Renamed"])
        XCTAssertEqual(edited["title"] as? String, "Renamed"); XCTAssertEqual(edited["created"] as? Bool, false)
        let changedURL = try await call("save_link", ["id": id, "url": "example.com/new", "title": ""])
        XCTAssertEqual(changedURL["url"] as? String, "https://example.com/new"); XCTAssertEqual(changedURL["title"] as? String, "")
        let removed = try await call("delete_link", ["id": id])
        XCTAssertEqual(removed["id"] as? String, id)
        do { _ = try await call("delete_link", ["id": id]); XCTFail("Unknown UUID must fail") }
        catch let error as AgentChannelError { XCTAssertEqual(error.code, "link_not_found") }
        for (url, reason) in [("javascript:alert(1)", "Only http and https links can be added"), ("https://user:pass@example.com", "Enter a valid link")] {
            do { _ = try await call("save_link", ["meeting": recording.id.uuidString, "url": url]); XCTFail("Expected invalid URL") }
            catch { XCTAssertEqual(error.localizedDescription, reason) }
        }
        do { _ = try await call("save_link", ["meeting": UUID().uuidString, "url": "example.com"]); XCTFail("Missing meeting must not be created") } catch { }
        XCTAssertEqual(try db.links(for: recording.id).count, 1)
        // Summary still uses the same socket, app writer and read projection.
        _ = try await call("save_summary", ["meeting": recording.id.uuidString, "content": "## Kept"])
        XCTAssertEqual(try server.call("get_meeting", ["meeting": recording.id.uuidString])["summary"] as? String, "## Kept")
    }
    func testBothLinkWritesCheckProtocolAndMigrationBeforeSendingAndServiceRejectsStaleClients() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let operations = LinkOperations()
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { request in
            operations.add(request["operation"] as? String ?? "")
            XCTAssertEqual(request["operation"] as? String, "ping")
            return ["ok": true, "protocol": operations.value.count % 2 == 1 ? 999 : AgentChannel.version, "migration": operations.value.count % 2 == 1 ? MeetDatabase.latestMigration : "future"]
        }
        defer { socket.stop() }
        let client = AgentSocketClient(directory: dir)
        for write in ["save_link", "delete_link"] {
            for _ in 0..<2 {
                do {
                    _ = try await Task.detached {
                        if write == "save_link" { return try client.saveLink(meeting: UUID().uuidString, url: "example.com") }
                        return try client.deleteLink(id: UUID())
                    }.value
                    XCTFail("Stale ping must block write")
                } catch let error as AgentChannelError { XCTAssertEqual(error.code, "version_mismatch") }
            }
        }
        XCTAssertEqual(operations.value, ["ping", "ping", "ping", "ping"])
        let app = service(try MeetDatabase(url: nil))
        for operation in ["save_link", "delete_link", "set_summary"] {
            do { _ = try await app.respond(["operation": operation, "protocol": AgentChannel.version, "migration": "future"]); XCTFail("App must recheck version") }
            catch let error as AgentChannelError { XCTAssertEqual(error.code, "version_mismatch") }
        }
    }
    func testLostOrInvalidLinkAcknowledgementsReportUnknownWithoutRetryingCommittedWrites() async throws {
        for operation in ["save_link", "delete_link"] {
            for mode in ["invalid-ok", "invalid-failure", "missing-fields", "wrong-id", "invalid-url", "timeout"] {
                if operation == "delete_link", mode == "invalid-url" { continue }
                let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
                let db = try MeetDatabase(url: nil), recording = try note(db), app = service(db)
                let initial = try await db.addLink(meeting: recording.id.uuidString, url: "example.com/delete").link
                let writes = LinkOperations()
                let finished = expectation(description: "\(operation) \(mode) response")
                let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { request in
                    let response = try await app.respond(request)
                    guard request["operation"] as? String == operation else { return response }
                    writes.add(operation)
                    if mode == "timeout" { try await Task.sleep(for: .seconds(2)) }
                    finished.fulfill()
                    switch mode {
                    case "invalid-failure": return ["ok": false]
                    case "invalid-url": return ["ok": true, "id": initial.id.uuidString, "url": "javascript:alert(1)", "title": "", "created": false]
                    case "invalid-ok": return ["ok": "true"]
                    case "missing-fields": return ["ok": true]
                    case "wrong-id": return ["ok": true, "id": "not-a-uuid", "url": "https://example.com", "title": "", "created": false]
                    default: return response
                    }
                }
                defer { socket.stop() }
                let client = AgentSocketClient(directory: dir, expectedPeerUID: getuid(), responseTimeoutSeconds: 1)
                do {
                    _ = try await Task.detached {
                        if operation == "save_link" { return try client.saveLink(meeting: recording.id.uuidString, url: "example.com/new") }
                        return try client.deleteLink(id: initial.id)
                    }.value
                    XCTFail("Lost/malformed acknowledgement must not claim success: \(operation), \(mode)")
                } catch let error as AgentChannelError {
                    XCTAssertEqual(error.code, "outcome_unknown", "\(operation), \(mode)")
                    XCTAssertTrue(error.message.contains("Read get_meeting before repeating; adding the same link again never duplicates it."))
                }
                await fulfillment(of: [finished], timeout: 4)
                XCTAssertEqual(writes.value, [operation], "Transport must never retry writes")
                let rows = try XCTUnwrap(MeetMCPServer(database: db).call("get_meeting", ["meeting": recording.id.uuidString])["links"] as? [[String: Any]])
                if operation == "save_link" {
                    XCTAssertEqual(rows.count, 2)
                    let retry = try await db.addLink(meeting: recording.id.uuidString, url: "https://example.com/new/")
                    XCTAssertFalse(retry.created); XCTAssertEqual(try db.links(for: recording.id).count, 2)
                } else { XCTAssertTrue(rows.isEmpty) }
            }
        }
    }
    func testToolSchemasInstructionsAndInvalidArguments() throws {
        let server = MeetMCPServer(database: try MeetDatabase(url: nil))
        XCTAssertTrue(MeetMCPServer.instructions.contains("Notes are append-only"))
        for name in ["save_link", "delete_link"] {
            let tool = try XCTUnwrap(MeetMCPServer.tools.first { $0["name"] as? String == name })
            XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, false)
        }
        for args: [String: Any] in [["id": "bad", "title": "x"], ["id": UUID().uuidString], ["meeting": "x"], ["meeting": "x", "url": "x", "id": UUID().uuidString], ["meeting": "x", "url": 12], ["meeting": "x", "url": "x", "icon": "x"]] {
            XCTAssertThrowsError(try server.call("save_link", args))
        }
        XCTAssertThrowsError(try server.call("delete_link", [:]))
    }
}

private final class LinkOperations: @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [String] = []
    func add(_ operation: String) { lock.lock(); defer { lock.unlock() }; operations.append(operation) }
    var value: [String] { lock.lock(); defer { lock.unlock() }; return operations }
}
