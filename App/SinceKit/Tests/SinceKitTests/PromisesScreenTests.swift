import XCTest
@testable import MeetKit

/// Promises screen layer over `InMemoryPromisesStore`.
@MainActor final class PromisesScreenTests: XCTestCase {
    func testAllTabGroupsByDirectionInTheMockupOrder() {
        let promises = PromisesPreview.model()
        let groups = promises.groups
        XCTAssertEqual(groups.map(\.title), ["I owe", "Owed to me"])
        // By stage: Triage, Backlog, Unstarted, Started, then closed.
        XCTAssertEqual(groups[0].promises.map(\.title), ["Выслать Лоре приглашение на новоселье", "Прислать Эмме фото и маршрут поездки",
                                                         "Скинуть Норе пример хорошего резюме", "Собрать Лоре идеи подарка на юбилей"])
        XCTAssertEqual(groups[1].promises.map(\.title), ["Майк: сравнение тарифов на связь", "Лора: бюджет праздника и список гостей",
                                                         "Нора: план переезда в новый офис"])
        XCTAssertFalse(groups.flatMap(\.promises).contains { $0.status.isClosed }, "UI-31: closed promises are hidden by default")
    }

    func testDirectionAndStatusAreSeparateFilters() {
        let promises = PromisesPreview.model()
        XCTAssertEqual(promises.statusFilter, .open)
        XCTAssertEqual(PromiseTab.directions.map(\.title), ["All", "I owe", "Owed to me"])
        XCTAssertEqual(PromiseStatusFilter.allCases.map(\.title), ["Open", "Closed"])
        promises.tab = .owe
        XCTAssertEqual(promises.groups.map(\.title), ["I owe"])
        XCTAssertTrue(promises.groups[0].promises.allSatisfy { $0.direction == .owe })
        promises.tab = .owed
        XCTAssertEqual(promises.groups.map(\.title), ["Owed to me"])
        XCTAssertEqual(promises.groups[0].promises.count, 3)
        promises.statusFilter = .closed
        XCTAssertEqual(promises.groups.flatMap(\.promises).map(\.title),
                       ["Кевин: таблица расходов и материалов на ремонт", "Уилл: условия аренды машины"], "Owed to me + Closed")
        promises.tab = .owe
        XCTAssertTrue(promises.groups.isEmpty, "no closed promise I owe")
        promises.tab = .all
        XCTAssertEqual(promises.groups.map(\.title), ["Owed to me"], "Empty I owe group is hidden")
    }

    func testClosedFilterShowsCanceledAndOldClosedPromises() throws {
        let later = PromisesPreview.now.addingTimeInterval(10 * 86400)
        let promises = PromisesPreview.model(now: later)
        let kevin = try XCTUnwrap(promises.store.allPromises().first { $0.title.hasPrefix("Кевин") })
        XCTAssertFalse(promises.groups.flatMap(\.promises).contains { $0.id == kevin.id }, "Open hides closed promises")
        let open = try XCTUnwrap(promises.store.allPromises().first { $0.title.hasPrefix("Майк") })
        promises.setStatus(.canceled, for: open.id)
        XCTAssertFalse(promises.groups.flatMap(\.promises).contains { $0.id == open.id }, "a canceled promise leaves Open")
        promises.statusFilter = .closed
        XCTAssertTrue(promises.groups.flatMap(\.promises).contains { $0.id == open.id }, "Closed shows canceled")
        XCTAssertTrue(promises.groups.flatMap(\.promises).contains { $0.id == kevin.id }, "Closed is not limited to a week")
    }

    func testNoDisplayOptionsTheOrderIsFixed() {
        let promises = PromisesPreview.model()
        // Status order by stage (Triage, Backlog, Unstarted, Started, Completed, Canceled), then newest first.
        XCTAssertEqual(promises.groups[0].promises.map(\.status), [.new, .new, .todo, .inProgress])
        XCTAssertEqual(promises.groups[1].promises.map(\.status), [.todo, .todo, .inProgress])
        promises.statusFilter = .closed
        XCTAssertEqual(promises.groups[0].promises.map(\.status), [.done, .done])
    }

