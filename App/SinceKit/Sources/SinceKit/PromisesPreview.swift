import Foundation

/// Synthetic Promises preview data.
/// The list and promise page use Nov 2025 so weekdays read as on the mockup (Fri, Nov 14;
/// Fri, Nov 21); the meeting window uses the People preview's Oct 2026 «Встреча Quarry».
public enum PromisesPreview {
    public static let now = date("2025-11-18T12:00:00Z")
    public static let owner = "Робин Монтгомери"

    public static let lena = UUID(uuidString: "00000000-0000-0000-0000-00000000b001")!
    public static let ira = UUID(uuidString: "00000000-0000-0000-0000-00000000b002")!
    public static let nastya = UUID(uuidString: "00000000-0000-0000-0000-00000000b003")!
    public static let max = UUID(uuidString: "00000000-0000-0000-0000-00000000b004")!
    public static let kevin = UUID(uuidString: "00000000-0000-0000-0000-00000000b005")!
    public static let vanya = UUID(uuidString: "00000000-0000-0000-0000-00000000b006")!

    /// The page promise «Прислать Эмме фото с поездки».
    public static let pagePromise = UUID(uuidString: "00000000-0000-0000-0000-00000000c100")!
    /// «Отправить Нолану список площадок» on Встреча Quarry.
    public static let meetingPromise = UUID(uuidString: "00000000-0000-0000-0000-00000000c200")!
    public static let quarryCall = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    @MainActor public static func people() -> PeopleModel {
        PeopleModel(store: InMemoryPeopleStore(people: [
            Person(id: lena, email: "laura@silverline.test", name: "Лора Кент", labelID: CompaniesPreview.team),
            Person(id: ira, email: "emma@silverline.test", name: "Эмма Райт", labelID: CompaniesPreview.team),
            Person(id: nastya, email: "nora@silverline.test", name: "Нора Бейли", labelID: CompaniesPreview.team),
            Person(id: max, email: "max@silverline.test", name: "Майк Олсен", labelID: CompaniesPreview.team),
            Person(id: kevin, email: "kevin@silverline.test", name: "Кевин Салливан", labelID: CompaniesPreview.team),
            Person(id: vanya, email: "wes@partner.test", name: "Уэс Паркер", labelID: CompaniesPreview.partner),
            Person(id: PeoplePreview.nolan, email: "nolan@quarry-lane.test", name: "Nolan Vance", labelID: CompaniesPreview.client),
        ]), timeZone: .gmt, now: { now })
    }

