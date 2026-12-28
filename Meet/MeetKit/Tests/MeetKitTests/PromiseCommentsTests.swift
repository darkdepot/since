import XCTest
import GRDB
@testable import MeetKit

/// Promise comments: storage, one level of replies, cascades, the narrow
/// observation, the screen model and save_promise_comment through the socket.
@MainActor final class PromiseCommentsTests: XCTestCase {
    private let now = calendarDate("2026-11-20T08:00:00Z")

    private func promise(_ db: MeetDatabase, _ title: String = "Прислать Эмме фото с поездки") throws -> UUID {
        try db.createPromise(PromiseDraft(title: title, status: .todo, direction: .owe, personName: "Эмма")).promise.id
    }

    // MARK: Storage

    func testMigrationIsForwardAndLatest() throws {
        let db = try MeetDatabase(url: nil)
        XCTAssertTrue(MeetDatabase.migrator.migrations.contains("v16-promise-comments"))
        try db.writer.read { db in
            XCTAssertTrue(try db.tableExists("promiseComments"))
            let triggers = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE '%comments%'")
            XCTAssertEqual(Set(triggers), [
                "promises_comments_delete", "promiseComments_replies_delete",
                "lock_promiseComments_INSERT", "lock_promiseComments_UPDATE", "lock_promiseComments_DELETE"
            ])
        }
    }

    func testRepliesOneLevelEditAndCascades() throws {
        let db = try MeetDatabase(url: nil)
        let id = try promise(db), other = try promise(db, "Другое")
        let t0 = now
        let first = try db.addPromiseComment(id, body: "  **Скинул** доступ  \n", at: t0)
        XCTAssertEqual(first.body, "**Скинул** доступ", "trimmed, markdown kept")
        XCTAssertEqual(first.author, .owner); XCTAssertEqual(first.agentName, ""); XCTAssertFalse(first.isEdited)
        let agent = try db.addPromiseComment(id, body: "Проверил доступ", by: .agent("Dot"), at: t0.addingTimeInterval(60))
        XCTAssertEqual(agent.author, .agent); XCTAssertEqual(agent.agentName, "Dot")
        let reply = try db.addPromiseComment(id, body: "Ок", replyTo: agent.id, at: t0.addingTimeInterval(120))
        XCTAssertEqual(reply.parentID, agent.id)
        XCTAssertThrowsError(try db.addPromiseComment(id, body: "Ответ на ответ", replyTo: reply.id)) {
            XCTAssertEqual(($0 as? PromiseCommentError)?.code, "invalid_request")
        }
        XCTAssertThrowsError(try db.addPromiseComment(other, body: "Чужая ветка", replyTo: agent.id)) {
            XCTAssertEqual(($0 as? PromiseCommentError)?.code, "invalid_request")
        }
        XCTAssertThrowsError(try db.addPromiseComment(id, body: "   \n")) { XCTAssertEqual(($0 as? PromiseCommentError)?.code, "invalid_request") }
        XCTAssertThrowsError(try db.addPromiseComment(UUID(), body: "x")) { XCTAssertEqual($0 as? PromiseError, .notFound) }

        // Threads: top-level by time, replies inside.
        let threads = PromiseCommentThread.threads(try db.promiseComments(id))
        XCTAssertEqual(threads.map(\.comment.id), [first.id, agent.id])
        XCTAssertEqual(threads[1].replies.map(\.id), [reply.id])

        // Edit: own only; the same text changes nothing; a new text marks it edited.
        XCTAssertEqual(try db.editPromiseComment(first.id, body: "**Скинул** доступ", at: t0.addingTimeInterval(500)).isEdited, false)
        let edited = try db.editPromiseComment(first.id, body: "Скинул ссылку на чтение", at: t0.addingTimeInterval(600))
        XCTAssertTrue(edited.isEdited); XCTAssertEqual(edited.body, "Скинул ссылку на чтение")
        XCTAssertThrowsError(try db.editPromiseComment(agent.id, body: "x")) { XCTAssertEqual($0 as? PromiseCommentError, .notOwn) }
        XCTAssertThrowsError(try db.editPromiseComment(first.id, body: "x", by: .agent("Dot"))) { XCTAssertEqual($0 as? PromiseCommentError, .notOwn) }
        XCTAssertThrowsError(try db.editPromiseComment(agent.id, body: "x", by: .agent("Claude"))) { XCTAssertEqual($0 as? PromiseCommentError, .notOwn) }
        XCTAssertEqual(try db.editPromiseComment(agent.id, body: "Проверил ещё раз", by: .agent("Dot")).body, "Проверил ещё раз")
        XCTAssertThrowsError(try db.editPromiseComment(UUID(), body: "x")) { XCTAssertEqual($0 as? PromiseCommentError, .notFound) }

        // Deleting a comment deletes its replies; deleting the promise deletes the rest.
        try db.addPromiseComment(other, body: "Остаётся")
        try db.deletePromiseComment(agent.id)
        XCTAssertEqual(try db.promiseComments(id).map(\.id), [first.id])
        try db.deletePromise(id)
        let left = try db.writer.read { try String.fetchAll($0, sql: "SELECT body FROM promiseComments") }
        XCTAssertEqual(left, ["Остаётся"])
    }

