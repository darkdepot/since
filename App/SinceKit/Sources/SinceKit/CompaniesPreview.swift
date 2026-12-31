import Foundation

/// Synthetic Companies preview data.
/// «Now» is Wed, Oct 28 2026 19:00 GMT, so the QUARRY feed reads Today, Tue Oct 27, Wed Oct 21.
public enum CompaniesPreview {
    public static let now = PeoplePreview.now.addingTimeInterval(4 * 3600)
    // Labels share the database seed ids.
    public static let team = MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "team")
    public static let client = MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "client")
    public static let partner = MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "partner")
    public static let personal = MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "personal")
    public static let silverline = id(1), quarry = id(2), trellis = id(3), ramp = id(4), paper = id(5), legalfirm = id(6),
                      wonder = id(7), linear = id(8), bayside = id(9)

    static let labels: [LabelRecord] = MeetDatabase.defaultLabels.enumerated().map { index, label in
        LabelRecord(id: MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: label.type), name: label.name,
                    icon: label.icon, color: label.color, position: index)
    }
    static let companies: [CompanyRecord] = [
        company(silverline, "Silverline Studio", "silverline.test", "Our company"),
        company(quarry, "Quarry Lane", "quarry-lane.test", "Агентство, которое организует наши выезды и праздники"),
        company(trellis, "", "trellis.example"),
        company(ramp, "Ridgeway", "ridgeway.test"), company(paper, "Papermill", "papermill.test"),
        company(legalfirm, "", "legalfirm.test"), company(wonder, "Willow", "willow.test"),
        company(linear, "Larkspur", "larkspur.test"), company(bayside, "Bayside Ventures", "bayside.test")
    ]
    public static var directory: PeopleDirectory {
        var directory = PeopleDirectory()
        directory.labels = labels
        for company in companies {
            directory.companies[company.id] = company
            for domain in company.domains { directory.domainCompany[domain] = company.id }
        }
        directory.ownDomains = ["silverline.test"]
        return directory
    }

    // Quarry Lane people besides Nolan (company People card).
    static let iris = person(21, "iris@quarry-lane.test", "Iris Bennett", "Координатор мероприятий")
    static let daniel = person(22, "daniel@quarry-lane.test", "Daniel Lewis", "Управляющий партнёр")
    static let olgaKim = person(23, "olivia.king@quarry-lane.test", "Olivia King", "Менеджер по поездкам")
    static let pavel = person(24, "paul@quarry-lane.test", "Paul Sanders", "Подбор площадок")
    static let maya = person(25, "maya@quarry-lane.test", "Maya Grant", "Операционный менеджер")
    static let quarryPeople = [iris, daniel, olgaKim, pavel, maya]

    static let quarryMeetings: [PersonMeeting] = [
        meeting(201, "Встреча Quarry", "2026-10-28T10:00:00Z", ["nolan@quarry-lane.test"], "Договорились о выезде команды в конце ноября. Питание и трансфер обсудим на отдельной встрече."),
        meeting(202, "Меню и питание", "2026-10-28T13:30:00Z", ["nolan@quarry-lane.test", "iris@quarry-lane.test"], "Разобрали меню: два горячих блюда и вегетарианский вариант, Айрис пересчитает смету."),
        meeting(203, "Программа выезда", "2026-10-28T17:00:00Z", ["iris@quarry-lane.test"], "Утвердили программу на два дня: утром работа, после обеда поход и ужин у костра."),
        meeting(204, "Бронь площадки", "2026-10-27T11:00:00Z", ["iris@quarry-lane.test", "maya@quarry-lane.test"], "Айрис подтвердила бронь: два домика ещё ждут ответа, задаток перенесли на ноябрь."),
        meeting(205, "Трансфер", "2026-10-27T16:30:00Z", ["maya@quarry-lane.test"], "Обсудили трансфер: автобус на 30 мест подходит, для багажа нужна отдельная машина."),
        meeting(206, "Встреча Quarry", "2026-10-21T09:30:00Z", ["nolan@quarry-lane.test", "iris@quarry-lane.test"], "Разобрали список площадок: 18 из 22 подходят по датам, остальные Нолан уточнит к пятнице."),
        meeting(207, "Список гостей", "2026-10-21T11:00:00Z", ["nolan@quarry-lane.test"], "Собрали список гостей: две команды подтвердили участие, третья ждёт ответа."),
        meeting(208, "Подарки участникам", "2026-10-21T13:00:00Z", ["iris@quarry-lane.test"], "37 подарков для участников, Айрис закажет их до понедельника."),
        meeting(209, "Календарь событий", "2026-10-21T15:30:00Z", ["iris@quarry-lane.test", "maya@quarry-lane.test"], "Сверили даты событий на зиму, ближайшее 15 января."),
        meeting(210, "Еженедельный синк", "2026-10-21T18:00:00Z", ["nolan@quarry-lane.test", "iris@quarry-lane.test", "maya@quarry-lane.test"], "Статус по площадке, питанию и трансферу; блокеров нет.")
    ]
    static let trellisMeetings: [PersonMeeting] = [
        meeting(211, "Созвон: Brightmark <> SL", "2026-10-28T15:00:00Z", ["vs@trellis.example"], "Обсудили новый сайт: Trellis делает дизайн, мы готовим тексты и фотографии.")
    ]

    @MainActor public static func people() -> PeopleModel {
        PeopleModel(store: InMemoryPeopleStore(people: PeoplePreview.people + quarryPeople, meetings: PeoplePreview.meetings + quarryMeetings + trellisMeetings),
                    timeZone: .gmt, now: { now })
    }
    @MainActor public static func model(people: PeopleModel? = nil) -> CompaniesModel {
        CompaniesModel(store: store(), people: people ?? Self.people(), timeZone: .gmt, now: { now })
    }
    @MainActor public static func store() -> InMemoryCompaniesStore {
        InMemoryCompaniesStore(directory: directory, summaries: summaries, pages: [quarry: quarryMeetings, trellis: trellisMeetings])
    }

    static var summaries: [CompanySummary] {
        let everyone = PeoplePreview.people.map(record) + quarryPeople.map(record)
        func members(_ company: UUID, counts: [UUID: Int] = [:]) -> [PersonSummary] {
            everyone.filter { $0.companyID == company }.map { PersonSummary(person: $0, meetingsCount: counts[$0.id] ?? 1, firstMeetingAt: nil, lastMeetingAt: nil) }
                .sorted(by: PeopleCounting.byMeetings)
        }
        let quarryCounts = [PeoplePreview.nolan: 12, iris.id: 8, daniel.id: 5, olgaKim.id: 3, pavel.id: 2, maya.id: 1]
        return [
            summary(silverline, members(silverline, counts: [id(2, a: true): 31, id(3, a: true): 24, id(7, a: true): 18, id(11, a: true): 22]), 96, "2026-10-28T10:00:00Z"),
            summary(quarry, members(quarry, counts: quarryCounts), 31, "2026-10-28T17:00:00Z"),
            summary(trellis, members(trellis), 1, "2026-10-28T15:00:00Z"),
            summary(ramp, members(ramp, counts: [id(4, a: true): 4]), 4, "2026-10-27T12:00:00Z"),
            summary(paper, members(paper, counts: [id(5, a: true): 3]), 3, "2026-10-26T12:00:00Z"),
            summary(legalfirm, members(legalfirm, counts: [PeoplePreview.unnamed: 2]), 2, "2026-10-24T12:00:00Z"),
            summary(wonder, members(wonder, counts: [id(8, a: true): 5]), 5, "2026-10-21T12:00:00Z"),
            summary(linear, members(linear, counts: [id(10, a: true): 2]), 2, "2026-10-14T12:00:00Z"),
            summary(bayside, members(bayside), 1, "2026-09-30T12:00:00Z")
        ]
    }

    private static func summary(_ id: UUID, _ people: [PersonSummary], _ count: Int, _ last: String) -> CompanySummary {
        let company = companies.first { $0.id == id }!
        return CompanySummary(company: company, own: company.domains.contains("silverline.test"), people: people, meetingsCount: count, lastMeetingAt: last)
    }
    private static func company(_ id: UUID, _ name: String, _ domain: String, _ description: String = "") -> CompanyRecord {
        CompanyRecord(id: id, name: name, description: description, auto: name.isEmpty, domains: [domain], createdAt: "", updatedAt: "")
    }
    private static func person(_ number: Int, _ email: String, _ name: String, _ role: String) -> Person {
        Person(id: Self.id(number, a: true), email: email, name: name, labelID: client, role: role, companyID: quarry)
    }
    static func record(_ person: Person) -> PersonRecord {
        PersonRecord(id: person.id, email: person.email, name: person.name ?? "", role: person.role ?? "", companyID: person.companyID,
                     companyManual: false, labelID: person.labelID, about: person.about ?? "", hasPhoto: person.photo != nil, createdAt: "", updatedAt: "")
    }
    private static func meeting(_ number: Int, _ title: String, _ start: String, _ emails: [String], _ summary: String) -> PersonMeeting {
        let begin = ISO8601DateFormatter().date(from: start)!
        return PersonMeeting(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!, title: title,
                             start: begin, end: begin.addingTimeInterval(1800), summary: summary, attendees: emails + ["owner@silverline.test"])
    }
    /// Companies `…c0NN`; people `…a0NN` as in PeoplePreview.
    private static func id(_ number: Int, a: Bool = false) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-00000000%@%03d", a ? "a" : "c", number))!
    }
}