    func testRowDataDueChipMeetingAndCounterparts() throws {
        let promises = PromisesPreview.model()
        let all = promises.groups.flatMap(\.promises)
        let telegram = try XCTUnwrap(all.first { $0.title.hasPrefix("Собрать") })
        XCTAssertEqual(promises.dueChip(telegram), "Nov 18")
        XCTAssertEqual(promises.urgency(telegram), .soon)
        XCTAssertEqual(promises.meeting(telegram)?.title, "Утренняя планёрка")
        XCTAssertEqual(promises.counterpart(telegram).person?.displayName, "Лора Кент")
        let vlad = try XCTUnwrap(promises.store.allPromises().first { $0.title.hasPrefix("Уилл") })
        XCTAssertNil(promises.counterpart(vlad).person, "Second side may be just a name")
        XCTAssertEqual(promises.counterpart(vlad).displayName, "Уилл")
        XCTAssertNil(promises.dueChip(vlad), "No empty due slot")
        let overdue = PromisesPreview.model(now: PromisesPreview.now.addingTimeInterval(3 * 86400))
        XCTAssertEqual(overdue.urgency(telegram), .overdue)
        XCTAssertEqual(promises.urgency(Promise(title: "x", status: .done, direction: .owe, personName: "A", dueDate: "2025-11-18",
                                                createdAt: PromisesPreview.now)), .later, "Closed promises are never urgent")
    }

    func testStatusChangesRecordEventsAndCloseDate() throws {
        let promises = PromisesPreview.model()
        let promise = try XCTUnwrap(promises.groups[0].promises.first)
        promises.setStatus(.done, for: promise.id)
        let done = try XCTUnwrap(promises.store.promise(id: promise.id))
        XCTAssertEqual(done.status, .done)
        XCTAssertEqual(done.closedAt, PromisesPreview.now)
        XCTAssertEqual(promises.activity(done).last?.text, "changed status from New to Done")
        XCTAssertEqual(promises.activity(done).last?.actor, "You")
        XCTAssertNil(promises.closure(done), "The owner's close has no agent card")
        promises.setStatus(.inProgress, for: promise.id)
        XCTAssertNil(promises.store.promise(id: promise.id)?.closedAt, "Leaving Done clears closedAt")
    }

    func testReopenAfterAgentCloseRestoresPreviousStatus() throws {
        let promises = PromisesPreview.pageModel(closedByAgent: true)
        let promise = try XCTUnwrap(promises.selectedPromise)
        XCTAssertEqual(promise.status, .done)
        let closure = try XCTUnwrap(promises.closure(promise))
        XCTAssertEqual(closure.agent, "Dot")
        XCTAssertEqual(closure.date, "Nov 19")
        XCTAssertEqual(closure.proof?.speaker, "Эмма")
        XCTAssertEqual(closure.proof?.time, "03:12")
        XCTAssertEqual(closure.proof?.meeting.map(promises.meetingDate), "Wed, Nov 19")
        XCTAssertEqual(promises.closedBy(promise), "Dot")
        XCTAssertEqual(promises.activity(promise).last?.text, "changed status from Todo to Done")
        XCTAssertEqual(promises.activity(promise).last?.actor, "Dot")
        XCTAssertFalse(promises.activity(promise).contains { $0.text.contains("MCP") }, "Agent name only, no «via MCP»")
        promises.reopen(promise.id)
        XCTAssertEqual(promises.store.promise(id: promise.id)?.status, .todo)
        XCTAssertNil(promises.closure(try XCTUnwrap(promises.selectedPromise)))
        let plain = PromisesPreview.model()
        let kevin = try XCTUnwrap(plain.store.allPromises().first { $0.title.hasPrefix("Кевин") })
        plain.reopen(kevin.id)
        XCTAssertEqual(plain.store.promise(id: kevin.id)?.status, .todo, "Without an agent close Reopen goes to Todo")
    }