    func testObservationFollowsOnlyItsPromise() throws {
        let db = try MeetDatabase(url: nil)
        let id = try promise(db), other = try promise(db, "Другое")
        var deliveries: [[PromiseComment]] = []
        let observation = db.observePromiseComments(id, onError: { XCTFail("\($0)") }) { deliveries.append($0) }
        defer { observation.cancel() }
        XCTAssertEqual(deliveries.count, 1, "immediate first fetch")
        try db.addPromiseComment(other, body: "чужое")
        try db.addPromiseComment(id, body: "своё")
        let arrived = expectation(description: "own comment")
        Task { @MainActor in
            while deliveries.last?.count != 1 { try? await Task.sleep(nanoseconds: 10_000_000) }
            arrived.fulfill()
        }
        wait(for: [arrived], timeout: 5)
        XCTAssertEqual(deliveries.count, 2, "another promise's comment never reaches this observer")
        XCTAssertEqual(deliveries.last?.map(\.body), ["своё"])
    }

    // MARK: Screen model

    func testModelTimelineMixesEventsAndThreadsByTime() throws {
        let promises = PromisesPreview.commentsModel()
        let promise = try XCTUnwrap(promises.selectedPromise)
        let timeline = promises.timeline(promise)
        let kinds = timeline.map { item -> String in
            switch item { case .event(let e): "e:" + e.text; case .thread(let t): "c:" + t.comment.body.prefix(10) }
        }
        XCTAssertEqual(kinds.count, 6, "\(kinds)")
        XCTAssertTrue(kinds[3].hasPrefix("e:heard it again"), "the Nov 19 line comes before the Nov 20 comment: \(kinds)")
        XCTAssertTrue(kinds[4].hasPrefix("c:Скинул"), "\(kinds)")
        guard case .thread(let agentThread) = timeline[5] else { return XCTFail("\(kinds)") }
        XCTAssertEqual(promises.commentAuthor(agentThread.comment), "Dot")
        XCTAssertEqual(agentThread.replies.map { promises.commentAuthor($0) }, ["You"])
        XCTAssertEqual(promises.commentTime(agentThread.comment), "Nov 21", "a later clock reads as a date")
        XCTAssertFalse(promises.canEdit(agentThread.comment)); XCTAssertTrue(promises.canEdit(agentThread.replies[0]))
        XCTAssertTrue(promises.commentExactTime(agentThread.comment).hasPrefix("Nov 21, 2025 at 09:00"))
    }

    func testCommentAndReplyDraftsSurviveNavigationAndClearOnlyOnSuccess() throws {
        let a = UUID(), b = UUID()
        let store = InMemoryPromisesStore(promises: [
            Promise(id: a, title: "First", direction: .owe, personName: "Emma", createdAt: now),
            Promise(id: b, title: "Second", direction: .owe, personName: "Robin", createdAt: now)
        ], now: { self.now })
        let promises = PromisesModel(store: store, ownerName: "Test Owner", timeZone: .gmt, now: { self.now })
        XCTAssertTrue(promises.addComment("Root one", to: a))
        XCTAssertTrue(promises.addComment("Root two", to: a))
        let threads = promises.threads(try XCTUnwrap(store.promise(id: a)))
        let thread1 = threads[0].id, thread2 = threads[1].id

        promises.setCommentDraft("Draft comment", for: a)
        promises.setReplyDraft("Draft reply 1", for: a, parent: thread1)
        promises.setReplyDraft("Draft reply 2", for: a, parent: thread2)
        promises.setCommentDraft("Other draft", for: b)

        promises.present(a)
        promises.dismissModal()
        XCTAssertEqual(promises.commentDraft(for: a), "Draft comment")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "Draft reply 1")

