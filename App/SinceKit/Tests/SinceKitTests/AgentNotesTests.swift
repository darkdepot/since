import XCTest
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class AgentNotesTests: XCTestCase {
    private let now = calendarDate("2026-11-18T08:00:00Z")
    private func note(_ db: MeetDatabase, _ key: String = "agent-notes", title: String = "Notes meeting") throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: title, start: now.addingTimeInterval(-3600), duration: 60), transcript: "Stored transcript"))
    }
    private func service(_ db: MeetDatabase, events: [CalendarEvent] = [], at date: Date? = nil) -> AgentMeetingService {
        AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(events),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(date ?? now)))
    }
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("an-" + UUID().uuidString.prefix(8)) }
    private func call(_ server: MeetMCPServer, _ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        try await Task.detached { try server.call(name, args) }.value
    }
    private func body(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func seed(_ db: MeetDatabase, _ event: CalendarEvent) throws {
        try AgentSummaryTests().seed(db, event: event)
    }

    func testSaveNotesAppendsTrimsAndDeduplicatesOnlyWhileTextIsLast() async throws {
        let db = try MeetDatabase(url: nil), recording = try note(db)
        try db.notesModel.setBody("Owner **text**", for: recording.id)
        let app = service(db), dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { try await app.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: dir)
        let first = try await call(server, "save_notes", ["meeting": recording.id.uuidString.lowercased(), "text": " \n\tAgent\nblock\n "])
        XCTAssertEqual(first["status"] as? String, "added")
        XCTAssertEqual(first["id"] as? String, recording.id.uuidString)
        XCTAssertEqual(try body(db, recording.id), "Owner **text**\n\nAgent\nblock")
        let stamp = try await db.writer.read { try String.fetchOne($0, sql: "SELECT updatedAt FROM noteBodies WHERE id = ?", arguments: [recording.id.uuidString]) }
        let repeated = try await call(server, "save_notes", ["meeting": "Notes meeting", "text": "Agent\nblock"])
        XCTAssertEqual(repeated["status"] as? String, "already_added")
        XCTAssertTrue((repeated["message"] as? String ?? "").contains("already the last block"))
        XCTAssertEqual(try body(db, recording.id), "Owner **text**\n\nAgent\nblock")
        let afterRepeat = try await db.writer.read { try String.fetchOne($0, sql: "SELECT updatedAt FROM noteBodies WHERE id = ?", arguments: [recording.id.uuidString]) }
        XCTAssertEqual(afterRepeat, stamp)
        try db.notesModel.setBody("Owner **text**\n\nAgent\nblock\nOwner continues", for: recording.id)
        let again = try await call(server, "save_notes", ["meeting": recording.id.uuidString, "text": "Agent\nblock"])
        XCTAssertEqual(again["status"] as? String, "added")
        XCTAssertEqual(try body(db, recording.id), "Owner **text**\n\nAgent\nblock\nOwner continues\n\nAgent\nblock")
    }

    func testSocketAppendUpdatesUnsavedNativeEditorAndSurvivesAutosaveCloseAndReopen() async throws {
        let db = try MeetDatabase(url: nil), clock = AppendTestClock()
        let model = NotesModel(database: db, now: Date.init, schedule: clock.schedule)
        db.notesModel = model
        let recording = try note(db), editor = NSTextView()
        try model.setBody("Saved owner", for: recording.id)
        try model.mountTestEditor(editor, to: recording.id)
        editor.insertText(" pending", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        XCTAssertEqual(try body(db, recording.id), "Saved owner")
        let app = service(db), dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { try await app.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: dir)
        for text in ["First", "Second"] {
            let result = try await call(server, "save_notes", ["meeting": recording.id.uuidString, "text": text])
            XCTAssertEqual(result["status"] as? String, "added")
        }
        let expected = "Saved owner pending\n\nFirst\n\nSecond"
        XCTAssertEqual(editor.string, expected)
        XCTAssertEqual(try body(db, recording.id), expected)
        clock.advance(2)
        try model.closeEditor()
        try model.mountTestEditor(editor, to: recording.id)
        XCTAssertEqual(editor.string, expected)
        let repeated = try await call(server, "save_notes", ["meeting": recording.id.uuidString, "text": "Second"])
        XCTAssertEqual(repeated["status"] as? String, "already_added")
        XCTAssertEqual(editor.string, expected)
        try model.closeEditor()
    }

    func testEmptyInvalidAmbiguousAndMissingReferencesNeverMutateNotes() async throws {
        let db = try MeetDatabase(url: nil)
        let a = try note(db, "daily-a", title: "Daily"), b = try note(db, "daily-b", title: "Daily")
        try db.notesModel.setBody("Owner", for: a.id)
        let app = service(db), dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { try await app.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: dir)
        for args: [String: Any] in [[:], ["meeting": a.id.uuidString], ["meeting": a.id.uuidString, "text": " \n\t"],
            ["meeting": a.id.uuidString, "text": NSNull()], ["meeting": a.id.uuidString, "text": 1],
            ["meeting": a.id.uuidString, "text": "New", "replace": true], ["meeting": a.id.uuidString, "content": "New"]] {
            do { _ = try await call(server, "save_notes", args); XCTFail("Invalid save_notes succeeded: \(args)") } catch {}
        }
        do { _ = try await call(server, "save_notes", ["meeting": "daily", "text": "No guessing"]); XCTFail("Ambiguous write succeeded") }
        catch { for term in ["meetings match", a.id.uuidString, b.id.uuidString, "Daily", "2026-11-18"] { XCTAssertTrue(error.localizedDescription.contains(term), error.localizedDescription) } }
        for reference in [UUID().uuidString, "No such meeting"] {
            do { _ = try await call(server, "save_notes", ["meeting": reference, "text": "No orphan"]); XCTFail("Created missing meeting") }
            catch { XCTAssertTrue(error.localizedDescription.contains("not found"), error.localizedDescription) }
        }
        for raw: Any in [" \n", 1, NSNull()] {
            do { _ = try await app.respond(["operation": "append_notes", "meeting": a.id.uuidString, "text": raw,
                "protocol": AgentChannel.version, "migration": MeetDatabase.latestMigration]); XCTFail("Channel accepted empty/non-string text") } catch {}
        }
        XCTAssertEqual(try body(db, a.id), "Owner"); XCTAssertNil(try body(db, b.id))
        let count = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteBodies") }
        XCTAssertEqual(count, 1)
    }

    func testClosedAppRejectsSaveWhileReadOnlyHelperReturnsNotesAndFlags() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("meet.sqlite"), db = try MeetDatabase(url: path)
        let recording = try XCTUnwrap(db.save(recording: syntheticRecord("closed-notes", "2026-11-10T08:00:00"), transcript: "Read while closed"))
        try db.notesModel.setBody("Owner notes", for: recording.id)
        let server = MeetMCPServer(url: path, socketDirectory: dir)
        do { _ = try await call(server, "save_notes", ["meeting": recording.id.uuidString, "text": "No write"]); XCTFail("Closed app wrote") }
        catch let error as AgentChannelError { XCTAssertEqual(error.code, "open_since"); XCTAssertTrue(error.message.contains("Open Since")) }
        XCTAssertEqual(try body(db, recording.id), "Owner notes")
        let detail = try await call(server, "get_meeting", ["meeting": recording.id.uuidString, "fields": ["notes", "hasNotes"]])
        XCTAssertEqual(detail["notes"] as? String, "Owner notes"); XCTAssertEqual(detail["hasNotes"] as? Bool, true)
        XCTAssertEqual(Set(detail.keys), ["notes", "hasNotes"])
        let list = try await call(server, "list_meetings", ["fields": ["id", "hasNotes"]])
        let rows = try XCTUnwrap(list["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["hasNotes"] as? Bool, true)
        let transcript = try await call(server, "get_transcript", ["meeting": recording.id.uuidString])
        XCTAssertEqual(transcript["text"] as? String, "Read while closed")
    }

    func testCalendarOnlyNotesAreListedByTitleAndFollowAllIdentityMovesIntoGetAndUpcoming() async throws {
        for operation in ["link", "attach", "import", "reconcile"] {
            let db = try MeetDatabase(url: nil)
            let event = meetingEvent("notes-\(operation)", now.addingTimeInterval(-1800), title: "Calendar хранилища")
            let empty = meetingEvent("empty-\(operation)", now.addingTimeInterval(-2400), title: event.title)
            try seed(db, event); try seed(db, empty)
            try db.notesModel.setBody("", for: empty.meetingID)
            let app = service(db, events: [event], at: now.addingTimeInterval(-3600)), dir = directory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { try await app.respond($0) }
            defer { socket.stop() }
            let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: dir)
            _ = try await call(server, "save_notes", ["meeting": event.meetingID.uuidString, "text": "Calendar-only notes secretword"])
            for query in ["", "хранил* calendar"] {
                let rows = try XCTUnwrap(server.call("list_meetings", ["query": query])["meetings"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [event.meetingID.uuidString])
                XCTAssertEqual(rows.first?["hasNotes"] as? Bool, true)
            }
            let upcoming = try await call(server, "list_meetings", ["when": "upcoming", "fields": ["id", "notes", "hasNotes"]])
            let liveRows = try XCTUnwrap(upcoming["meetings"] as? [[String: Any]])
            XCTAssertEqual(liveRows.first?["notes"] as? String, "Calendar-only notes secretword")
            XCTAssertEqual(liveRows.first?["hasNotes"] as? Bool, true)
            // The dated Issue excludes extending MCP's title/transcript index.
            XCTAssertTrue(try XCTUnwrap(server.call("list_meetings", ["query": "secretword"])["meetings"] as? [[String: Any]]).isEmpty)
            let recording = try XCTUnwrap(db.save(recording: PlaudRecording(id: operation, name: "Recording", start: event.start, duration: 60), transcript: "Stored"))
            let source = MeetingTestSource([event]), reconciler = MeetingReconciler(source: source, database: db)
            let context = ReconcileContext(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: [])
            switch operation {
            case "link": try await db.link(noteID: recording.id, to: event)
            case "attach": try await db.attach(noteID: recording.id, to: event.meetingID)
            case "import": try await reconciler.linkImported(noteID: recording.id, start: recording.date, timeZone: .gmt, disabledIDs: [])
            default: _ = try await reconciler.reconcile(context)
            }
            _ = try await reconciler.reconcile(context)
            let expected = "Calendar-only notes secretword"
            XCTAssertNil(try body(db, event.meetingID))
            for reference in [recording.id.uuidString, event.meetingID.uuidString.lowercased()] {
                let detail = try server.call("get_meeting", ["meeting": reference])
                XCTAssertEqual(detail["id"] as? String, recording.id.uuidString)
                XCTAssertEqual(detail["notes"] as? String, expected)
            }
            let response = try await app.respond(["operation": "upcoming"])
            let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.first?["id"] as? String, recording.id.uuidString)
            XCTAssertEqual(rows.first?["notes"] as? String, expected)
            XCTAssertEqual(rows.first?["hasNotes"] as? Bool, true)
            let alias = try await call(server, "save_notes", ["meeting": event.meetingID.uuidString, "text": expected])
            XCTAssertEqual(alias["status"] as? String, "already_added")
            if ["import", "reconcile"].contains(operation) {
                await source.update([meetingEvent("notes-\(operation)", event.start, allDay: true)])
                _ = try await reconciler.reconcile(context)
                XCTAssertEqual(try server.call("get_meeting", ["meeting": recording.id.uuidString])["notes"] as? String, expected)
            }
            _ = try await db.setSummary(id: recording.id, markdown: "Summary")
            try await db.delete(recording)
            XCTAssertNil(try body(db, recording.id)); XCTAssertNil(try db.summary(recording.id))
        }
    }

    func testAppendProtocolMismatchAndLostAcknowledgementNeverRetryOrBypassVersionCheck() async throws {
        let db = try MeetDatabase(url: nil), recording = try note(db), app = service(db)
        for fields: [String: Any] in [[:], ["protocol": 999, "migration": MeetDatabase.latestMigration], ["protocol": AgentChannel.version, "migration": "future"]] {
            var request = fields
            request["operation"] = "append_notes"; request["meeting"] = recording.id.uuidString; request["text"] = "Must not write"
            do { _ = try await app.respond(request); XCTFail("Stale channel wrote") }
            catch let error as AgentChannelError { XCTAssertEqual(error.code, "version_mismatch") }
        }
        XCTAssertNil(try body(db, recording.id))
        for mode in ["stale-ping", "bad-ok", "missing-status", "bad-status"] {
            let dir = directory(); defer { try? FileManager.default.removeItem(at: dir) }
            let operations = NotesOperations()
            let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: dir)) { request in
                operations.add(request["operation"] as? String ?? "")
                if mode == "stale-ping" { return ["ok": true, "protocol": 999, "migration": MeetDatabase.latestMigration] }
                var result = try await app.respond(request)
                if request["operation"] as? String == "append_notes" {
                    if mode == "bad-ok" { result["ok"] = "true" }
                    if mode == "missing-status" { result.removeValue(forKey: "status") }
                    if mode == "bad-status" { result["status"] = "replaced" }
                }
                return result
            }
            defer { socket.stop() }
            let server = MeetMCPServer(database: db, socketDirectory: dir)
            do { _ = try await call(server, "save_notes", ["meeting": recording.id.uuidString, "text": mode]); XCTFail("Invalid acknowledgement succeeded") }
            catch let error as AgentChannelError {
                XCTAssertEqual(error.code, mode == "stale-ping" ? "version_mismatch" : "outcome_unknown")
                if mode != "stale-ping" { XCTAssertTrue(error.message.contains("get_meeting")); XCTAssertTrue(error.message.contains("notes")) }
            }
            XCTAssertEqual(operations.value, mode == "stale-ping" ? ["ping"] : ["ping", "append_notes"])
        }
        XCTAssertEqual(try body(db, recording.id), "bad-ok\n\nmissing-status\n\nbad-status")
    }

    func testNotesReadProjectionsAreBoundedAndPreserveEmptyVersusMissingBodies() async throws {
        let db = try MeetDatabase(url: nil)
        let ids = (0..<1201).map { MeetDatabase.noteID(for: "agent-body-\($0)") }
        try await db.writer.write { database in
            let insert = try database.makeStatement(sql: "INSERT INTO noteBodies VALUES (?, ?, '')")
            for (index, id) in ids.enumerated() { try insert.execute(arguments: [id.uuidString, index.isMultiple(of: 2) ? "Notes \(index)" : ""]) }
        }
        let requested = ids + [ids[0], UUID()]
        let bodies = try await db.writer.read { try MeetDatabase.noteBodies(for: requested, in: $0) }
        let flags = try db.noteBodyIDs(for: requested)
        XCTAssertEqual(Set(bodies.keys), Set(ids))
        for (index, id) in ids.enumerated() {
            XCTAssertEqual(bodies[id], index.isMultiple(of: 2) ? "Notes \(index)" : "")
            XCTAssertEqual(flags.contains(id), index.isMultiple(of: 2))
        }
        let empty = try await db.writer.read { try MeetDatabase.noteBodies(for: [], in: $0) }
        XCTAssertTrue(empty.isEmpty); XCTAssertTrue(try db.noteBodyIDs(for: []).isEmpty)
    }

    func testToolSchemaExposesOnlyAppendIntentAndJSONRPCErrorsDoNotMutate() throws {
        let db = try MeetDatabase(url: nil), recording = try note(db), server = MeetMCPServer(database: db)
        let tool = try XCTUnwrap(MeetMCPServer.tools.first { $0["name"] as? String == "save_notes" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(schema["properties"] as? [String: Any]).keys), ["meeting", "text"])
        XCTAssertEqual(schema["required"] as? [String], ["meeting", "text"])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, false)
        let response = try XCTUnwrap(server.handle(MCPJSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [
            "name": "save_notes", "arguments": ["meeting": recording.id.uuidString, "text": " \n "]]])))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        XCTAssertEqual((envelope["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertNil(try body(db, recording.id))
    }
}

private final class NotesOperations: @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [String] = []
    func add(_ operation: String) { lock.lock(); defer { lock.unlock() }; operations.append(operation) }
    var value: [String] { lock.lock(); defer { lock.unlock() }; return operations }
}