    func testPromisePageActivityQuoteAndProperties() throws {
        let promises = PromisesPreview.pageModel()
        let promise = try XCTUnwrap(promises.selectedPromise)
        XCTAssertEqual(promises.activity(promise).map { $0.actor + " " + $0.text + " · " + $0.date }, [
            "Dot created the promise from Кофе с Эммой · 3d ago",
            "You changed status from New to Todo · 1d ago",
            "You linked I-203 from Linear · 1d ago",
            "Dot heard it again at Кофе с Эммой · Nov 19",
        ], "UI-13: the comments' relative time")
        XCTAssertEqual(promises.activity(promise).first?.exactDate, "Nov 14, 2025 at 13:00")
        XCTAssertEqual(promises.activity(promise).last?.quote?.text, "Фото ещё жду, скинешь сегодня?")
        XCTAssertEqual(promises.activity(promise).last?.quote?.time, "07:52")
        let quote = try XCTUnwrap(promises.quote(promise))
        XCTAssertEqual(quote.speaker, "Робин"); XCTAssertEqual(quote.time, "12:40")
        XCTAssertEqual(quote.meeting.map(promises.meetingDate), "Fri, Nov 14")
        XCTAssertTrue(MeetPromiseQuoteBody.isOwner("Робин", promises.ownerName))
        XCTAssertFalse(MeetPromiseQuoteBody.isOwner("Эмма", promises.ownerName))
        XCTAssertEqual(promises.dueLong(promise), "Fri, Nov 21")
        XCTAssertEqual(promise.dueText, "к пятнице")
        XCTAssertEqual(promises.links(promise).first?.linearIdentifier, "I-203")
        XCTAssertEqual(promises.ownerInitials, "РМ")
    }

    func testOwnerEditsReachTheStoreWithEvents() throws {
        let promises = PromisesPreview.pageModel()
        let id = PromisesPreview.pagePromise
        promises.setTitle("  Прислать Эмме альбом  ", for: id)
        promises.setDescription("", for: id)
        promises.setPersonName("Эмма из Rivet", for: id)
        promises.setDirection(.owed, for: id)
        promises.setMeeting(nil, for: id)
        promises.setDue(nil, for: id)
        let promise = try XCTUnwrap(promises.store.promise(id: id))
        XCTAssertEqual(promise.title, "Прислать Эмме альбом")
        XCTAssertNil(promise.description)
        XCTAssertNil(promise.personID); XCTAssertEqual(promise.personName, "Эмма из Rivet")
        XCTAssertEqual(promise.direction, .owed)
        XCTAssertNil(promise.cardID); XCTAssertNil(promise.dueDate); XCTAssertNil(promise.dueText)
        let texts = promises.activity(promise).map(\.text)
        for text in ["renamed the promise", "removed the description", "changed the person to Эмма из Rivet", "marked it as owed to me",
                     "removed the meeting", "removed the due date"] {
            XCTAssertTrue(texts.contains(text), "Missing «\(text)»: \(texts)")
        }
        promises.setTitle("   ", for: id)
        XCTAssertEqual(promises.editError, PromisesStoreError.emptyTitle.errorDescription)
        let person = try XCTUnwrap(promises.people?.store.person(id: PromisesPreview.vanya))
        promises.setPerson(person, for: id)
        XCTAssertEqual(promises.store.promise(id: id)?.personID, PromisesPreview.vanya)
        XCTAssertNil(promises.editError)
    }

