import XCTest
import GRDB
@testable import MeetKit

/// The helper opens a closed app's database read-only. Fixtures live in a temporary
/// directory; the socket directory does not exist, so no request can reach a running app.
@MainActor final class AgentDocumentsReadTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let url: URL
        let recording: MeetNote
        let meeting: CalendarEvent
        let empty: CalendarEvent
        let documents: [String: MeetDocument]
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("docs-" + UUID().uuidString)
        let url = root.appendingPathComponent("meet.sqlite")
        let now = Date()
        let app = try MeetDatabase(url: url)
        let recording = try XCTUnwrap(app.save(recording: PlaudRecording(id: "docs-recording", name: "Weekly sync", start: now.addingTimeInterval(-7200), duration: 60), transcript: "transcript"))
        let meeting = meetingEvent("Planning", now.addingTimeInterval(-3 * 86400), title: "Планирование")
        let empty = meetingEvent("Empty", now.addingTimeInterval(-2 * 86400), title: "Пустая встреча")
        try AgentSummaryTests().seed(app, event: meeting); try AgentSummaryTests().seed(app, event: empty)
        var documents: [String: MeetDocument] = [:]
        let base = now.addingTimeInterval(-3600)
        documents["prep"] = try app.createDocument(meeting: recording.id.uuidString, title: "Подготовка к встрече", body: "# План\n- сроки",
                                                   icon: .lucide("file-text", color: .indigo), at: base)
        documents["brief"] = try app.createDocument(meeting: recording.id.uuidString, title: "Brief", body: "Brief body", icon: .emoji("📄"), at: base.addingTimeInterval(1))
        documents["plan"] = try app.createDocument(meeting: meeting.meetingID.uuidString, title: "Подготовка плана", body: "План", at: base.addingTimeInterval(2))
        try app.attachDocument(documents["prep"]!.id, toMeeting: meeting.meetingID.uuidString)
        documents["prep"] = try app.saveDocumentBody(documents["prep"]!.id, body: "# План\n- сроки\n- лимиты", at: base.addingTimeInterval(3))
        try app.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        try app.writer.close()
        return Fixture(root: root, url: url, recording: recording, meeting: meeting, empty: empty, documents: documents)
    }
    private func server(_ fixture: Fixture) -> MeetMCPServer {
        MeetMCPServer(url: fixture.url, socketDirectory: fixture.root.appendingPathComponent("no-app"))
    }
    private func toolCall(_ server: MeetMCPServer, _ name: String, _ arguments: [String: Any]) throws -> [String: Any] {
        let wire = try XCTUnwrap(server.handle(MCPJSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]])))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])?["result"] as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        payload["isError"] = result["isError"] as? Bool ?? false
        return payload
    }

    func testListDocumentsSearchesTitlesAcrossMeetingsAndPages() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let server = server(fixture)
        let matches = try toolCall(server, "list_documents", ["query": "подгот"])
        XCTAssertEqual(matches["isError"] as? Bool, false)
        let rows = try XCTUnwrap(matches["documents"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Подготовка к встрече", "Подготовка плана"], "Several matches, most recently updated first")
        XCTAssertEqual(matches["hasNextPage"] as? Bool, false)
        let prep = rows[0]
        XCTAssertEqual(Set(prep.keys), ["id", "title", "icon", "iconColor", "meetings", "revision", "updatedAt"])
        XCTAssertEqual(prep["id"] as? String, fixture.documents["prep"]!.id.uuidString)
        XCTAssertEqual(prep["icon"] as? String, "file-text"); XCTAssertEqual(prep["iconColor"] as? String, "indigo")
        XCTAssertEqual(prep["revision"] as? Int, 2)
        XCTAssertEqual((prep["meetings"] as? [[String: Any]])?.map { $0["id"] as? String },
                       [fixture.recording.id.uuidString, fixture.meeting.meetingID.uuidString])
        XCTAssertEqual((prep["meetings"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Weekly sync", "Планирование"])
        XCTAssertEqual((try toolCall(server, "list_documents", ["query": "подгот встре"])["documents"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((try toolCall(server, "list_documents", ["query": "missing"])["documents"] as? [[String: Any]])?.count, 0)

        // Pagination over all documents keeps the same order and filters.
        var seen: [String] = []
        var cursor: String?
        repeat {
            var args: [String: Any] = ["limit": 1]
            if let cursor { args["cursor"] = cursor }
            let page = try toolCall(server, "list_documents", args)
            seen += (page["documents"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
            cursor = page["cursor"] as? String
            XCTAssertEqual(page["hasNextPage"] as? Bool, cursor != nil)
        } while cursor != nil
        XCTAssertEqual(seen, ["Подготовка к встрече", "Подготовка плана", "Brief"])
        let first = try toolCall(server, "list_documents", ["limit": 1])
        let mismatch = try toolCall(server, "list_documents", ["limit": 1, "query": "brief", "cursor": try XCTUnwrap(first["cursor"] as? String)])
        XCTAssertEqual(mismatch["isError"] as? Bool, true)
        XCTAssertEqual(mismatch["code"] as? String, "invalid_request")

        // One meeting's documents come in display order, also when paged.
        let forRecording = try toolCall(server, "list_documents", ["meeting": fixture.recording.id.uuidString, "limit": 1])
        XCTAssertEqual((forRecording["documents"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Подготовка к встрече"])
        let next = try toolCall(server, "list_documents", ["meeting": fixture.recording.id.uuidString, "limit": 1, "cursor": try XCTUnwrap(forRecording["cursor"] as? String)])
        XCTAssertEqual((next["documents"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Brief"])
        XCTAssertEqual(next["hasNextPage"] as? Bool, false)
        let forMeeting = try toolCall(server, "list_documents", ["meeting": "Планирование"])
        XCTAssertEqual((forMeeting["documents"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Подготовка плана", "Подготовка к встрече"])
        let unknown = try toolCall(server, "list_documents", ["unexpected": true])
        XCTAssertEqual(unknown["isError"] as? Bool, true)
    }

    func testGetDocumentReturnsContentAndNotFoundCode() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let server = server(fixture)
        let prep = fixture.documents["prep"]!
        let document = try toolCall(server, "get_document", ["id": prep.id.uuidString.lowercased()])
        XCTAssertEqual(document["isError"] as? Bool, false)
        XCTAssertEqual(document["content"] as? String, "# План\n- сроки\n- лимиты")
        XCTAssertEqual(document["title"] as? String, "Подготовка к встрече")
        XCTAssertEqual(document["revision"] as? Int, 2)
        XCTAssertEqual(document["createdAt"] as? String, prep.createdAt)
        XCTAssertEqual(document["updatedAt"] as? String, prep.updatedAt)
        XCTAssertEqual(document["icon"] as? String, "file-text"); XCTAssertEqual(document["iconColor"] as? String, "indigo")
        XCTAssertEqual((document["meetings"] as? [[String: Any]])?.count, 2)
        let brief = try toolCall(server, "get_document", ["id": fixture.documents["brief"]!.id.uuidString])
        XCTAssertEqual(brief["icon"] as? String, "📄"); XCTAssertNil(brief["iconColor"])

        let missing = try toolCall(server, "get_document", ["id": UUID().uuidString])
        XCTAssertEqual(missing["isError"] as? Bool, true)
        XCTAssertEqual(missing["code"] as? String, "document_not_found")
        let invalid = try toolCall(server, "get_document", ["id": "not-a-uuid"])
        XCTAssertEqual(invalid["isError"] as? Bool, true)
        XCTAssertNotEqual(invalid["code"] as? String, "document_not_found")
    }

    func testGetMeetingListsDocumentsAndCalendarMeetingWithDocumentIsListed() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let server = server(fixture)
        let recording = try toolCall(server, "get_meeting", ["meeting": fixture.recording.id.uuidString])
        XCTAssertEqual((recording["documents"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Подготовка к встрече", "Brief"])
        XCTAssertEqual((recording["documents"] as? [[String: Any]])?.map { Set($0.keys) }, [["id", "title"], ["id", "title"]])
        let projected = try toolCall(server, "get_meeting", ["meeting": fixture.meeting.meetingID.uuidString, "fields": ["documents"]])
        XCTAssertEqual(Set(projected.keys), ["documents", "isError"])
        XCTAssertEqual((projected["documents"] as? [[String: Any]])?.map { $0["id"] as? String },
                       [fixture.documents["plan"]!.id.uuidString, fixture.documents["prep"]!.id.uuidString])

        let past = try toolCall(server, "list_meetings", [:])
        let ids = (past["meetings"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertTrue(ids.contains(fixture.meeting.meetingID.uuidString), "A calendar-only meeting with a document is listed")
        XCTAssertTrue(ids.contains(fixture.recording.id.uuidString))
        XCTAssertFalse(ids.contains(fixture.empty.meetingID.uuidString), "A calendar-only meeting without text stays hidden")
    }

    func testReadsLeaveTheClosedDatabaseUnchanged() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try Data(contentsOf: fixture.url)
        let server = server(fixture)
        _ = try toolCall(server, "list_documents", [:])
        _ = try toolCall(server, "get_document", ["id": fixture.documents["plan"]!.id.uuidString])
        XCTAssertEqual(try Data(contentsOf: fixture.url), before)
        let reader = try MeetDatabase(readOnlyAt: fixture.url)
        XCTAssertThrowsError(try reader.saveDocumentBody(fixture.documents["plan"]!.id, body: "helper cannot write"))
        XCTAssertThrowsError(try reader.createDocument(meeting: fixture.recording.id.uuidString, title: "No"))
    }
}
