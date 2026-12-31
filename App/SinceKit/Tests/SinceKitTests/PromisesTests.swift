import XCTest
import GRDB
@testable import MeetKit

/// Meet Promises storage, line address and write layer.
@MainActor final class PromisesTests: XCTestCase {
    static let start = calendarDate("2026-11-12T10:00:00Z")
    static let firstTranscript = """
        **Робин** · 0:05
        Привет всем, начинаем созвон по ремонту кухни.

        **Кевин** · 0:40
        Я пришлю таблицу расходов на ремонт до пятницы.

        **Робин** · 1:10
        Отлично, жду таблицу.

        **Лора** · 1:10
        И ещё я вышлю приглашение на ужин завтра.

        **Кевин** · 2:30
        Кстати, я уже скинул данные в облако вчера.
        """
    static let secondTranscript = """
        **Кевин** · 0:12
        Таблицу расходов на ремонт я пришлю, как обещал.

        **Speaker 2** · 5:03
        Кевин уже скинул данные в облако, проверьте.
        """
    static func recordings(_ db: MeetDatabase) throws -> (first: UUID, second: UUID) {
        let first = try XCTUnwrap(db.save(recording: PlaudRecording(id: "bin-1", name: "Ремонт кухни", start: start, duration: 600), transcript: firstTranscript))
        let second = try XCTUnwrap(db.save(recording: PlaudRecording(id: "bin-2", name: "Ремонт кухни: продолжение", start: start.addingTimeInterval(7 * 86_400), duration: 600),
                                           transcript: secondTranscript))
        return (first.id, second.id)
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Any) {
        do { _ = try body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }
    private let dot = PromiseActor.agent("Dot")

    // MARK: Storage

    func testMigrationCreatesStrictTablesAndDeletionDropsLinksAndEvents() throws {
        let db = try MeetDatabase(url: nil)
        XCTAssertEqual(MeetDatabase.latestMigration, expectedLatestMeetMigrationID)
        try db.writer.read { database in
            for table in ["promises", "promiseLinks", "promiseEvents"] {
                XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT strict FROM pragma_table_list WHERE name = ?", arguments: [table]), 1, table)
            }
        }
        let promise = try db.createPromise(PromiseDraft(title: "Send invite", direction: .owe, personName: "Лора", url: "linear.app/x/issue/I-1")).promise
        XCTAssertEqual(try db.promise(promise.id)?.links.count, 1)
        try db.deletePromise(promise.id)
        XCTAssertNil(try db.promise(promise.id))
        try db.writer.read { database in
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM promiseLinks"), 0)
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM promiseEvents"), 0)
        }
        XCTAssertThrowsError(try db.deletePromise(promise.id))
    }

    func testCardTextTableMovesErasesAndKeepsPromisesOnEraseAll() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try Self.recordings(db)
        let calendar = UUID()
        let promise = try db.createPromise(PromiseDraft(title: "Таблица расходов на ремонт", direction: .owed, personName: "Кевин",
                                                        cardID: first, quote: "Я пришлю таблицу расходов на ремонт", quoteAt: 40)).promise
        _ = try db.mentionPromise(promise.id, cardID: second, quote: "Таблицу расходов на ремонт я пришлю", at: 12, by: dot)
        try await db.notesModel.changeCards { _, texts in
            XCTAssertTrue(try texts.hasText(first))
            XCTAssertFalse(try texts.hasText(second), "a mention alone does not keep a card")
            try texts.move(from: first, to: calendar)
        }
        var detail = try XCTUnwrap(try db.promise(promise.id))
        XCTAssertEqual(detail.promise.cardID, calendar)
        XCTAssertEqual(detail.events.first?.cardID, calendar, "history follows the card")
        try await db.notesModel.changeCards { _, texts in try texts.erase(calendar); try texts.erase(second) }
        detail = try XCTUnwrap(try db.promise(promise.id))
        XCTAssertNil(detail.promise.cardID)
        XCTAssertEqual(detail.promise.quote, "Я пришлю таблицу расходов на ремонт", "the quote stays without the meeting")
        XCTAssertTrue(detail.events.allSatisfy { $0.cardID == nil })
        try await db.deleteLocalData()
        XCTAssertNotNil(try db.promise(promise.id), "eraseAll never touches promises")
    }

