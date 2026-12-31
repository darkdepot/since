import XCTest
import GRDB
@testable import MeetKit

/// Agent writes are atomic and size-bounded.
/// Neutral fixtures only.
@MainActor final class AgentWriteHardeningTests: XCTestCase {
    private let now = calendarDate("2026-11-21T12:00:00Z")

    private struct Rig {
        let db: MeetDatabase
        let app: AgentMeetingService
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wh-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, app: app, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory, agentName: "Tester"),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    /// The app side alone, as if a helper skipped its own checks.
    private func respond(_ rig: Rig, _ request: [String: Any]) async throws -> [String: Any] {
        var request = request
        request["protocol"] = AgentChannel.version; request["migration"] = MeetDatabase.latestMigration
        return try await rig.app.respond(request)
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }
    private func recording(_ db: MeetDatabase, _ key: String) throws -> UUID {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: key, start: now.addingTimeInterval(-7200), duration: 600), transcript: "text \(key)")).id
    }
    private func title(_ db: MeetDatabase, _ id: UUID) throws -> String {
        try db.writer.read { try MeetingCardResolver.resolve(id, in: $0).title }
    }
    private func card(_ db: MeetDatabase, _ id: UUID) throws -> MeetingCard { try db.writer.read { try MeetingCardResolver.resolve(id, in: $0) } }
    private func summary(_ db: MeetDatabase, _ id: UUID) throws -> NoteSummary? { try db.writer.read { try MeetDatabase.summary(id, in: $0) } }
    private func notes(_ db: MeetDatabase, _ id: UUID) throws -> String? { try db.writer.read { try MeetDatabase.noteBodies(for: [id], in: $0)[id] } }
    private func documentCount(_ db: MeetDatabase) throws -> Int { try db.writer.read { try MeetDatabase.allDocuments(in: $0).count } }

    // MARK: update_meeting is all or nothing

    func testUpdateMeetingRollsBackFieldsWhenTheOwnersSpaceLocksTheCard() async throws {
        let db = try MeetDatabase(url: nil)
        let owner = try db.createSpace(name: "Owner pick"), other = try db.createSpace(name: "Other")
        let note = try recording(db, "locked")
        let before = try title(db, note)
        try db.assignSpace(owner.id, toCard: note, by: .owner)
        let rig = try rig(db); defer { rig.stop() }

        await assertCode("space_locked") {
            try await self.call(rig, "update_meeting", ["meeting": note.uuidString, "title": "Agent title", "description": "Agent line", "space": other.name])
        }
        XCTAssertEqual(try title(db, note), before, "the title is not written when the space is refused")
        XCTAssertNil(try card(db, note).description)
        await assertCode("space_locked") {
            try await self.call(rig, "update_meeting", ["meeting": note.uuidString, "icon": "rocket", "space": "none"])
        }
        XCTAssertNil(try card(db, note).icon)
        await assertCode("space_not_found") {
            try await self.call(rig, "update_meeting", ["meeting": note.uuidString, "title": "Agent title", "space": "Missing"])
        }
        XCTAssertEqual(try title(db, note), before)
        XCTAssertEqual(try db.cardSpace(note)?.spaceID, owner.id)

        // The same space the owner chose is not a change: fields and space succeed together.
        let saved = try await call(rig, "update_meeting", ["meeting": note.uuidString, "title": "Agent title", "space": owner.name])
        XCTAssertEqual(saved["title"] as? String, "Agent title")
        XCTAssertEqual((saved["space"] as? [String: Any])?["name"] as? String, "Owner pick")
    }

    // MARK: A dangling owner row never crashes and locks nothing

    func testOrphanOwnerSpaceRowIsHarmless() async throws {
        let db = try MeetDatabase(url: nil)
        let target = try db.createSpace(name: "Target")
        let note = try recording(db, "orphan")
        try await db.writer.write { db in
            try db.execute(sql: "INSERT INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES (?, ?, 'owner', '2026-11-01T00:00:00.000Z')",
                           arguments: [note.uuidString, UUID().uuidString])
        }
        let rig = try rig(db); defer { rig.stop() }
        let saved = try await call(rig, "update_meeting", ["meeting": note.uuidString, "space": target.name])
        XCTAssertEqual((saved["space"] as? [String: Any])?["name"] as? String, "Target")
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE cardSpaces SET spaceID = ?, source = 'owner' WHERE cardID = ?", arguments: [UUID().uuidString, note.uuidString])
        }
        let proposed = try await call(rig, "update_meeting", ["meeting": note.uuidString, "proposeSpace": target.name, "proposeReason": "Fits"])
        XCTAssertEqual(proposed["ok"] as? Bool, true)
    }

    // MARK: The owner's choice keeps a calendar-only card

    func testOwnersSpaceKeepsACalendarOnlyMeetingThatStopsBeingAMeeting() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Filed")
        func event(_ id: String) -> CalendarEvent {
            let start = now.addingTimeInterval(-86_400)
            return CalendarEvent(calendarItemExternalID: id, occurrenceStart: nil, calendarID: "a", calendarTitle: "Work", title: id, start: start,
                                 end: start.addingTimeInterval(1800), hasRecurrenceRules: false, attendees: [], participants: [], ownerEmails: [])
        }
        let context = ReconcileContext(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: [])
        let kept = event("owner-filed"), dropped = event("agent-filed")
        _ = try await MeetingReconciler(source: MeetingTestSource([kept, dropped]), database: db).reconcile(context)
        let keptID = MeetMeeting(event: kept).id, droppedID = MeetMeeting(event: dropped).id
        try db.assignSpace(space.id, toCard: keptID, by: .owner)
        try db.assignSpace(space.id, toCard: droppedID, by: .agent("Tester"))
        _ = try await MeetingReconciler(source: MeetingTestSource([]), database: db).reconcile(context)
        let stored = try await db.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM meetings").compactMap(UUID.init(uuidString:))
        }
        XCTAssertTrue(stored.contains(keptID), "the owner's placement keeps the card")
        XCTAssertFalse(stored.contains(droppedID), "an agent placement does not")
        XCTAssertEqual(try db.cardSpace(keptID)?.source, .owner)
    }

    // MARK: Targeted resources and guarded context

    func testResourceChangesNeverUndoAConcurrentEdit() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Team", resources: [SpaceResourceInput(url: "https://example.test/a", title: "A")])
        let a = try XCTUnwrap(space.resources.first)
        // The agent adds a link while the owner's editor still shows only A.
        _ = try db.updateSpace(space.id, SpaceChanges(resources: [.add(SpaceResourceInput(url: "example.test/b", title: "B"))]))
        let owner = try db.updateSpace(space.id, SpaceChanges(resources: [.update(a.id, SpaceResourceInput(url: a.url, title: "A renamed"))]))
        XCTAssertEqual(owner.resources.map(\.title), ["A renamed", "B"], "the owner's edit keeps the agent's link")
        XCTAssertEqual(owner.resources.first?.id, a.id)
        let removed = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(a.id)]))
        XCTAssertEqual(removed.resources.map(\.title), ["B"])
        let again = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(a.id)]))
        XCTAssertEqual(again.resources.map(\.title), ["B"], "removing a gone resource changes nothing")
        do { _ = try db.updateSpace(space.id, SpaceChanges(resources: [.update(a.id, SpaceResourceInput(url: a.url))])); XCTFail("expected resource_not_found") }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "resource_not_found") }
        let b = try XCTUnwrap(removed.resources.first)
        let c = try db.updateSpace(space.id, SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://example.test/c"))]))
        let cID = try XCTUnwrap(c.resources.last?.id)
        do { _ = try db.updateSpace(space.id, SpaceChanges(resources: [.update(cID, SpaceResourceInput(url: b.url))])); XCTFail("expected duplicate") }
        catch { XCTAssertEqual(error as? NoteLinkError, .duplicate) }
        let byURL = try db.updateSpace(space.id, SpaceChanges(resources: [.removeURL("https://EXAMPLE.test/b/")]))
        XCTAssertEqual(byURL.resources.map(\.url), ["https://example.test/c"])
        // The limit holds across targeted adds.
        let adds = (0..<SpaceFieldLimit.resources).map { n in SpaceResourceChange.add(SpaceResourceInput(url: "https://example.test/n\(n)")) }
        do { _ = try db.updateSpace(space.id, SpaceChanges(resources: adds)); XCTFail("expected the limit") }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "invalid_request") }
        XCTAssertEqual(try db.space(space.id)?.resources.count, 1, "a refused batch changes nothing")
    }

    func testContextAndDescriptionRefuseALostUpdate() async throws {
        let db = try MeetDatabase(url: nil)
        let space = try db.createSpace(name: "Team", description: "Start", context: "Owner context")
        _ = try db.updateSpace(space.id, SpaceChanges(context: "Agent context", contextBase: "Owner context"))
        do { _ = try db.updateSpace(space.id, SpaceChanges(context: "Owner rewrite", contextBase: "Owner context")); XCTFail("expected conflict") }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "conflict") }
        XCTAssertEqual(try db.space(space.id)?.context, "Agent context")
        _ = try db.updateSpace(space.id, SpaceChanges(description: "Agent line", descriptionBase: "Start"))
        do { _ = try db.updateSpace(space.id, SpaceChanges(description: "Owner line", descriptionBase: "Start")); XCTFail("expected conflict") }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "conflict") }
        XCTAssertEqual(try db.space(space.id)?.description, "Agent line")
        // Writing the value already stored is no conflict.
        _ = try db.updateSpace(space.id, SpaceChanges(context: "Agent context", contextBase: "stale"))

        let rig = try rig(db); defer { rig.stop() }
        await assertCode("invalid_request") { try await self.call(rig, "save_space", ["id": space.id.uuidString, "context": "No base"]) }
        await assertCode("conflict") {
            try await self.call(rig, "save_space", ["id": space.id.uuidString, "context": "Late", "contextBase": "Owner context"])
        }
        let saved = try await call(rig, "save_space", ["id": space.id.uuidString, "context": "Merged", "contextBase": "Agent context",
                                                       "addResources": [["url": "example.test/doc", "title": "Doc"]]])
        XCTAssertEqual(saved["context"] as? String, "Merged")
        XCTAssertEqual((saved["resources"] as? [[String: Any]])?.map { $0["url"] as? String }, ["https://example.test/doc"])
        let removed = try await call(rig, "save_space", ["id": space.id.uuidString, "removeResources": ["https://example.test/doc"]])
        XCTAssertEqual((removed["resources"] as? [[String: Any]])?.count, 0)
        await assertCode("invalid_request") { try await self.call(rig, "save_space", ["id": space.id.uuidString, "resources": []]) }
    }

    func testOwnerContextEditKeepsTheDraftOnConflict() throws {
        let spaces = SpacesPreview.model()
        let id = SpacesPreview.platform
        let base = try XCTUnwrap(spaces.space(id)).context
        XCTAssertTrue(spaces.setContext("Owner draft", for: id, base: base))
        XCTAssertFalse(spaces.setContext("Second draft", for: id, base: base), "the context changed since the editor opened")
        XCTAssertEqual(spaces.space(id)?.context, "Owner draft")
        XCTAssertEqual(spaces.editError, "The context changed while you were editing. Your text is kept: save again to replace it, or press Escape to keep the new one.")
        XCTAssertTrue(spaces.setContext("Second draft", for: id, base: "Owner draft"))
        XCTAssertEqual(spaces.space(id)?.context, "Second draft")
    }

    // MARK: Input limits

    func testSummaryNotesDocumentAndCommentLimits() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try recording(db, "limits")
        let rig = try rig(db); defer { rig.stop() }
        let id = note.uuidString
        for content in ["", "   \n\t"] {
            await assertCode("invalid_request") { try await self.call(rig, "save_summary", ["meeting": id, "content": content]) }
            await assertCode("invalid_request") { try await self.respond(rig, ["operation": "set_summary", "meeting": id, "content": content]) }
        }
        XCTAssertNil(try summary(db, note), "a blank Summary is never stored")
        let tooLong = String(repeating: "s", count: AgentInput.summary + 1)
        await assertCode("invalid_request") { try await self.call(rig, "save_summary", ["meeting": id, "content": tooLong]) }
        await assertCode("invalid_request") { try await self.respond(rig, ["operation": "set_summary", "meeting": id, "content": tooLong]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_summary", ["meeting": id, "content": "a\u{0}b"]) }
        let summary = try await call(rig, "save_summary", ["meeting": id, "content": "## Summary\n\n\tIndented line\r\nNext"])
        XCTAssertEqual(summary["ok"] as? Bool, true, "tab and newlines are fine")

        await assertCode("invalid_request") { try await self.call(rig, "save_notes", ["meeting": id, "text": String(repeating: "n", count: AgentInput.notesAppend + 1)]) }
        await assertCode("invalid_request") { try await self.respond(rig, ["operation": "append_notes", "meeting": id, "text": "x\u{1B}[31m"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_notes", ["meeting": id, "text": "before\u{0}after"]) }
        XCTAssertNil(try notes(db, note))

        await assertCode("invalid_request") { try await self.call(rig, "update_meeting", ["meeting": id, "description": "a\u{0}b"]) }
        await assertCode("invalid_request") { try await self.call(rig, "update_meeting", ["meeting": id, "title": "tab\there"]) }

        for title in ["", "   "] {
            await assertCode("invalid_request") { try await self.call(rig, "save_document", ["meeting": id, "title": title]) }
        }
        await assertCode("invalid_request") { try await self.call(rig, "save_document", ["meeting": id, "title": "Doc", "content": "a\u{0}b"]) }
        await assertCode("invalid_request") {
            try await self.call(rig, "save_document", ["meeting": id, "title": "Doc", "content": String(repeating: "d", count: AgentInput.document + 1)])
        }
        let document = try await call(rig, "save_document", ["meeting": id, "title": "Doc", "content": "Body"])
        let documentID = try XCTUnwrap(document["id"] as? String)
        await assertCode("invalid_request") {
            try await self.call(rig, "save_document", ["id": documentID, "revision": 1, "patch": [["op": "append", "text": "x\u{7}"]]])
        }
        await assertCode("invalid_request") { try await self.call(rig, "save_document", ["id": documentID, "title": "  "]) }
        XCTAssertEqual(try documentCount(db), 1, "refused creates store nothing")

        XCTAssertThrowsError(try PromiseCommentValidate.body("ok\u{0}")) { XCTAssertEqual(AgentChannel.failure($0)["code"] as? String, "invalid_request") }
        XCTAssertEqual(try PromiseCommentValidate.body("line\n\tindented"), "line\n\tindented")
        XCTAssertThrowsError(try PromiseValidate.description("a\u{0}b"))
        XCTAssertThrowsError(try MeetDatabase.spaceContext("a\u{0}b"))
        XCTAssertThrowsError(try MeetDatabase.spaceLine("a\tb", "name", limit: 60))
    }

    func testControlCharacterRules() {
        XCTAssertNil(AgentInput.controlCharacter(in: "tab\tnew\nline\r\n", multiline: true))
        XCTAssertEqual(AgentInput.controlCharacter(in: "tab\t", multiline: false), "\t")
        XCTAssertEqual(AgentInput.controlCharacter(in: "a\u{0}", multiline: true), "\u{0}")
        XCTAssertEqual(AgentInput.controlCharacter(in: "a\u{7F}", multiline: true), "\u{7F}")
        XCTAssertEqual(AgentInput.controlCharacter(in: "a\u{85}", multiline: true), "\u{85}")
        XCTAssertNil(AgentInput.controlCharacter(in: "Привет 👋🏽 — ok", multiline: false))
        // Bidi embedding, override and isolate controls reorder text invisibly.
        for code in [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069] {
            let scalar = Unicode.Scalar(UInt32(code))!
            XCTAssertEqual(AgentInput.controlCharacter(in: "a\(Character(scalar))b", multiline: true), scalar)
        }
        XCTAssertNil(AgentInput.controlCharacter(in: "שלום עולם and \u{200F}marks", multiline: true), "RTL text and the RLM mark stay allowed")
        XCTAssertThrowsError(try AgentInput.checkNotes("evil \u{202E}txt.exe")) {
            XCTAssertEqual(AgentChannel.failure($0)["code"] as? String, "invalid_request")
        }
    }

    // MARK: Too large for the socket is invalid_request, never outcome_unknown

    func testOversizedRequestIsRefusedBeforeSending() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db); defer { rig.stop() }
        let client = AgentSocketClient(directory: rig.directory)
        let huge = String(repeating: "z", count: AgentInput.frameBytes + 10)
        do {
            _ = try await Task.detached { try client.request(["operation": "set_summary", "meeting": UUID().uuidString, "content": huge]) }.value
            XCTFail("expected invalid_request")
        } catch {
            let failure = AgentChannel.failure(error)
            XCTAssertEqual(failure["code"] as? String, "invalid_request")
            XCTAssertTrue((failure["message"] as? String)?.contains("too large") == true)
        }
        // The helper refuses it even earlier, with the field's own limit.
        await assertCode("invalid_request") { try await self.call(rig, "save_summary", ["meeting": UUID().uuidString, "content": huge]) }
    }

    // MARK: A blank meeting reference

    func testBlankMeetingReferenceIsInvalidNotMissing() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db); defer { rig.stop() }
        await assertCode("invalid_request") { try await self.call(rig, "get_meeting", ["meeting": "   "]) }
        await assertCode("invalid_request") { try await self.call(rig, "get_transcript", ["meeting": " \t "]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_notes", ["meeting": "  ", "text": "x"]) }
        await assertCode("invalid_request") { try await self.call(rig, "update_meeting", ["meeting": "  ", "title": "x"]) }
    }

    // MARK: Bounded stdin

    func testStdinLinesAreBounded() {
        var input = Array("short\n0123456789abcdef\nok\r\nlast".utf8)
        var reader = BoundedLineReader(limit: 10) { pointer, count in
            let size = min(count, 3, input.count)
            guard size > 0 else { return 0 }
            pointer.copyMemory(from: input, byteCount: size)
            input.removeFirst(size)
            return size
        }
        var lines: [BoundedLineReader.Line] = []
        while let line = reader.next() { lines.append(line) }
        XCTAssertEqual(lines, [.line("short"), .tooLong, .line("ok"), .line("last")])

        var endless = Array(repeating: UInt8(ascii: "x"), count: 100)
        var unterminated = BoundedLineReader(limit: 10) { pointer, count in
            let size = min(count, endless.count)
            guard size > 0 else { return 0 }
            pointer.copyMemory(from: endless, byteCount: size)
            endless.removeFirst(size)
            return size
        }
        XCTAssertEqual(unterminated.next(), .tooLong)
        XCTAssertNil(unterminated.next())
    }
}
