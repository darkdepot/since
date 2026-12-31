import Foundation

/// Neutral Spaces preview data,
/// in the data layer's types over `InMemorySpacesStore`.
/// «Now» is Sun, Nov 22 2026 12:00 GMT. No real names, emails or companies.
public enum SpacesPreview {
    public static let now = ISO8601DateFormatter().date(from: "2026-11-22T12:00:00Z")!
    public static let product = id(1, "5"), platform = id(2, "5"), cabin = id(3, "5"), personal = MeetDatabase.personalSpaceID
    public static let robin = id(1, "a"), avery = id(2, "a"), jordan = id(3, "a"), casey = id(4, "a"), quinn = id(5, "a")
    public static let sprint = id(1, "c"), securityReview = id(2, "c"), onCall = id(3, "c"), cabinCall = id(4, "c"), journey = id(5, "c")
    public static let domainPromise = id(1, "e"), releasePromise = id(2, "e")
    public static let workCalendar = "calendar-work", partnersCalendar = "calendar-partners", personalCalendar = "calendar-personal"
    static let owner = "owner@example.test"

    public static let resources: [SpaceResource] = [
        SpaceResource(id: id(1, "b"), url: "https://linear.app/example/project/reporting-ui", title: "Отчёты: интерфейс", position: 0),
        SpaceResource(id: id(2, "b"), url: "https://linear.app/example/project/dark-theme", title: "Тёмная тема", position: 1),
        SpaceResource(id: id(3, "b"), url: "https://linear.app/example/project/push-notifications", title: "Push-уведомления", position: 2)
    ]
    public static let spaces: [SpaceRecord] = [
        .draft(id: product, name: "Mobile App", description: "Релизы, спринты и продуктовая аналитика", icon: "monitor", color: "indigo",
               context: "Мобильное приложение: релизы, спринты и продуктовая аналитика. Агент: клади сюда синки спринта и обзоры релизов.", position: 0,
               resources: resources),
        .draft(id: platform, name: "Platform", description: "Инфраструктура, безопасность и дежурства", icon: "server", color: "teal", position: 1),
        .draft(id: cabin, name: "Cabin Build", icon: "trees", color: "green", position: 2),
        .draft(id: personal, name: "Personal", icon: "user", color: "#e78f41", position: 3)
    ]
    public static let people: [PersonRecord] = [
        person(robin, "robin@example.test", "Robin Montgomery", role: "Владелец продукта"),
        person(avery, "avery@example.test", "Avery Chen", role: "Бизнес-аналитик"),
        person(jordan, "jordan@example.test", "Jordan Blake", role: "Тимлид"),
        person(casey, "casey@example.test", "Casey Morgan", role: "Инженер платформы"),
        person(quinn, "quinn@example.test", "Quinn Harper")
    ]
    /// Feed cards: calendar meetings and Plaud recordings without one.
    public static let cards: [MeetingCard] = [
        meeting(sprint, "Синк спринта", "2026-11-17T21:00:00Z", minutes: 45, calendar: workCalendar,
                summary: "Обсудили график релизов и спринт с 23 ноября. Приоритет: выпустить отчёты, потом проверить продуктовую аналитику.",
                attendees: ["robin@example.test", "avery@example.test", "jordan@example.test"]),
        recording(securityReview, "11-20 Безопасность инфраструктуры и автоматизация деплоя", "2026-11-20T21:03:00Z", minutes: 60),
        recording(onCall, "10-22 Обзор платформы: дежурства, аудит доступов и алерты", "2026-10-22T18:02:00Z", minutes: 126),
        recording(cabinCall, "10-23 Планы на дом: участок, ипотека и планировка", "2026-10-23T17:40:00Z", minutes: 52),
        meeting(journey, "Синк по пути клиента", "2026-11-19T20:30:00Z", minutes: 30, calendar: workCalendar,
                attendees: ["robin@example.test", "casey@example.test", "quinn@example.test", "jordan@example.test"])
    ]
    public static let promises: [PromiseListItem] = [
        promise(domainPromise, "Отдельный домен для внутренних сервисов", status: .new, person: casey, name: "Casey Morgan", card: securityReview,
                quote: "Поговорю с сетевиками и настрою домен", quoteAt: 891, createdAt: "2026-11-21T09:00:00Z"),
        promise(releasePromise, "Отправить заметки к релизу отчётов", status: .todo, person: robin, name: "Robin Montgomery", due: "2026-11-24",
                card: sprint, createdAt: "2026-11-17T21:40:00Z")
    ]