    func testDeletingPersonClearsPersonIDAndKeepsName() throws {
        let db = try MeetDatabase(url: nil)
        let person = try db.savePerson(email: "kevin@example.com", PersonChanges(name: "Кевин Паркер")).person
        let promise = try db.createPromise(PromiseDraft(title: "Таблица ремонта", direction: .owed, personID: person.id)).promise
        XCTAssertEqual(promise.personName, "Кевин Паркер", "personName is always filled")
        XCTAssertEqual(try db.promises(PromiseQuery(personID: person.id)).first?.person?.email, "kevin@example.com")
        try db.deletePerson(person.id)
        let after = try XCTUnwrap(try db.promise(promise.id)?.promise)
        XCTAssertNil(after.personID)
        XCTAssertEqual(after.personName, "Кевин Паркер")
    }

    // MARK: Line address

    func testLocateFollowsTheFourRules() throws {
        let index = try XCTUnwrap(PromiseTranscriptIndex(transcript: Self.firstTranscript))
        XCTAssertEqual(index.locate(at: 70, quote: "вышлю приглашение на ужин")?.speaker, "Лора", "1: same second and quote among two lines of 1:10")
        let shifted = try XCTUnwrap(index.locate(at: 72, quote: "я пришлю таблицу"))
        XCTAssertEqual(shifted.timecode, "0:40"); XCTAssertTrue(shifted.quoteFound, "2: the quote closest to the second")
        let only = try XCTUnwrap(index.locate(at: 150, quote: "совсем другие слова"))
        XCTAssertEqual(only.speaker, "Кевин"); XCTAssertFalse(only.quoteFound, "3: the only line of the second")
        XCTAssertNil(index.locate(at: 70, quote: "совсем другие слова"), "two lines share 1:10: no anchor without the quote")
        XCTAssertNil(index.locate(at: 99, quote: "нет такого"), "4: no anchor")
        XCTAssertEqual(index.locate(at: 40, quote: "ришлю табл")?.quoteFound, false, "quotes match whole words")
        XCTAssertEqual(index.locate(at: 40, quote: "«Я ПРИШЛЮ таблицу расходов на ремонт»")?.utterance, 1, "case and punctuation do not matter")
        let renamed = Self.firstTranscript.replacingOccurrences(of: "**Кевин**", with: "**Speaker 1**")
        XCTAssertEqual(PromiseTranscriptIndex(transcript: renamed)?.locate(at: 40, quote: "я пришлю таблицу")?.utterance, 1, "speaker rename keeps the line")
        XCTAssertNil(PromiseTranscriptIndex(transcript: "plain text"))
    }

    func testVerifiesIsStrictWithinTwoSeconds() throws {
        let index = try XCTUnwrap(PromiseTranscriptIndex(transcript: Self.firstTranscript))
        XCTAssertTrue(index.verifies(at: 150, quote: "я уже скинул данные в облако"))
        XCTAssertTrue(index.verifies(at: 152, quote: "я уже скинул данные в облако"))
        XCTAssertFalse(index.verifies(at: 153, quote: "я уже скинул данные в облако"), "3 s away is out of the window")
        XCTAssertFalse(index.verifies(at: 40, quote: "я уже скинул данные в облако вчера"),
                       "a foreign quote at a real second of another line is rejected")
        XCTAssertNotNil(index.locate(at: 40, quote: "я уже скинул данные в облако вчера"), "locate still finds it for navigation")
        XCTAssertFalse(index.verifies(at: 150, quote: "совсем другие слова"), "no only-line-of-the-second fallback")
        // N4: no minimum length; a short quote still has to be whole words of a line near at.
        XCTAssertTrue(index.verifies(at: 150, quote: "скинул"))
        XCTAssertTrue(index.verifies(at: 151, quote: "облако?"))
        XCTAssertFalse(index.verifies(at: 150, quote: "скину"), "whole words only")
        XCTAssertFalse(index.verifies(at: 40, quote: "скинул"), "a short quote of another line is rejected")
        XCTAssertFalse(index.verifies(at: 150, quote: "?!"), "punctuation alone is no quote")
    }

