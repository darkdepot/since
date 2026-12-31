import XCTest
import GRDB
@testable import SinceKit

/// Since Promises wiring: the database store behind the screens, the meeting tab,
/// the line under a transcript line, «Said at the meeting», and promises on live
/// calendar meetings that are not stored yet.
@MainActor final class PromisesWiringTests: XCTestCase {
    private let now = calendarDate("2026-11-20T08:00:00Z")

    private func waitUntil(_ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    // MARK: Database store

    func testDatabaseStoreFollowsAgentWritesAndOwnerEdits() async throws {
        let db = try AppDatabase(url: nil)
        let (first, _) = try PromisesTests.recordings(db)
        let store = DatabasePromisesStore(database: db, now: { self.now })
        let promises = PromisesModel(store: store, ownerName: "Робин Монтгомери", timeZone: .gmt, now: { self.now })
        XCTAssertTrue(promises.isEmpty)

        // The agent creates with a quote: the open model sees it without a reload.
        let agentRow = try db.createPromise(PromiseDraft(title: "Кевин: таблица расходов на ремонт", direction: .owed, personName: "Кевин",
                                                         cardID: first, quote: "Я пришлю таблицу расходов на ремонт", quoteAt: 40),
                                            by: .agent("Dot")).promise
        await waitUntil(promises.store.promise(id: agentRow.id) != nil)
        let promise = try XCTUnwrap(promises.store.promise(id: agentRow.id))
        XCTAssertEqual(promise.status, .new)
        XCTAssertEqual(promises.meeting(promise)?.title, "Ремонт кухни")
        XCTAssertEqual(promises.activity(promise).first?.actor, "Dot")
        XCTAssertEqual(promises.activity(promise).first?.text, "created the promise from Ремонт кухни")

        // Owner edits go through the same write layer, with «You» in Activity.
        promises.setTitle("Кевин: таблица ремонта", for: promise.id)
        promises.setDue(PromisesModel.dayStart("2026-11-18"), for: promise.id)
        promises.setStatus(.inProgress, for: promise.id)
        XCTAssertNil(promises.editError)
        await waitUntil(promises.store.promise(id: promise.id)?.status == .inProgress)
        var current = try XCTUnwrap(promises.store.promise(id: promise.id))
        XCTAssertEqual(current.title, "Кевин: таблица ремонта")
        XCTAssertEqual(current.dueDate, "2026-11-18")
        XCTAssertEqual(promises.urgency(current), .overdue)
        XCTAssertEqual(promises.activity(current).suffix(3).map(\.actor), ["You", "You", "You"])

        // Agent close with a verified quote, then the owner reopens: the old proof is spent.
        _ = try db.setPromiseStatus(promise.id, .done, proof: PromiseProof(quote: "Кстати, я уже скинул данные в облако вчера", at: 150), by: .agent("Dot"))
        await waitUntil(promises.store.promise(id: promise.id)?.status == .done)
        current = try XCTUnwrap(promises.store.promise(id: promise.id))
        let card = try XCTUnwrap(promises.closure(current))
        XCTAssertEqual(card.agent, "Dot"); XCTAssertEqual(card.proof?.speaker, "Кевин"); XCTAssertEqual(card.proof?.time, "02:30")
        XCTAssertEqual(promises.closedBy(current), "Dot")
        promises.reopen(promise.id)
        await waitUntil(promises.store.promise(id: promise.id)?.status == .inProgress)
        XCTAssertThrowsError(try db.setPromiseStatus(promise.id, .done, proof: PromiseProof(quote: "Кстати, я уже скинул данные в облако вчера", at: 150),
                                                     by: .agent("Dot"))) { XCTAssertEqual($0 as? PromiseError, .proofReused) }
        // Agent cancel with a reason shows on the close card.
        _ = try db.setPromiseStatus(promise.id, .canceled, reason: "Кевин ушёл из проекта", by: .agent("Dot"))
        await waitUntil(promises.store.promise(id: promise.id)?.status == .canceled)
        XCTAssertEqual(promises.closure(try XCTUnwrap(promises.store.promise(id: promise.id)))?.reason, "Кевин ушёл из проекта")

        // Links: add, duplicate, remove.
        try promises.addLink(url: "linear.app/acme/issue/I-210/bin", title: "", to: promise.id)
        await waitUntil(promises.links(current).count == 1)
        XCTAssertThrowsError(try promises.addLink(url: "https://linear.app/acme/issue/I-210/bin", title: "", to: promise.id)) {
            XCTAssertEqual($0 as? PromisesStoreError, .duplicateLink)
        }
        promises.removeLink(try XCTUnwrap(promises.links(current).first))
        await waitUntil(promises.links(current).isEmpty)
        let texts = promises.activity(try XCTUnwrap(promises.store.promise(id: promise.id))).map(\.text)
        XCTAssertTrue(texts.contains("linked I-210 from Linear")); XCTAssertTrue(texts.contains("removed I-210"), "\(texts)")

        // English errors for the owner.
        promises.setTitle(String(repeating: "x", count: 201), for: promise.id)
        XCTAssertEqual(promises.editError, "Keep the title to one line of at most 200 characters.", "the field is named (UI-05)")
    }

    func testOwnerCreatesPromiseOnALiveCalendarMeetingAndItIsStored() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("live-promise", now.addingTimeInterval(-600), title: "Planning live")
        let live = NoteFeedItem(recording: nil, meeting: CalendarMeeting(event: event))
        let store = DatabasePromisesStore(database: db, feed: { [live] }, now: { self.now })
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { self.now })
        XCTAssertEqual(promises.recentMeetings.map(\.title), ["Planning live"], "Picker lists started feed meetings")
        promises.startNew(direction: .owe, cardID: event.meetingID)
        XCTAssertEqual(promises.draft.flatMap { $0.cardID.flatMap(promises.meeting(cardID:)) }?.title, "Planning live")
        promises.draft?.title = "Выслать Лоре план"
        promises.draft?.personName = "Лора"
        let created = try XCTUnwrap(promises.createDraft(), promises.editError ?? "")
        XCTAssertEqual(created.cardID, event.meetingID)
        let stored = try await db.writer.read { db in try MeetingCardResolver.resolve(event.meetingID, in: db) }
        XCTAssertEqual(stored.title, "Planning live", "The calendar meeting is stored with the promise")
        await waitUntil(promises.meetingPromises(cardID: event.meetingID).count == 1)