    static func directory(proposal: Bool = true) -> SpaceDirectory {
        var directory = SpaceDirectory()
        directory.spaces = spaces
        directory.cardSpaces = [sprint: CardSpace(cardID: sprint, spaceID: product, source: .rule, updatedAt: ""),
                                securityReview: CardSpace(cardID: securityReview, spaceID: platform, source: .agent, updatedAt: "")]
        if proposal {
            directory.proposals = [onCall: SpaceProposal(cardID: onCall, spaceID: platform,
                                                         reason: "Агент не уверен: похоже на Платформу, но события в календаре нет.",
                                                         agent: "Claude", createdAt: "")]
        }
        directory.personSpaces = [robin: product, avery: product, jordan: product, casey: platform]
        directory.calendarSpaces = [personalCalendar: personal]
        return directory
    }
    /// The full set; Inbox has two recordings, one calendar meeting and one new promise.
    @MainActor public static func store(withProposal: Bool = true) -> InMemorySpacesStore {
        InMemorySpacesStore(directory: directory(proposal: withProposal), cards: cards, people: people, promises: promises)
    }
    /// Inbox-zero preview: every card placed, no new promises.
    @MainActor public static func emptyInboxStore() -> InMemorySpacesStore {
        var directory = directory(proposal: false)
        directory.cardSpaces = Dictionary(uniqueKeysWithValues: cards.map {
            ($0.id, CardSpace(cardID: $0.id, spaceID: $0.id == sprint ? product : platform, source: .owner, updatedAt: ""))
        })
        directory.personSpaces = [robin: product, avery: product, jordan: product]
        return InMemorySpacesStore(directory: directory, cards: cards, people: people,
                                   promises: promises.filter { $0.promise.status.stage != .triage })
    }
    @MainActor public static func peopleModel() -> PeopleModel {
        PeopleModel(store: InMemoryPeopleStore(people: people.map { Person(record: $0) }, meetings: cards.map { card in
            PersonMeeting(id: card.id, title: card.title, start: card.date, end: card.endDate, summary: card.description, attendees: card.attendees,
                          recording: card.meeting == nil)
        }),
                    timeZone: .gmt, now: { now })
    }
    @MainActor public static func model(store: InMemorySpacesStore? = nil, people: PeopleModel? = nil) -> SpacesModel {
        let spaces = SpacesModel(store: store ?? Self.store(), people: people ?? peopleModel(), timeZone: .gmt, now: { now })
        spaces.useFeed { cards }
        return spaces
    }

    private static func person(_ id: UUID, _ email: String, _ name: String, role: String = "") -> PersonRecord {
        PersonRecord(id: id, email: email, name: name, role: role, companyID: nil, companyManual: false, labelID: nil, about: "",
                     hasPhoto: false, createdAt: "", updatedAt: "")
    }
    private static func meeting(_ id: UUID, _ title: String, _ start: String, minutes: Double, calendar: String, summary: String? = nil,
                                attendees: [String]) -> MeetingCard {
        let end = MeetDatabase.timestamp(date(start).addingTimeInterval(minutes * 60))
        let meeting = MeetMeeting(id: id, calendarItemExternalID: "event-" + id.uuidString, occurrenceStart: "", calendarID: calendar,
                                  calendarTitle: "Work", title: title, start: start, end: end, attendees: attendees + [owner])
        return MeetingCard(recording: nil, meeting: meeting, profile: profile(id, summary), meetingProfile: profile(id, summary))
    }
    private static func recording(_ id: UUID, _ title: String, _ start: String, minutes: Int) -> MeetingCard {
        let note = MeetNoteSummary(id: id, plaudID: "plaud-" + id.uuidString, title: title, plaudTitle: title, manualTitle: nil, start: start,
                                   durationSeconds: minutes * 60, transcriptStatus: .ready)
        return MeetingCard(recording: note, meeting: nil)
    }
    private static func profile(_ id: UUID, _ summary: String?) -> NoteProfile? {
        summary.map { NoteProfile(id: id, tileColor: .gray, description: $0, descriptionSeq: 1, icon: nil, iconSeq: 0) }
    }
    private static func promise(_ id: UUID, _ title: String, status: PromiseStatus, person: UUID, name: String, due: String = "", card: UUID,
                                quote: String = "", quoteAt: Int? = nil, createdAt: String) -> PromiseListItem {
        let record = PromiseRecord(id: id, title: title, description: "", status: status, direction: .owe, personID: person, personName: name,
                                   dueDate: due, dueText: "", cardID: card, quote: quote, quoteAt: quoteAt, quoteSpeaker: "", closedAt: nil,
                                   createdAt: createdAt, updatedAt: createdAt)
        return PromiseListItem(promise: record, meetingTitle: cards.first { $0.id == card }?.title, meetingDate: cards.first { $0.id == card }?.start,
                               person: people.first { $0.id == person })
    }
    static func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    /// Spaces `…5NNN`, people `…aNNN`, resources `…bNNN`, cards `…cNNN`, promises `…eNNN`.
    private static func id(_ number: Int, _ kind: String) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-00000005%@%03d", kind, number))!
    }
}