    func testLinksNormalizeAndRejectDuplicates() throws {
        let promises = PromisesPreview.pageModel()
        let id = PromisesPreview.pagePromise
        XCTAssertThrowsError(try promises.addLink(url: "HTTPS://linear.app/acme/issue/I-203/shared-album", title: "", to: id)) {
            XCTAssertEqual($0 as? PromisesStoreError, .duplicateLink)
        }
        try promises.addLink(url: "github.com/acme/meet/pull/80", title: "PR", to: id)
        let links = promises.links(try XCTUnwrap(promises.selectedPromise))
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links.last?.url, "https://github.com/acme/meet/pull/80")
        XCTAssertNil(links.last?.linearIdentifier)
        promises.removeLink(try XCTUnwrap(links.last))
        XCTAssertEqual(promises.links(try XCTUnwrap(promises.selectedPromise)).count, 1)
    }

    func testNewPromiseNeedsTitleAndPersonAndCreateMoreKeepsTheWindow() throws {
        let promises = PromisesPreview.model()
        let before = promises.store.allPromises().count
        promises.startNew(direction: .owed, cardID: PromisesPreview.id(2))
        XCTAssertEqual(promises.draft?.direction, .owed)
        XCTAssertEqual(promises.draft?.cardID, PromisesPreview.id(2), "Meeting comes from the meeting tab")
        XCTAssertEqual(promises.draft?.status, .todo)
        promises.draft?.title = "Отправить Уэсу договор на подпись"
        XCTAssertFalse(promises.draft?.canCreate ?? true)
        XCTAssertNil(promises.createDraft())
        XCTAssertEqual(promises.editError, PromisesStoreError.missingPerson.errorDescription)
        promises.draft?.personID = PromisesPreview.vanya
        promises.draft?.personName = "Уэс Паркер"
        promises.draft?.description = "Обещал в чате, не на встрече."
        promises.draft?.url = "https://linear.app/acme/issue/I-210/contract"
        promises.createMore = true
        let created = try XCTUnwrap(promises.createDraft())
        XCTAssertNotNil(promises.draft, "Create more keeps the window open")
        XCTAssertEqual(promises.draft?.title, "")
        XCTAssertEqual(promises.draft?.direction, .owed)
        XCTAssertEqual(promises.store.allPromises().count, before + 1)
        XCTAssertEqual(created.status, .todo); XCTAssertEqual(created.direction, .owed)
        XCTAssertEqual(created.description, "Обещал в чате, не на встрече.")
        XCTAssertEqual(promises.links(created).first?.linearIdentifier, "I-210")
        XCTAssertEqual(promises.activity(created).first?.text, "created the promise from Кофе с Эммой")
        promises.createMore = false
        promises.draft?.title = "Name only"
        promises.draft?.personName = "Люк"
        XCTAssertNotNil(promises.createDraft())
        XCTAssertNil(promises.draft)
    }

    func testPeoplePickerFiltersCardsByNameAndEmail() {
        let promises = PromisesPreview.model()
        XCTAssertEqual(promises.peopleMatching("паркер").map(\.displayName), ["Уэс Паркер"])
        XCTAssertEqual(promises.peopleMatching("quarry").map(\.displayName), ["Nolan Vance"])
        XCTAssertEqual(promises.peopleMatching("").count, 7)
    }

    func testNavigationAndModalOverAMeeting() {
        let promises = PromisesPreview.model()
        XCTAssertFalse(promises.isActive)
        promises.present(PromisesPreview.pagePromise)
        XCTAssertNil(promises.modalPromise, "Unknown promise does not open")
        let id = promises.groups[0].promises[0].id
        promises.present(id)
        XCTAssertEqual(promises.modalPromise?.id, id)
        XCTAssertFalse(promises.isActive, "The window keeps the meeting")
        promises.openModalAsPage()
        XCTAssertTrue(promises.isActive); XCTAssertEqual(promises.selectedPromise?.id, id); XCTAssertNil(promises.modalPromiseID)
        promises.showList()
        XCTAssertNil(promises.selectedPromise)
        promises.leave()
        XCTAssertFalse(promises.isActive)
    }

    func testSidebarKeepsItsStateOnPromisesPages() {
        let navigation = SidebarCoordinator(route: .home) { true }
        navigation.navigate(to: .promises)
        XCTAssertFalse(navigation.isCollapsed)
        navigation.toggleOnHome()
        navigation.navigate(to: .promise("x"))
        XCTAssertTrue(navigation.isCollapsed, "Promises share the Meetings collapse state")
        XCTAssertTrue(MeetRoute.promises.isMainSection); XCTAssertTrue(MeetRoute.promise("x").isMainSection)
    }

    func testStatusKeysTimecodeAndStoredValues() {
        XCTAssertEqual(PromiseStatus.defaults.ordered.map(\.id), ["new", "backlog", "todo", "in_progress", "done", "canceled"],
                       "the seeded ids, in stage order")
        XCTAssertEqual(PromiseStage.allCases.map(\.title), ["Triage", "Backlog", "Unstarted", "Started", "Completed", "Canceled"])
        XCTAssertEqual(PromiseDirection.allCases.map(\.rawValue), ["owe", "owed"])
        XCTAssertEqual(PromiseTab.directions.map(\.title), ["All", "I owe", "Owed to me"])
        XCTAssertEqual(PromisesModel.timecode(760), "12:40")
        XCTAssertEqual(PromisesModel.timecode(3723), "1:02:03")
    }
}