        // Moving an existing promise to another live meeting stores that one too.
        let other = meetingEvent("live-other", now.addingTimeInterval(-7200), title: "Other live")
        let store2 = DatabasePromisesStore(database: db, feed: { [NoteFeedItem(recording: nil, meeting: CalendarMeeting(event: other))] }, now: { self.now })
        try store2.apply(.meeting(other.meetingID), to: created.id)
        XCTAssertEqual(try db.promise(created.id)?.promise.cardID, other.meetingID)
    }

    func testAgentCreatesPromiseOnALiveCalendarMeeting() async throws {
        let db = try AppDatabase(url: nil)
        let live = meetingEvent("live-agent", now.addingTimeInterval(3600), title: "Planning live")
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([live]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let request: [String: Any] = ["operation": "save_promise", "protocol": AgentChannel.version, "migration": AppDatabase.latestMigration,
                                      "agent": "Dot", "title": "Выслать Лоре план", "direction": "owe", "personName": "Лора",
                                      "meeting": "Planning live"]
        let created = try await app.respond(request)
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual((created["meeting"] as? [String: Any])?["id"] as? String, live.meetingID.uuidString)
        XCTAssertEqual((created["meeting"] as? [String: Any])?["title"] as? String, "Planning live")
        let repeated = try await app.respond(request.merging(["meeting": live.meetingID.uuidString]) { $1 })
        XCTAssertEqual(repeated["created"] as? Bool, false, "The stored meeting resolves the second time")
        do { _ = try await app.respond(request.merging(["meeting": "No such meeting"]) { $1 }); XCTFail("Unknown meeting accepted") }
        catch { XCTAssertTrue(error is CardReadError, "\(error)") }
    }

    // MARK: Meeting tab, transcript line, «Said at the meeting»

    func testMeetingTabMarksAndJumpToTheLine() throws {
        let card = UUID(), other = UUID()
        let start = PromisesPreview.now
        let owe = Promise(title: "Выслать приглашение на демо", status: .new, direction: .owe, personName: "Лора", cardID: card,
                          quote: "вышлю приглашение на ужин", quoteAt: 70, createdAt: start)
        let owed = Promise(title: "Таблица расходов на ремонт", status: .done, direction: .owed, personName: "Кевин", cardID: card,
                           quote: "Я пришлю таблицу расходов на ремонт", quoteAt: 41, closedAt: start, createdAt: start)
        let lost = Promise(title: "Цитата не найдена", direction: .owed, personName: "Кевин", cardID: card,
                           quote: "этих слов не было", quoteAt: 99, createdAt: start)
        let elsewhere = Promise(title: "Другая встреча", direction: .owe, personName: "Лора", cardID: other, createdAt: start)
        let noCard = Promise(title: "Без встречи", direction: .owe, personName: "Лора", quote: "вышлю приглашение на ужин", quoteAt: 70, createdAt: start)
        let store = InMemoryPromisesStore(promises: [owe, owed, lost, elsewhere, noCard],
                                          meetings: [PromiseMeeting(id: card, title: "Ремонт кухни", date: start)],
                                          transcripts: [card: PromisesTests.firstTranscript], now: { start })
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { start })

        let groups = promises.meetingGroups(cardID: card)
        XCTAssertEqual(groups.map(\.title), ["I owe", "Owed to me"])
        XCTAssertEqual(groups[1].promises.map(\.title), ["Цитата не найдена", "Таблица расходов на ремонт"], "Open first, closed stay on the meeting")
        XCTAssertTrue(promises.meetingGroups(cardID: UUID()).isEmpty, "Empty meeting tab")

        let utterances = try XCTUnwrap(TranscriptUtterance.parse(PromisesTests.firstTranscript))
        let marks = promises.marks(cardID: card, utterances: utterances)
        XCTAssertEqual(marks[3]?.map(\.title), ["Выслать приглашение на демо"], "Лора · 1:10, not Робин · 1:10")
        XCTAssertEqual(marks[1]?.map(\.title), ["Таблица расходов на ремонт"], "A second off still finds the quote")
        XCTAssertEqual(marks.values.joined().count, 2, "A quote that is not in the transcript has no line")

        XCTAssertEqual(promises.jump(for: owe)?.utterance, 3)
        XCTAssertEqual(promises.jump(for: owe)?.cardID, card)
        XCTAssertNil(promises.jump(for: lost)?.utterance, "Not found: the transcript opens at the top")
        XCTAssertNil(promises.jump(for: noCard), "Without a meeting there is nowhere to go")
        var opened: PromiseJump?
        promises.openMeeting = { opened = $0 }
        promises.present(owe.id)
        promises.goToQuote(owe)
        XCTAssertEqual(opened?.utterance, 3)
        XCTAssertNil(promises.modalPromiseID, "The window closes when the transcript opens")
    }

    // MARK: QA findings

    func testOpenPageFromTheWindowLeavesTheMeetingAndLinkMessagesAreSpecific() async throws {
        let promises = PromisesPreview.model()
        var left = false
        promises.leaveMeeting = { left = true }
        let id = promises.groups[0].promises[0].id
        promises.present(id)
        promises.openModalAsPage()
        XCTAssertTrue(left, "Open page leaves the meeting page, else the meeting keeps the window's place")
        XCTAssertEqual(promises.selectedPromiseID, id); XCTAssertTrue(promises.isActive)
        XCTAssertEqual(NoteLinkEditor.message(for: PromisesStoreError.duplicateLink), "This link is already on the promise.")

        // A link title typed in the Linear card is stored.
        let db = try AppDatabase(url: nil)
        let store = DatabasePromisesStore(database: db, now: { self.now })
        let model = PromisesModel(store: store, timeZone: .gmt, now: { self.now })
        let row = try db.createPromise(PromiseDraft(title: "X", direction: .owe, personName: "Лора")).promise
        try model.addLink(url: "github.com/acme/since/pull/80", title: "PR 80", to: row.id)
        XCTAssertEqual(try db.promise(row.id)?.links.first?.title, "PR 80")
    }

    func testMeetingTabOnlyShowsWhenTheHostHasPromises() {
        XCTAssertEqual(NoteTab.allCases.map(\.rawValue), ["Summary", "Notes", "Promises", "Transcript"])
        XCTAssertFalse(NoteCopy(noteID: UUID(), tab: .promises).isAvailable)
    }
}

extension PromisesModel {
    static func dayStart(_ value: String) -> Date { ISO8601DateFormatter().date(from: value + "T00:00:00Z")! }
}
