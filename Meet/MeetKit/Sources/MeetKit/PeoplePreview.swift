import Foundation

/// Synthetic People preview data.
/// «Now» is Wed, Oct 28 2026 15:00 GMT, so the feed reads Today, Wed Oct 21, Wed Oct 14, Wed Sep 30.
public enum PeoplePreview {
    public static let now = date("2026-10-28T15:00:00Z")
    public static let nolan = UUID(uuidString: "00000000-0000-0000-0000-00000000a001")!
    public static let unnamed = UUID(uuidString: "00000000-0000-0000-0000-00000000a006")!
    public static let trellis = UUID(uuidString: "00000000-0000-0000-0000-00000000a013")!

    @MainActor public static func model(timeZone: TimeZone = .gmt, now: Date = PeoplePreview.now) -> PeopleModel {
        PeopleModel(store: store(), timeZone: timeZone, now: { now })
    }
    @MainActor public static func store() -> InMemoryPeopleStore {
        InMemoryPeopleStore(people: people, meetings: meetings)
    }

    static let people: [Person] = [
        Person(id: nolan, email: "nolan@quarry-lane.test", name: "Nolan Vance", labelID: CompaniesPreview.client,
               role: "Руководитель проектов", companyID: CompaniesPreview.quarry,
               about: "Ведёт проекты в Quarry Lane, наш контакт по выезду команды"),
        Person(id: id(2), email: "anna.brooks@silverline.test", name: "Anna Brooks", labelID: CompaniesPreview.team, role: "Продуктовый дизайнер", companyID: CompaniesPreview.silverline),
        Person(id: id(3), email: "kate@silverline.test", name: "Kate Murphy", labelID: CompaniesPreview.team, companyID: CompaniesPreview.silverline),
        Person(id: id(4), email: "ian.parker@ridgeway.test", name: "Ian Parker", labelID: CompaniesPreview.partner, companyID: CompaniesPreview.ramp),
        Person(id: id(5), email: "maria@papermill.test", name: "Maria Chen", companyID: CompaniesPreview.paper),
        Person(id: unnamed, email: "j.smith@legalfirm.test", companyID: CompaniesPreview.legalfirm),
        Person(id: id(7), email: "derek@silverline.test", name: "Derek Owens", labelID: CompaniesPreview.team, companyID: CompaniesPreview.silverline),
        Person(id: id(8), email: "ellen@willow.test", name: "Ellen Scott", labelID: CompaniesPreview.partner, companyID: CompaniesPreview.wonder),
        Person(id: id(9), email: "sam.reed@example.com", name: "Sam Reed", labelID: CompaniesPreview.personal),
        Person(id: id(10), email: "alex.kim@larkspur.test", name: "Alex Kim", companyID: CompaniesPreview.linear),
        Person(id: id(11), email: "olive@silverline.test", name: "Olive Irwin", labelID: CompaniesPreview.team, companyID: CompaniesPreview.silverline),
        Person(id: id(12), email: "tom@bayside.test", name: "Tom Baker", companyID: CompaniesPreview.bayside),
        Person(id: trellis, email: "vs@trellis.example", companyID: CompaniesPreview.trellis),
    ]

    static let meetings: [PersonMeeting] = {
        var list: [PersonMeeting] = [
            meeting(1, "Встреча Quarry", "2026-10-28T14:00:00Z", 60, "nolan@quarry-lane.test",
                    "Договорились о выезде команды в конце ноября. Питание и трансфер обсудим на отдельной встрече."),
            meeting(2, "Встреча Quarry", "2026-10-21T14:00:00Z", 45, "nolan@quarry-lane.test",
                    "Разобрали список площадок: 18 из 22 подходят по датам, остальные Нолан уточнит к пятнице."),
            meeting(3, "Встреча Quarry", "2026-10-14T14:00:00Z", 45, "nolan@quarry-lane.test",
                    "Первый созвон: какой выезд нужен команде и как раньше всё собирали вручную."),
            meeting(4, "Бюджет выезда: обзор", "2026-09-30T11:30:00Z", 40, "nolan@quarry-lane.test",
                    "Посмотрели бюджет: лимит на человека и что входит в стоимость."),
            meeting(5, "Встреча Quarry", "2026-10-30T14:00:00Z", 45, "nolan@quarry-lane.test"),
            meeting(6, "Созвон: Brightmark <> SL", "2026-11-05T15:00:00Z", 30, "vs@trellis.example", nil, attendees: ["toby@silverline.test", "vs@trellis.example"]),
        ]
        // Older Nolan meetings so the list shows 12 and «First met» reads May 14.
        let older = ["2026-05-14", "2026-06-02", "2026-06-23", "2026-07-14", "2026-08-04", "2026-08-25", "2026-09-08", "2026-09-22"]
        for (offset, day) in older.enumerated() {
            list.append(meeting(100 + offset, "Встреча Quarry", day + "T14:00:00Z", 45, "nolan@quarry-lane.test"))
        }
        // Counts and «Last met» for the rest of the list.
        let others: [(String, Int, String)] = [
            ("anna.brooks@silverline.test", 31, "2026-10-28T10:00:00Z"), ("kate@silverline.test", 24, "2026-10-28T09:00:00Z"),
            ("ian.parker@ridgeway.test", 4, "2026-10-27T12:00:00Z"), ("maria@papermill.test", 3, "2026-10-26T12:00:00Z"),
            ("j.smith@legalfirm.test", 2, "2026-10-24T12:00:00Z"), ("derek@silverline.test", 18, "2026-10-23T12:00:00Z"),
            ("ellen@willow.test", 5, "2026-10-21T12:00:00Z"), ("sam.reed@example.com", 7, "2026-10-18T12:00:00Z"),
            ("alex.kim@larkspur.test", 2, "2026-10-14T12:00:00Z"), ("olive@silverline.test", 22, "2026-10-12T12:00:00Z"),
            ("tom@bayside.test", 1, "2026-09-30T12:00:00Z"),
        ]
        for entry in others {
            let last = date(entry.2)
            for step in 0..<entry.1 {
                let start = last.addingTimeInterval(-Double(step) * 7 * 86400)
                list.append(PersonMeeting(id: UUID(), title: "Sync", start: start, end: start.addingTimeInterval(1800),
                                          attendees: [entry.0]))
            }
        }
        return list
    }()

    private static func meeting(_ number: Int, _ title: String, _ start: String, _ minutes: Double, _ email: String,
                                _ summary: String? = nil, attendees: [String]? = nil) -> PersonMeeting {
        let begin = date(start)
        return PersonMeeting(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!, title: title,
            start: begin, end: begin.addingTimeInterval(minutes * 60), summary: summary,
            attendees: attendees ?? [email, "owner@silverline.test"])
    }
    private static func id(_ number: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-00000000a%03d", number))! }
    private static func date(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: value.count == 10 ? value + "T14:00:00Z" : value)!
    }
}