    /// List preview: two groups, nine promises (Уилл is a name without a person card).
    @MainActor public static func model(now: Date = PromisesPreview.now) -> PromisesModel {
        PromisesModel(store: store(now: now), people: people(), ownerName: owner, timeZone: .gmt, now: { now })
    }
    /// Detail preview: the list plus «Прислать Эмме фото с поездки» (`closedByAgent` shows the agent-closed card).
    @MainActor public static func pageModel(closedByAgent: Bool = false) -> PromisesModel {
        let store = store(now: now, page: true)
        if closedByAgent {
            let stamp = date("2025-11-19T10:00:00Z")
            store.recordAgent(PromiseEvent(id: 0, promiseID: pagePromise, kind: .status, agent: "Dot", oldValue: "todo", newValue: "done",
                                           createdAt: stamp), status: .done)
            store.recordAgent(PromiseEvent(id: 0, promiseID: pagePromise, kind: .proof, agent: "Dot", cardID: id(8),
                                           quote: "Да, фото получила, вчера всё посмотрела", quoteAt: 192, quoteSpeaker: "Эмма",
                                           createdAt: stamp))
        } else {
            store.recordAgent(PromiseEvent(id: 0, promiseID: pagePromise, kind: .mention, agent: "Dot", cardID: id(8),
                                           quote: "Фото ещё жду, скинешь сегодня?", quoteAt: 472, quoteSpeaker: "Эмма",
                                           createdAt: date("2025-11-19T10:00:00Z")))
        }
        let model = PromisesModel(store: store, people: people(), ownerName: owner, timeZone: .gmt, now: { now })
        model.isActive = true
        model.selectedPromiseID = pagePromise
        return model
    }
    /// Page promise whose quote fragment was cut (stored or deleted).
    @MainActor public static func cutFragmentModel(deleted: Bool) -> PromisesModel {
        let model = pageModel()
        let sourceTitle = "12-17 Рабочая встреча: Обзор проекта Quarry"
        let state: PromiseQuoteState = deleted
            ? .deleted(sourceMeetingTitle: sourceTitle, deletedAt: date("2026-01-17T10:00:00Z"))
            : .cut(sourceMeetingTitle: sourceTitle, restoreUntil: date("2026-01-17T10:00:00Z"),
                   recordingID: UUID(uuidString: "00000000-0000-0000-0000-00000000e001")!,
                   pieceID: UUID(uuidString: "00000000-0000-0000-0000-00000000e002")!)
        if let store = model.storage as? InMemoryPromisesStore, let current = store.promise(id: pagePromise) {
            var updated = current
            updated.quote = nil
            updated.quoteAt = nil
            updated.quoteSpeaker = nil
            updated.quoteState = state
            let rebuilt = InMemoryPromisesStore(
                promises: store.allPromises().map { $0.id == pagePromise ? updated : $0 },
                links: store.links(promiseID: pagePromise),
                events: store.events(promiseID: pagePromise),
                meetings: meetings,
                now: { deleted ? date("2026-01-18T12:00:00Z") : date("2025-12-18T12:00:00Z") }
            )
            let result = PromisesModel(store: rebuilt, people: people(), ownerName: owner, timeZone: .gmt,
                                       now: { deleted ? date("2026-01-18T12:00:00Z") : date("2025-12-18T12:00:00Z") })
            result.isActive = true
            result.selectedPromiseID = pagePromise
            return result
        }
        return model
    }

    /// Page promise with comments:
    /// the owner's comment, then the agent's with the owner's reply.
    @MainActor public static func commentsModel() -> PromisesModel {
        let model = pageModel()
        guard let store = model.storage as? InMemoryPromisesStore else { return model }
        _ = try? store.recordOwnerComment("Скинул ссылку на альбом. Подписи пока не все, допишу к понедельнику.", to: pagePromise,
                                          at: date("2025-11-20T10:00:00Z"))
        if let agent = try? store.recordAgentComment("Проверил: альбом открыт с 18:40, Эмма его уже смотрела. Предлагаю закрыть, когда будут подписи.",
                                                     agent: "Dot", to: pagePromise, at: date("2025-11-21T09:00:00Z")) {
            _ = try? store.recordOwnerComment("Ок, допишу подписи и закрою.", to: pagePromise, replyTo: agent.id, at: date("2025-11-21T11:00:00Z"))
        }
        return model
    }
    /// The Встреча Quarry promise opened over the meeting.
    @MainActor public static func meetingModel() -> PromisesModel {
        let created = date("2026-10-28T15:05:00Z")
        let promise = Promise(id: meetingPromise, title: "Отправить Нолану список площадок",
                              description: "Нолану нужен список площадок, чтобы забронировать выезд команды.",
                              status: .new, direction: .owe, personID: PeoplePreview.nolan, personName: "Nolan Vance",
                              dueDate: "2026-10-30", dueText: "до пятницы", cardID: quarryCall,
                              quote: "Нолан, список площадок я тебе пришлю до пятницы, сверишь со своими.",
                              quoteAt: 384, quoteSpeaker: "Robin", createdAt: created)
        let store = InMemoryPromisesStore(promises: [promise], events: [
            PromiseEvent(id: 1, promiseID: meetingPromise, kind: .created, agent: "Dot", cardID: quarryCall, createdAt: created),
        ], meetings: [PromiseMeeting(id: quarryCall, title: "Встреча Quarry", date: date("2026-10-28T14:00:00Z"), tileColor: .purple)],
           now: { PeoplePreview.now })
        let model = PromisesModel(store: store, people: people(), ownerName: "Robin Montgomery", timeZone: .gmt, now: { PeoplePreview.now })
        model.present(meetingPromise)
        return model
    }