        promises.present(a)
        promises.openModalAsPage()
        XCTAssertEqual(promises.selectedPromiseID, a)
        XCTAssertEqual(promises.commentDraft(for: a), "Draft comment")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "Draft reply 1")

        promises.leave()
        XCTAssertEqual(promises.commentDraft(for: a), "Draft comment")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "Draft reply 1")

        promises.present(a)
        promises.dismissForRecordingNotes()
        XCTAssertNil(promises.modalPromiseID)
        XCTAssertEqual(promises.commentDraft(for: a), "Draft comment")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "Draft reply 1")
        XCTAssertEqual(promises.commentDraft(for: b), "Other draft")
        XCTAssertEqual(promises.replyDraft(for: b, parent: thread1), "")
        XCTAssertEqual(promises.commentDraft(for: UUID()), "")

        // Sending clears only its own draft.
        XCTAssertTrue(promises.addComment(promises.commentDraft(for: a), to: a))
        XCTAssertEqual(promises.commentDraft(for: a), "")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "Draft reply 1")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread2), "Draft reply 2")
        XCTAssertEqual(promises.commentDraft(for: b), "Other draft")

        XCTAssertTrue(promises.addComment(promises.replyDraft(for: a, parent: thread1), to: a, replyTo: thread1))
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread1), "")
        XCTAssertEqual(promises.replyDraft(for: a, parent: thread2), "Draft reply 2")

        // A refused write leaves the draft intact.
        let missingParent = UUID()
        promises.setReplyDraft("Keep after failure", for: a, parent: missingParent)
        XCTAssertFalse(promises.addComment("Keep after failure", to: a, replyTo: missingParent))
        XCTAssertNotNil(promises.commentError)
        XCTAssertEqual(promises.replyDraft(for: a, parent: missingParent), "Keep after failure")

        // Erasing text removes the draft entry.
        promises.setReplyDraft("", for: a, parent: missingParent)
        promises.setReplyDraft("", for: a, parent: thread2)
        XCTAssertNil(promises.commentDrafts[a])
        XCTAssertEqual(promises.commentDraft(for: b), "Other draft")
    }

    func testRelativeTimesAndOwnerWritesInMemory() throws {
        let clock = PromisesPreview.now
        let id = UUID()
        final class Ticks { var value = 0.0 }
        let ticks = Ticks()
        // The store's clock moves a second per write, so an edit is later than its comment.
        let store = InMemoryPromisesStore(promises: [Promise(id: id, title: "T", direction: .owe, personName: "Эмма", createdAt: clock)],
                                          now: { ticks.value += 1; return clock.addingTimeInterval(ticks.value) })
        let promises = PromisesModel(store: store, ownerName: "Test Owner", timeZone: .gmt, now: { clock })
        let promise = try XCTUnwrap(store.promise(id: id))
        XCTAssertFalse(promises.addComment("   ", to: id), "an empty comment is not sent")
        XCTAssertTrue(promises.addComment("Первый", to: id))
        let first = try XCTUnwrap(promises.threads(promise).first?.comment)
        XCTAssertEqual(promises.commentTime(first), "just now")
        XCTAssertTrue(promises.addComment("Ответ", to: id, replyTo: first.id))
        XCTAssertTrue(promises.editComment(first, body: "Первый, исправлен"))
        XCTAssertTrue(try XCTUnwrap(promises.threads(promise).first).comment.isEdited)
        promises.deleteComment(first)
        XCTAssertTrue(promises.threads(promise).isEmpty, "replies go with the comment")
        let cases: [(TimeInterval, String)] = [(300, "5m ago"), (10_800, "3h ago"), (172_800, "2d ago"), (777_600, "Nov 9")]
        for (seconds, text) in cases {
            let comment = PromiseComment(promiseID: id, author: .owner, body: "x", createdAt: MeetDatabase.timestamp(clock.addingTimeInterval(-seconds)))
            XCTAssertEqual(promises.commentTime(comment), text)
        }
    }

    func testDatabaseStoreWatchesOnePromiseAndShowsAgentWritesLive() async throws {
        let db = try MeetDatabase(url: nil)
        let id = try promise(db)
        let store = DatabasePromisesStore(database: db)
        let promises = PromisesModel(store: store, ownerName: "Test Owner", timeZone: .gmt)
        let promise = try XCTUnwrap(store.promise(id: id))
        try db.addPromiseComment(id, body: "Было до открытия")
        XCTAssertTrue(promises.threads(promise).isEmpty, "nothing is read before the page watches")
        promises.watchComments(id)
        XCTAssertEqual(promises.threads(promise).map(\.comment.body), ["Было до открытия"])
        XCTAssertTrue(promises.addComment("Мой", to: id))
        XCTAssertEqual(promises.threads(promise).map(\.comment.body), ["Было до открытия", "Мой"], "the owner's write shows at once")
        let token = promises.commentsToken
        _ = try db.saveAgentPromiseComment(try PromiseCommentSave(["promise": id.uuidString, "body": "От агента"]), agent: "Dot")
        for _ in 0..<200 where promises.threads(promise).count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(promises.threads(promise).last?.comment.agentName, "Dot")
        XCTAssertGreaterThan(promises.commentsToken, token)
        let own = try XCTUnwrap(promises.threads(promise).first { $0.comment.body == "Мой" }?.comment)
        let agentComment = try XCTUnwrap(promises.threads(promise).last?.comment)
        XCTAssertFalse(promises.editComment(agentComment, body: "чужое"), "the owner never edits an agent comment")
        XCTAssertNotNil(promises.commentError)
        promises.deleteComment(agentComment)
        XCTAssertNil(promises.commentError)
        XCTAssertTrue(promises.editComment(own, body: "Мой, исправлен"))
        promises.unwatchComments(id)
        XCTAssertTrue(promises.threads(promise).isEmpty, "unwatching drops the rows")
    }

    func testMarkdownBlocksAndInline() {
        let blocks = MeetCommentMarkdown.blocks("**Итог**: _готово_\nвторая строка\n\n- один\n  - вложенный\n1. первый\n> цитата\n```\nlet x = 1\n```\n## Заголовок")
        XCTAssertEqual(blocks, [.paragraph("**Итог**: _готово_\nвторая строка"), .bullet("один", level: 0), .bullet("вложенный", level: 1),
                                .ordered("первый", number: "1.", level: 0), .quote("цитата"), .code("let x = 1"), .heading("Заголовок")])
        let inline = MeetCommentMarkdown.inline("**bold** _it_ [link](https://linear.app) `code`")
        XCTAssertEqual(String(inline.characters), "bold it link code")
        XCTAssertTrue(inline.runs.contains { $0.link?.absoluteString == "https://linear.app" })
        XCTAssertTrue(inline.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(inline.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }

    // MARK: MCP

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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pc-" + UUID().uuidString.prefix(8))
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

    func testToolDescriptionAndChannel() {
        let tools = Dictionary(uniqueKeysWithValues: MeetMCPServer.tools.map { ($0["name"] as! String, $0) })
        let tool = tools["save_promise_comment"]
        let annotations = tool?["annotations"] as? [String: Any]
        XCTAssertEqual(annotations?["readOnlyHint"] as? Bool, false)
        XCTAssertEqual(annotations?["destructiveHint"] as? Bool, false)
        XCTAssertEqual(annotations?["idempotentHint"] as? Bool, false, "a repeated create adds a second comment")
        let lead = String(String.UnicodeScalarView((tool?["description"] as? String ?? "").unicodeScalars.prefix(512)))
        for text in ["replyTo", "one level", "only a comment you wrote", "not_own_comment", "never delete"] {
            XCTAssertTrue(lead.contains(text), text)
        }
        XCTAssertNil(tools["delete_promise_comment"], "agents never delete comments")
        XCTAssertTrue((tools["get_promise"]?["description"] as? String ?? "").contains("comments"))
        XCTAssertTrue(AgentChannel.isWrite(["operation": "save_promise_comment"]))
        XCTAssertTrue(AgentChannelError.unknownWriteOutcome(for: "save_promise_comment").message.contains("get_promise"))
        XCTAssertTrue(MeetMCPServer.instructions.contains("save_promise_comment"))
    }

    func testArgumentsAreValidatedBeforeTheApp() {
        for args: [String: Any] in [["promise": "x"], ["promise": "x", "body": "  "], ["body": "x"], ["id": "nope", "body": "x"],
                                    ["id": UUID().uuidString, "body": "x", "promise": "y"], ["id": UUID().uuidString, "body": "x", "replyTo": UUID().uuidString],
                                    ["promise": "x", "body": "y", "extra": 1], ["promise": "x", "body": NSNull()]] {
            XCTAssertThrowsError(try PromiseCommentSave(args), "\(args)") { XCTAssertEqual(($0 as? PromiseCommentError)?.code, "invalid_request") }
        }
    }

    func testCreateReplyEditOwnAndRefusalsThroughTheSocket() async throws {
        let db = try MeetDatabase(url: nil)
        let id = try promise(db)
        let ownerComment = try db.addPromiseComment(id, body: "Скинул ссылку")
        let rig = try rig(db); defer { rig.stop() }

        let created = try await call(rig, "save_promise_comment", ["promise": "прислать эмме фото с поездки", "body": "Проверил: **доступ есть**"])
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual(created["author"] as? String, "agent"); XCTAssertEqual(created["agentName"] as? String, "Dot")
        XCTAssertEqual(created["promiseId"] as? String, id.uuidString)
        let commentID = try XCTUnwrap(created["id"] as? String)

        let reply = try await call(rig, "save_promise_comment", ["promise": id.uuidString, "body": "И README готов", "replyTo": ownerComment.id.uuidString])
        XCTAssertEqual(reply["replyTo"] as? String, ownerComment.id.uuidString)
        await assertCode("invalid_request") {
            try await self.call(rig, "save_promise_comment", ["promise": id.uuidString, "body": "x", "replyTo": try XCTUnwrap(reply["id"] as? String)])
        }

        let edited = try await call(rig, "save_promise_comment", ["id": commentID, "body": "Проверил ещё раз"])
        XCTAssertEqual(edited["created"] as? Bool, false); XCTAssertEqual(edited["body"] as? String, "Проверил ещё раз")
        XCTAssertNotEqual(edited["updatedAt"] as? String, edited["createdAt"] as? String)
        await assertCode("not_own_comment") { try await self.call(rig, "save_promise_comment", ["id": ownerComment.id.uuidString, "body": "x"]) }
        await assertCode("comment_not_found") { try await self.call(rig, "save_promise_comment", ["id": UUID().uuidString, "body": "x"]) }
        await assertCode("promise_not_found") { try await self.call(rig, "save_promise_comment", ["promise": UUID().uuidString, "body": "x"]) }
        await assertCode("promise_not_found") { try await self.call(rig, "save_promise_comment", ["promise": "Нет такого", "body": "x"]) }
        _ = try promise(db, "Близнец"); _ = try promise(db, "Близнец")
        await assertCode("ambiguous") { try await self.call(rig, "save_promise_comment", ["promise": "Близнец", "body": "x"]) }

        // Another agent cannot edit Dot's comment.
        let other = try self.rig(db, agent: "Claude"); defer { other.stop() }
        await assertCode("not_own_comment") { try await self.call(other, "save_promise_comment", ["id": commentID, "body": "x"]) }

        // get_promise returns threads with replies.
        let detail = try await call(rig, "get_promise", ["id": id.uuidString])
        let comments = try XCTUnwrap(detail["comments"] as? [[String: Any]])
        XCTAssertEqual(comments.map { $0["body"] as? String }, ["Скинул ссылку", "Проверил ещё раз"])
        XCTAssertEqual(comments[0]["author"] as? String, "owner"); XCTAssertNil(comments[0]["agentName"])
        XCTAssertEqual((comments[0]["replies"] as? [[String: Any]])?.map { $0["body"] as? String }, ["И README готов"])
        XCTAssertEqual((comments[1]["replies"] as? [[String: Any]])?.count, 0)
    }
}