    func testSecondsAndTimecodes() {
        XCTAssertEqual(PromiseTranscriptIndex.seconds("48:25"), 2905)
        XCTAssertEqual(PromiseTranscriptIndex.seconds("75:00"), 4500, "Plaud minutes go past 59")
        XCTAssertEqual(PromiseTranscriptIndex.seconds("1:02:03"), 3723)
        XCTAssertNil(PromiseTranscriptIndex.seconds("1:61")); XCTAssertNil(PromiseTranscriptIndex.seconds("abc")); XCTAssertNil(PromiseTranscriptIndex.seconds("12"))
        XCTAssertEqual(PromiseTranscriptIndex.timecode(2905), "48:25")
        XCTAssertEqual(PromiseTranscriptIndex.timecode(3723), "1:02:03")
    }

    func testMarksPlacePromisesUnderTheirLines() throws {
        let db = try MeetDatabase(url: nil)
        let (first, _) = try Self.recordings(db)
        let a = try db.createPromise(PromiseDraft(title: "Invite", direction: .owed, personName: "Лора", cardID: first, quote: "вышлю приглашение", quoteAt: 70)).promise
        _ = try db.createPromise(PromiseDraft(title: "No quote", direction: .owe, personName: "Лора", cardID: first))
        let index = try XCTUnwrap(PromiseTranscriptIndex(transcript: Self.firstTranscript))
        let marks = index.marks(for: try db.promises(.meeting(first)).map(\.promise))
        XCTAssertEqual(marks.mapValues { $0.map(\.id) }, [3: [a.id]])
        XCTAssertEqual(a.quoteSpeaker, "Лора", "the speaker is taken from the located line")
    }

    // MARK: Write layer