    /// Person Promises tab: Nolan's page, two promises each way on Встреча Quarry and Бюджет выезда: обзор.
    @MainActor public static func personModel() -> PromisesModel {
        let api = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        func promise(_ number: Int, _ title: String, _ status: PromiseStatus, _ direction: PromiseDirection, due: String?, card: UUID,
                     created: String) -> Promise {
            Promise(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-00000000c3%02d", number))!, title: title, status: status,
                    direction: direction, personID: PeoplePreview.nolan, personName: "Nolan Vance", dueDate: due, cardID: card,
                    createdAt: date(created))
        }
        let promises = [
            promise(1, "Отправить Нолану список площадок", .new, .owe, due: "2026-10-30", card: quarryCall, created: "2026-10-28T15:05:00Z"),
            promise(2, "Прислать Нолану смету по питанию", .new, .owe, due: nil, card: quarryCall, created: "2026-10-28T15:04:00Z"),
            promise(3, "Прислать ещё 4 варианта площадок", .todo, .owed, due: "2026-11-04", card: quarryCall, created: "2026-10-21T15:00:00Z"),
            promise(4, "Дать доступ к общей таблице бюджета", .inProgress, .owed, due: nil, card: api, created: "2026-09-30T12:00:00Z"),
        ]
        let store = InMemoryPromisesStore(promises: promises, meetings: [
            PromiseMeeting(id: quarryCall, title: "Встреча Quarry", date: date("2026-10-28T14:00:00Z"), tileColor: .purple),
            PromiseMeeting(id: api, title: "Бюджет выезда: обзор", date: date("2026-09-30T11:30:00Z")),
        ], now: { PeoplePreview.now })
        return PromisesModel(store: store, people: people(), ownerName: "Robin Montgomery", timeZone: .gmt, now: { PeoplePreview.now })
    }

