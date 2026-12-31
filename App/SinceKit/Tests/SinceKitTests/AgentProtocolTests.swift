import XCTest
@testable import MeetKit

final class AgentProtocolTests: XCTestCase {
    private func response(_ server: MeetMCPServer, _ request: [String: Any]) throws -> [String: Any] {
        let wire = try XCTUnwrap(server.handle(MCPJSON.string(request)))
        XCTAssertFalse(wire.contains("\n"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
    }
    func testInitializeToolsCallPingErrorsAndNotificationsOnSameServer() throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("protocol", "2026-11-09T08:00:00"), transcript: "local text"))
        let server = MeetMCPServer(database: db)
        let initialize = try response(server, ["jsonrpc": "2.0", "id": "init", "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        let initResult = try XCTUnwrap(initialize["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, "2025-03-26")
        XCTAssertEqual(initResult["instructions"] as? String, MeetMCPServer.instructions)
        XCTAssertEqual(initialize["id"] as? String, "init")
        let toolsResult = try response(server, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try XCTUnwrap((toolsResult["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["list_meetings", "get_meeting", "get_transcript", "list_documents", "get_document", "save_notes", "save_summary", "update_meeting", "save_link", "save_document", "list_people", "get_person", "save_person", "delete_person", "list_promises", "get_promise", "save_promise", "list_promise_statuses", "delete_link", "list_companies", "get_company", "save_company", "merge_companies", "delete_company", "list_labels", "save_promise_comment", "get_profile", "list_spaces", "get_space", "save_space"])
        for tool in tools {
            XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, !["save_notes", "save_summary", "update_meeting", "save_link", "delete_link", "save_document", "save_person", "delete_person", "save_promise", "save_promise_comment", "save_company", "merge_companies", "delete_company", "save_space"].contains(tool["name"] as? String ?? ""))
            XCTAssertFalse((tool["description"] as? String ?? "").isEmpty)
        }
        let call = try response(server, ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_transcript", "arguments": ["meeting": note.id.uuidString]]])
        let content = try XCTUnwrap((call["result"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertTrue((content[0]["text"] as? String ?? "").contains("local text"))
        let ping = try response(server, ["jsonrpc": "2.0", "id": 4, "method": "ping"])
        XCTAssertEqual((ping["result"] as? [String: Any])?.count, 0)
        let unknown = try response(server, ["jsonrpc": "2.0", "id": 5, "method": "missing"])
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)
        let invalid = try XCTUnwrap(server.handle("{broken"))
        XCTAssertTrue(invalid.contains("-32700"))
        for request in [["method": "ping"], ["jsonrpc": "2.0", "method": "ping", "id": true]] as [[String: Any]] {
            XCTAssertEqual((try response(server, request)["error"] as? [String: Any])?["code"] as? Int, -32600)
        }
        let badArguments = try response(server, ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "list_meetings", "arguments": []]])
        XCTAssertEqual((badArguments["error"] as? [String: Any])?["code"] as? Int, -32602)
        let badWhen = try response(server, ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "list_meetings", "arguments": ["when": "upcoming"]]])
        XCTAssertEqual((badWhen["result"] as? [String: Any])?["isError"] as? Bool, true)
        let contentError = try XCTUnwrap((badWhen["result"] as? [String: Any])?["content"] as? [[String: Any]])
        let jsonError = try XCTUnwrap(contentError.first?["text"] as? String)
        XCTAssertFalse(jsonError.contains("\n"))
        let structuredError = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonError.utf8)) as? [String: Any])
        XCTAssertEqual(structuredError["ok"] as? Bool, false)
        XCTAssertEqual(structuredError["code"] as? String, "open_since")
        XCTAssertNil(server.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNotNil(server.handle(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#))
    }
    func testInstructionsPutRoutingAndClosedAppReadInFirst512Scalars() {
        let instructions = MeetMCPServer.instructions
        let first = String(String.UnicodeScalarView(instructions.unicodeScalars.prefix(512)))
        for text in ["list_meetings", "get_meeting", "get_transcript", "even when Since is closed", "save_notes", "save_summary", "upcoming require running Since", "Notes are append-only", "never replaces owner text", "already_added", "Summary is replaced entirely"] { XCTAssertTrue(first.contains(text), text) }
        XCTAssertLessThanOrEqual(instructions.unicodeScalars.count, 4096)
    }
    func testInitializationDoesNotNeedDatabaseAndMissingDatabaseToolGivesAction() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("meet.sqlite")
        let server = MeetMCPServer(url: url)
        XCTAssertNotNil(try response(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize"])["result"])
        let result = try response(server, ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_meetings"]])
        let tool = try XCTUnwrap(result["result"] as? [String: Any])
        XCTAssertEqual(tool["isError"] as? Bool, true)
        XCTAssertTrue(try MCPJSON.string(tool).contains("Open Since"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }
}