    func testOwnerFieldsWriteOneEventEachAndClosedAtFollowsStatus() throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try Self.recordings(db)
        var promise = try db.createPromise(PromiseDraft(title: "Выслать Лоре приглашение", status: .todo, direction: .owe, personName: "Лора",
                                                        dueText: "до пятницы", cardID: first)).promise
        XCTAssertEqual(promise.status, .todo, "the owner picks any status")
        promise = try db.updatePromise(promise.id, PromiseChanges(title: "Выслать Лоре приглашение на ужин", description: "Демо в среду",
                                                                  dueDate: "2026-11-14", meeting: .set(second)))
        XCTAssertEqual(promise.dueDate, "2026-11-14"); XCTAssertEqual(promise.cardID, second)
        _ = try db.updatePromise(promise.id, PromiseChanges(title: "Выслать Лоре приглашение на ужин"))
        let fields = try XCTUnwrap(try db.promise(promise.id)).events.filter { $0.kind == .field }
        XCTAssertEqual(fields.map(\.field), ["title", "description", "dueDate", "meeting"], "unchanged values write nothing")
        XCTAssertTrue(fields.allSatisfy(\.isOwner))
        XCTAssertNil(promise.closedAt)
        promise = try db.setPromiseStatus(promise.id, .done)
        XCTAssertNotNil(promise.closedAt, "the owner closes without proof")
        XCTAssertEqual(try db.promise(promise.id)?.closure?.byAgent, false)
        promise = try db.setPromiseStatus(promise.id, .todo)
        XCTAssertNil(promise.closedAt)
        assertCode("invalid_request") { try db.updatePromise(promise.id, PromiseChanges(dueDate: "14.11.2026")) }
        assertCode("invalid_request") { try db.updatePromise(promise.id, PromiseChanges(title: "  ")) }
        assertCode("invalid_request") { try db.createPromise(PromiseDraft(title: "Nobody", direction: .owe)) }
        assertCode("invalid_request") { try db.createPromise(PromiseDraft(title: "Quote without meeting", direction: .owe, personName: "Лора", quote: "x", quoteAt: 1)) }
    }

    func testAgentCreatesOnlyNewAndRepeatsReturnTheSamePromise() throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try Self.recordings(db)
        assertCode("invalid_request") { try db.createPromise(PromiseDraft(title: "X", status: .todo, direction: .owe, personName: "Лора"), by: dot) }
        let draft = PromiseDraft(title: "Кевин: таблица расходов на ремонт", direction: .owed, personName: "Кевин", cardID: first,
                                 quote: "Я пришлю таблицу расходов на ремонт", quoteAt: 40)
        let created = try db.createPromise(draft, by: dot)
        XCTAssertTrue(created.created); XCTAssertEqual(created.promise.status, .new)
        var repeated = draft; repeated.title = "  кевин:  Таблица расходов на ремонт! "
        let again = try db.createPromise(repeated, by: dot)
        XCTAssertFalse(again.created); XCTAssertEqual(again.promise.id, created.promise.id, "the normalized title matches")
        var other = draft; other.direction = .owe
        XCTAssertTrue(try db.createPromise(other, by: dot).created, "another direction is another promise")
        XCTAssertTrue(try db.createPromise(draft).created, "the owner may create the same text again")
        XCTAssertEqual(try db.promises().count, 3)
        // The same promise said at the next meeting joins the history; the status stays.
        _ = try db.setPromiseStatus(created.promise.id, .todo)
        let mentioned = try db.mentionPromise(created.promise.id, cardID: second, quote: "Таблицу расходов на ремонт я пришлю", at: 12, by: dot)
        XCTAssertEqual(mentioned.status, .todo)
        _ = try db.mentionPromise(created.promise.id, cardID: second, quote: "Таблицу расходов на ремонт я пришлю", at: 12, by: dot)
        let mentions = try XCTUnwrap(try db.promise(created.promise.id)).events.filter { $0.kind == .mention }
        XCTAssertEqual(mentions.count, 1, "a repeated mention adds nothing")
        XCTAssertEqual(mentions.first?.cardID, second); XCTAssertEqual(mentions.first?.agent, "Dot"); XCTAssertEqual(mentions.first?.quoteSpeaker, "Кевин")
        XCTAssertEqual(try db.promises().count, 3)
    }

    func testAgentClosesOnlyWithProofAndOwnerReopenRestores() throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try Self.recordings(db)
        let id = try db.createPromise(PromiseDraft(title: "Кевин: данные в облако", direction: .owed, personName: "Кевин", cardID: first), by: dot).promise.id
        _ = try db.setPromiseStatus(id, .inProgress, by: dot)
        // No proof, a foreign quote, or a far second: refused, the status stays.
        assertCode("proof_required") { try db.setPromiseStatus(id, .done, by: self.dot) }
        assertCode("proof_required") { try db.setPromiseStatus(id, .done, proof: PromiseProof(quote: "я уже скинул данные в облако вчера", at: 40), by: self.dot) }
        assertCode("proof_required") { try db.setPromiseStatus(id, .done, proof: PromiseProof(cardID: second, quote: "Кевин уже скинул данные в облако", at: 300), by: self.dot) }
        XCTAssertEqual(try db.promise(id)?.promise.status, .inProgress)
        XCTAssertEqual(try db.promise(id)?.events.filter { $0.kind == .status }.count, 1)
        // A real line at the next meeting closes it with the agent's mark and quote.
        let proof = PromiseProof(cardID: second, quote: "Кевин уже скинул данные в облако", at: 303)
        XCTAssertEqual(try db.setPromiseStatus(id, .done, proof: proof, by: dot).status, .done)
        let closure = try XCTUnwrap(try db.promise(id)?.closure)
        XCTAssertTrue(closure.byAgent); XCTAssertEqual(closure.agent, "Dot")
        XCTAssertEqual(closure.proofQuote, "Кевин уже скинул данные в облако"); XCTAssertEqual(closure.proofCardID, second)
        XCTAssertEqual(closure.proofSpeaker, "Speaker 2")
        XCTAssertEqual(try db.setPromiseStatus(id, .done, proof: proof, by: dot).status, .done, "repeating while done changes nothing")
        let reopened = try db.reopenPromise(id)
        XCTAssertEqual(reopened.status, .inProgress, "Reopen restores the status before the agent's closure")
        XCTAssertNil(reopened.closedAt); XCTAssertNil(try db.promise(id)?.closure)
        XCTAssertEqual(try db.promise(id)?.events.last?.note, "reopen")
        XCTAssertTrue(try db.promise(id)?.events.last?.isOwner == true)
        assertCode("proof_reused") { try db.setPromiseStatus(id, .done, proof: proof, by: self.dot) }
        assertCode("proof_reused") {
            try db.setPromiseStatus(id, .done, proof: PromiseProof(cardID: second, quote: "  кевин уже скинул данные в ОБЛАКО ", at: 303), by: self.dot)
        }
        let byLink = try db.setPromiseStatus(id, .done, proof: PromiseProof(url: "https://linear.app/acme/issue/I-301"), by: dot)
        XCTAssertEqual(byLink.status, .done, "a new proof closes again")
        let detail = try XCTUnwrap(try db.promise(id))
        XCTAssertEqual(detail.closure?.proofURL, "https://linear.app/acme/issue/I-301")
        XCTAssertEqual(detail.links.map(\.url), ["https://linear.app/acme/issue/I-301"], "a link proof is also a link")
        _ = try db.reopenPromise(id)
        assertCode("proof_reused") { try db.setPromiseStatus(id, .done, proof: PromiseProof(url: "linear.app/acme/issue/I-301/"), by: self.dot) }
    }

    func testAgentCancelsOnlyWithReason() throws {
        let db = try MeetDatabase(url: nil)
        let id = try db.createPromise(PromiseDraft(title: "Сверить бюджет праздника", direction: .owe, personName: "Лора"), by: dot).promise.id
        assertCode("reason_required") { try db.setPromiseStatus(id, .canceled, by: self.dot) }
        assertCode("reason_required") { try db.setPromiseStatus(id, .canceled, reason: "   ", by: self.dot) }
        let canceled = try db.setPromiseStatus(id, .canceled, reason: "Владелец больше не ждёт", by: dot)
        XCTAssertEqual(canceled.status, .canceled); XCTAssertNotNil(canceled.closedAt)
        let closure = try XCTUnwrap(try db.promise(id)?.closure)
        XCTAssertEqual(closure.reason, "Владелец больше не ждёт"); XCTAssertEqual(closure.agent, "Dot")
        XCTAssertEqual(try db.reopenPromise(id).status, .new)
        XCTAssertEqual(try db.setPromiseStatus(id, .canceled).status, .canceled, "the owner cancels without a reason")
    }

    func testLinksDoNotDuplicateAndWriteHistory() throws {
        let db = try MeetDatabase(url: nil)
        let id = try db.createPromise(PromiseDraft(title: "Bank data", direction: .owe, personName: "Эмма")).promise.id
        let first = try db.addPromiseLink(id, url: "linear.app/acme/issue/I-5", title: "I-5", by: dot)
        let again = try db.addPromiseLink(id, url: "HTTPS://LINEAR.APP/acme/issue/I-5/")
        XCTAssertTrue(first.created); XCTAssertFalse(again.created); XCTAssertEqual(again.link.id, first.link.id)
        try db.removePromiseLink(first.link.id)
        let detail = try XCTUnwrap(try db.promise(id))
        XCTAssertTrue(detail.links.isEmpty)
        XCTAssertEqual(detail.events.filter { $0.kind == .link }.map { [$0.agent, $0.newValue, $0.oldValue] },
                       [["Dot", "https://linear.app/acme/issue/I-5", ""], ["", "", "https://linear.app/acme/issue/I-5"]])
        XCTAssertThrowsError(try db.addPromiseLink(id, url: "ftp://example.com"))
    }

    func testTabsMeetingAndPersonQueriesAndOrder() throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try Self.recordings(db)
        let now = calendarDate("2026-11-20T10:00:00Z")
        func make(_ title: String, _ direction: PromiseDirection, due: String = "", card: UUID? = nil, at offset: TimeInterval) throws -> UUID {
            try db.createPromise(PromiseDraft(title: title, direction: direction, personName: "Лора", dueDate: due, cardID: card),
                                 at: now.addingTimeInterval(offset)).promise.id
        }
        let undated = try make("Undated owe", .owe, card: first, at: 0)
        let late = try make("Due 20", .owe, due: "2026-11-20", at: 1)
        let soon = try make("Due 14", .owed, due: "2026-11-14", card: first, at: 2)
        let newest = try make("Undated newest", .owed, card: second, at: 3)
        let oldDone = try make("Done long ago", .owe, at: 4), freshDone = try make("Done now", .owed, at: 5)
        _ = try db.setPromiseStatus(oldDone, .done, at: now.addingTimeInterval(-10 * 86_400))
        _ = try db.setPromiseStatus(freshDone, .canceled, at: now)
        XCTAssertEqual(try db.promises(.tab(.all)).map(\.id), [soon, late, newest, undated], "due first, undated last, newest first")
        XCTAssertEqual(try db.promises(.tab(.owe)).map(\.id), [late, undated])
        XCTAssertEqual(try db.promises(.tab(.owed)).map(\.id), [soon, newest])
        XCTAssertEqual(try db.promises(.tab(.done, closedSince: now.addingTimeInterval(-7 * 86_400))).map(\.id), [freshDone])
        XCTAssertEqual(Set(try db.promises(.tab(.done, closedSince: nil)).map(\.id)), [oldDone, freshDone])
        let meeting = try db.promises(.meeting(first))
        XCTAssertEqual(meeting.map(\.id), [soon, undated])
        XCTAssertEqual(meeting.first?.meetingTitle, "Ремонт кухни")
        XCTAssertEqual(meeting.first?.meetingDate, "2026-11-12T10:00:00.000Z")
        XCTAssertEqual(try db.promises(PromiseQuery(text: "due 1")).map(\.id), [soon], "word prefixes")
    }

    func testObservationFollowsWrites() async throws {
        let db = try MeetDatabase(url: nil)
        @MainActor final class Recorder { var lists: [[String]] = []; var details: [PromiseStatus?] = [] }
        let seen = Recorder()
        let id = try db.createPromise(PromiseDraft(title: "Observed", direction: .owe, personName: "Лора")).promise.id
        let list = db.observePromises(.tab(.owe), onError: { XCTFail("\($0)") }) { seen.lists.append($0.map(\.promise.title)) }
        let detail = db.observePromise(id, onError: { XCTFail("\($0)") }) { seen.details.append($0?.promise.status) }
        defer { list.cancel(); detail.cancel() }
        _ = try db.updatePromise(id, PromiseChanges(title: "Observed 2"))
        _ = try db.setPromiseStatus(id, .done)
        for _ in 0..<50 where seen.details.last != .done || seen.lists.last != [] { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(seen.lists.first, ["Observed"]); XCTAssertEqual(seen.lists.last, [], "done leaves the open tab")
        XCTAssertEqual(seen.details.first, .new); XCTAssertEqual(seen.details.last, .done)
    }
}