    @MainActor static func store(now: Date = PromisesPreview.now, page: Bool = false) -> InMemoryPromisesStore {
        var promises: [Promise] = [
            row(1, "Выслать Лоре приглашение на новоселье", .new, .owe, lena, "Лора Кент", meeting: 1, created: "2025-11-17T10:00:00Z"),
            row(2, "Прислать Эмме фото и маршрут поездки", .new, .owe, ira, "Эмма Райт", meeting: 2, created: "2025-11-16T10:00:00Z"),
            row(3, "Собрать Лоре идеи подарка на юбилей", .inProgress, .owe, lena, "Лора Кент",
                due: "2025-11-18", meeting: 1, created: "2025-11-12T10:00:00Z"),
            row(4, "Скинуть Норе пример хорошего резюме", .todo, .owe, nastya, "Нора Бейли", meeting: 3, created: "2025-11-13T10:00:00Z"),
            row(5, "Нора: план переезда в новый офис", .inProgress, .owed, nastya, "Нора Бейли", meeting: 4, created: "2025-11-14T10:00:00Z"),
            row(6, "Майк: сравнение тарифов на связь", .todo, .owed, max, "Майк Олсен", meeting: 5, created: "2025-11-15T10:00:00Z"),
            row(7, "Лора: бюджет праздника и список гостей", .todo, .owed, lena, "Лора Кент", meeting: 6, created: "2025-11-14T09:00:00Z"),
            row(8, "Кевин: таблица расходов и материалов на ремонт", .done, .owed, kevin, "Кевин Салливан", meeting: 5,
                created: "2025-11-10T10:00:00Z", closed: "2025-11-17T10:00:00Z"),
            row(9, "Уилл: условия аренды машины", .done, .owed, nil, "Уилл", meeting: 7,
                created: "2025-11-09T10:00:00Z", closed: "2025-11-16T10:00:00Z"),
        ]
        var events = promises.enumerated().map { index, promise in
            PromiseEvent(id: Int64(index + 1), promiseID: promise.id, kind: .created, agent: "Dot", cardID: promise.cardID, createdAt: promise.createdAt)
        }
        var links: [PromiseLink] = []
        if page {
            let created = date("2025-11-14T13:00:00Z")
            promises.append(Promise(id: pagePromise, title: "Прислать Эмме фото с поездки",
                description: "Эмма собирает фотокнигу о поездке и ждёт наши снимки. Нужна ссылка на альбом и подписи к фото.",
                status: .todo, direction: .owe, personID: ira, personName: "Эмма Райт", dueDate: "2025-11-21", dueText: "к пятнице",
                cardID: id(2), quote: "Эмма, я тебе сегодня вечером скину фото с поездки, посмотришь, что подойдёт, и потом решим по обложке.",
                quoteAt: 760, quoteSpeaker: "Робин", createdAt: created))
            let changed = date("2025-11-17T09:00:00Z")
            let linkURL = "https://linear.app/acme/issue/I-203/shared-album"
            events += [
                PromiseEvent(id: 100, promiseID: pagePromise, kind: .created, agent: "Dot", cardID: id(2), createdAt: created),
                PromiseEvent(id: 101, promiseID: pagePromise, kind: .status, oldValue: "new", newValue: "todo", createdAt: changed),
                PromiseEvent(id: 102, promiseID: pagePromise, kind: .link, url: linkURL, note: "Альбом для Эммы",
                             createdAt: changed.addingTimeInterval(60)),
            ]
            links.append(PromiseLink(promiseID: pagePromise, url: linkURL, title: "Альбом для Эммы"))
        }
        return InMemoryPromisesStore(promises: promises, links: links, events: events, meetings: meetings, now: { now })
    }

    static let meetings: [PromiseMeeting] = [
        PromiseMeeting(id: id(1), title: "Утренняя планёрка", date: date("2025-11-17T09:00:00Z"), icon: "emoji:📣"),
        PromiseMeeting(id: id(2), title: "Кофе с Эммой", date: date("2025-11-14T12:30:00Z"), icon: "emoji:☕"),
        PromiseMeeting(id: id(3), title: "Релиз приложения", date: date("2025-11-13T15:00:00Z"), icon: "emoji:🚀"),
        PromiseMeeting(id: id(4), title: "Онбординг новичков", date: date("2025-11-14T11:00:00Z"), icon: "emoji:🌱"),
        PromiseMeeting(id: id(5), title: "Разбор ремонта", date: date("2025-11-15T10:00:00Z"), icon: "emoji:🏛"),
        PromiseMeeting(id: id(6), title: "Синк по маркетингу", date: date("2025-11-14T08:00:00Z"), icon: "emoji:📣"),
        PromiseMeeting(id: id(7), title: "Синк поддержки", date: date("2025-11-09T10:00:00Z"), icon: "emoji:🎧"),
        PromiseMeeting(id: id(8), title: "Кофе с Эммой", date: date("2025-11-19T12:30:00Z"), icon: "emoji:☕"),
    ]

    private static func row(_ number: Int, _ title: String, _ status: PromiseStatus, _ direction: PromiseDirection,
                            _ person: UUID?, _ name: String, due: String? = nil, meeting: Int, created: String,
                            closed: String? = nil) -> Promise {
        Promise(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-00000000c%03d", number))!, title: title, status: status,
                direction: direction, personID: person, personName: name, dueDate: due, cardID: id(meeting),
                closedAt: closed.map(date), createdAt: date(created), updatedAt: date(closed ?? created))
    }
    static func id(_ number: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-00000000d%03d", number))! }
    static func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
}
