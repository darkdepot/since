import Observation
import Foundation

// People: the screen layer over the People data layer. The app uses
// `DatabasePeopleStore` (PeopleDatabase.swift API); `InMemoryPeopleStore` backs
// previews and tests. The screens only talk to `PeopleModel`.

/// One person, identified by email (it never changes). Mirrors `PersonRecord`
/// with empty text as nil and the photo bytes loaded.
public struct Person: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Normalized address (trimmed, lowercase).
    public let email: String
    public var name: String?
    /// Settings › Labels (`PeopleDirectory.label`).
    public var labelID: UUID?
    public var role: String?
    /// The linked company (`PeopleDirectory.company`).
    public var companyID: UUID?
    /// The «who is this» line.
    public var about: String?
    /// Image file bytes (the database keeps a 256 px JPEG); nil shows initials on the palette color.
    public var photo: Data?

    public init(id: UUID = UUID(), email: String, name: String? = nil, labelID: UUID? = nil,
                role: String? = nil, companyID: UUID? = nil, about: String? = nil, photo: Data? = nil) {
        self.id = id
        self.email = PersonEmail.normalize(email)
        self.name = Person.clean(name); self.labelID = labelID
        self.role = Person.clean(role); self.companyID = companyID; self.about = Person.clean(about)
        self.photo = photo
    }
    public init(record: PersonRecord, photo: Data? = nil) {
        self.init(id: record.id, email: record.email, name: record.name, labelID: record.labelID, role: record.role,
                  companyID: record.companyID, about: record.about, photo: record.hasPhoto ? photo : nil)
    }
    var contactEmail: String? { PersonEmail.visible(email) }
    public var displayName: String { name ?? contactEmail ?? "Unnamed person" }
    public var hasName: Bool { name != nil }
    /// One rule for every avatar (`NameInitials`).
    public var initials: String { NameInitials.of(displayName) }
    /// Stable key for the avatar color: the same person keeps it across screens and launches.
    public var colorKey: String { email.isEmpty ? id.uuidString : email }
    public func matches(email address: String) -> Bool { email == PersonEmail.normalize(address) }
    static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// Avatar initials, one rule everywhere: Linear-style first letters of the first and
/// last word («Nora Quill» → NQ, «Speaker 2» → S2), one letter for a single word or an email.
public enum NameInitials {
    public static func of(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isWhitespace), let at = trimmed.firstIndex(of: "@") {
            return trimmed[..<at].first(where: \.isLetter).map { String($0).uppercased() }
                ?? trimmed.first(where: \.isLetter).map { String($0).uppercased() } ?? ""
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace).compactMap { $0.first(where: { $0.isLetter || $0.isNumber }) }
        return String(words.prefix(1) + words.dropFirst().suffix(1)).uppercased()
    }
    /// What an avatar of this size shows: up to 20 pt holds one letter, larger ones both.
    public static func fit(_ initials: String, size: CGFloat) -> String {
        size <= 20 ? String(initials.prefix(1)) : initials
    }
}

/// A meeting as the person page shows it. `id` opens the meeting's note.
public struct PersonMeeting: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var start: Date
    public var end: Date
    public var icon: String?
    public var tileColor: NoteTileColor
    /// One or two lines under the title.
    public var summary: String?
    /// Invitee emails (in-memory store only; the database links people through `meetingPeople`).
    public var attendees: [String]
    /// A Plaud recording without a calendar meeting (the row icon rule of the Meetings feed).
    public var recording: Bool
    /// The recording's length when its meeting has several recordings in the list.
    public var detail: String?

    public init(id: UUID, title: String, start: Date, end: Date, icon: String? = nil,
                tileColor: NoteTileColor = .gray, summary: String? = nil, attendees: [String] = [], recording: Bool = false) {
        self.id = id; self.title = title; self.start = start; self.end = end; self.icon = icon
        self.tileColor = tileColor; self.summary = Person.clean(summary); self.attendees = attendees; self.recording = recording
    }
    init(card: MeetingCard) {
        self.init(id: card.id, title: card.title, start: card.date, end: card.endDate, icon: card.icon,
                  tileColor: card.tileColor, summary: card.description, recording: card.meeting == nil)
    }
    init(event: CalendarEvent) {
        self.init(id: event.meetingID, title: event.title, start: event.start, end: event.end)
    }
    /// Rows for these cards; recordings of one meeting say their length.
    static func rows(_ cards: [MeetingCard]) -> [PersonMeeting] {
        let details = MeetingCard.recordingDetails(cards)
        return cards.map { card in var row = PersonMeeting(card: card); row.detail = details[card.id]; return row }
    }
    func includes(_ person: Person) -> Bool { attendees.contains { person.matches(email: $0) } }
}

/// One change to a card. Email is not editable.
public enum PersonEdit: Equatable, Sendable {
    case name(String?, original: String? = nil), label(UUID?), role(String?), company(PersonCompanyChange), about(String?), photo(Data?)
}

/// Storage boundary for the People screens.
@MainActor public protocol PeopleStore: AnyObject {
    /// Every person, in no particular order.
    func allPeople() -> [Person]
    func person(id: UUID) -> Person?
    /// Exact address match, case-insensitive.
    func person(email: String) -> Person?
    /// Exact email match, else unique trimmed case-insensitive name match.
    func person(matching nameOrEmail: String) -> Person?
    /// Counted past meetings and upcoming calendar meetings with the person.
    func meetings(personID: UUID) -> [PersonMeeting]
    /// List row numbers: counted past meetings and the latest one.
    func listStats(personID: UUID, now: Date) -> (count: Int, lastMet: Date?)
    /// People linked to a meeting card (recording or calendar id), for the Participants card.
    func participants(forCard id: UUID) -> [Person]
    /// The open person page; a store may observe that person's feed.
    func focus(_ personID: UUID?)
    /// Applies an owner edit.
    func apply(_ edit: PersonEdit, to personID: UUID) throws
    /// Called by the store after any change, including ones made elsewhere (agent, calendar).
    var onChange: (() -> Void)? { get set }
    /// Why an observation stopped (GRDB ends it after an error); nil while it runs.
    var observationError: String? { get }
    /// Starts the stopped observations again.
    func retryObservation()
}

extension PeopleStore {
    public var observationError: String? { nil }
    public func retryObservation() {}
    public func listStats(personID: UUID, now: Date) -> (count: Int, lastMet: Date?) {
        let past = meetings(personID: personID).filter { $0.start <= now }
        return (past.count, past.map(\.start).max())
    }
    public func focus(_ personID: UUID?) {}
}

public enum PeopleStoreError: LocalizedError, Equatable {
    case personNotFound
    /// The data layer refused the value; the screen shows this English line, not the agent's message.
    case rejected(String)
    public var errorDescription: String? {
        switch self {
        case .personNotFound: "This person no longer exists."
        case .rejected(let message): message
        }
    }
}

enum PeopleLookup {
    static func nameKey(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    static func byName(_ items: some Sequence<(id: UUID, name: String?)>) -> [String: UUID?] {
        items.reduce(into: [:]) { map, item in
            guard let raw = item.name else { return }
            let key = nameKey(raw)
            guard !key.isEmpty else { return }
            if let existing = map[key] { if existing != item.id { map[key] = .some(nil) } } else { map[key] = item.id }
        }
    }
    static func resolve(_ value: String, byEmail: (String) -> Person?, byName: [String: UUID?], byID: (UUID) -> Person?) -> Person? {
        let key = nameKey(value)
        guard !key.isEmpty else { return nil }
        return byEmail(value) ?? (byName[key] ?? nil).flatMap(byID)
    }
}

/// Previews and tests: fixed people and meetings, matched by invite email.
@MainActor public final class InMemoryPeopleStore: PeopleStore {
    private var people: [UUID: Person]
    private var byEmail: [String: UUID] = [:]
    private var byName: [String: UUID?] = [:]
    private var knownMeetings: [PersonMeeting]
    public var onChange: (() -> Void)?

    public init(people: [Person] = [], meetings: [PersonMeeting] = []) {
        self.people = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        self.knownMeetings = meetings
        rebuildIndexes()
    }
    public func allPeople() -> [Person] { Array(people.values) }
    public func person(id: UUID) -> Person? { people[id] }
    public func person(email: String) -> Person? { byEmail[PersonEmail.normalize(email)].flatMap { people[$0] } }
    public func person(matching nameOrEmail: String) -> Person? {
        PeopleLookup.resolve(nameOrEmail, byEmail: person(email:), byName: byName, byID: person(id:))
    }
    public func meetings(personID: UUID) -> [PersonMeeting] {
        guard let person = people[personID] else { return [] }
        return knownMeetings.filter { $0.includes(person) }
    }
    public func participants(forCard id: UUID) -> [Person] {
        knownMeetings.first { $0.id == id }?.attendees.compactMap(person(email:)) ?? []
    }
    public func apply(_ edit: PersonEdit, to personID: UUID) throws {
        guard var person = people[personID] else { throw PeopleStoreError.personNotFound }
        switch edit {
        case .name(let value, _): person.name = Person.clean(value)
        case .label(let value): person.labelID = value
        case .role(let value): person.role = Person.clean(value)
        case .company(.none): person.companyID = nil
        case .company(.id(let id)): person.companyID = id
        case .company: throw PeopleStoreError.rejected("Create the company first.")
        case .about(let value): person.about = Person.clean(value)
        case .photo(let value): person.photo = value
        }
        people[personID] = person
        if case .name = edit { rebuildIndexes() }
        onChange?()
    }
    private func rebuildIndexes() {
        byEmail = Dictionary(people.values.map { ($0.email, $0.id) }, uniquingKeysWith: { first, _ in first })
        byName = PeopleLookup.byName(people.values.map { ($0.id, $0.name) })
    }
}

// MARK: - Feed avatars

/// Feed and Coming up avatars. A card with people linked through `meetingPeople`
/// shows exactly those people, matched by person id and in the links' order
/// (organizer first, then name), so a renamed person keeps their avatar on every
/// stored meeting. Calendar names are only the fallback for a card without links.
public enum PersonAvatarMatch {
    public static func avatars(names: [String], linked: [Person]) -> (names: [String], people: [Person?]) {
        var seen = Set<UUID>()
        let people = linked.filter { seen.insert($0.id).inserted }
        guard !people.isEmpty else { return (names, names.map { _ in nil }) }
        return (people.map(\.displayName), people.map(Optional.some))
    }
}

// MARK: - Screen projections

/// People list order: a click on a column header, as in Linear's tables; the same
/// orders as MCP `list_people` sort (name, lastMeetingAt) plus the meeting count.
public enum PeopleListSort: String, CaseIterable, Sendable {
    case lastMet, name, meetings
}

public struct PeopleListRow: Identifiable, Equatable {
    public var id: UUID { person.id }
    public let person: Person
    public let meetingCount: Int
    public let lastMet: Date?
}

public struct PersonMeetingDay: Identifiable, Equatable {
    public var id: Date { date }
    public let date: Date
    public let meetings: [PersonMeeting]
}

public struct PersonMeetingStats: Equatable {
    public let first: Date?
    public let last: Date?
    public let next: Date?
    /// Past meetings only.
    public let total: Int
    public let duration: TimeInterval
}

/// Tabs under the person header, the same component as the meeting tabs.
public enum PersonPageTab: String, CaseIterable, Sendable { case meetings = "Meetings", promises = "Promises" }

/// Screen state for People. Owns navigation inside the section and formats dates.
@MainActor @Observable public final class PeopleModel {
    /// Every read of the store registers `storeToken`: a store change (or an owner edit)
    /// re-renders exactly the views that read people or promises through it.
    public private(set) var store: any PeopleStore {
        get { _ = storeToken; return storage }
        set { storage = newValue }
    }
    @ObservationIgnored private var storage: any PeopleStore
    private var storeToken = 0
    /// The app's model: swaps its empty store for the database store once the database is open.
    let followsDatabase: Bool
    /// People section is shown instead of Meetings.
    public var isActive = false {
        // Meeting counts are recounted on every database write; only the People list reads them.
        didSet { if !isActive { (store as? DatabasePeopleStore)?.releaseCounts(); invalidateProjections() } }
    }
    /// Open person page; nil shows the list.
    public var selectedPersonID: UUID?
    /// The person page's tab. Not kept between people: every `open` starts on Meetings.
    public var personTab: PersonPageTab = .meetings
    /// The list's order; Last met (most recent first) by default.
    public var sort: PeopleListSort = .lastMet
    public private(set) var editError: String?
    /// The window's undo (⌘Z and the toast); nil records nothing.
    @ObservationIgnored public var undo: AppUndo?
    /// Counts store changes (people, links, photos): screens that read people through closures key on it.
    public private(set) var revision = 0
    public var timeFormat: TimeFormat = .twentyFourHour
    private let now: () -> Date
    public var timeZone: TimeZone

    public convenience init(store: any PeopleStore, timeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) {
        self.init(store: store, timeZone: timeZone, now: now, followsDatabase: false)
    }
    init(store: any PeopleStore, timeZone: TimeZone, now: @escaping () -> Date, followsDatabase: Bool) {
        self.storage = store; self.timeZone = timeZone; self.now = now; self.followsDatabase = followsDatabase
        self.store.onChange = { [weak self] in self?.storeChanged() }
    }
    /// The window's model; `attachDatabase` replaces the empty store with `DatabasePeopleStore`.
    static func app() -> PeopleModel { PeopleModel(store: InMemoryPeopleStore(), timeZone: .current, now: Date.init, followsDatabase: true) }
    func attachDatabase(_ database: AppDatabase?) {
        guard followsDatabase, let database, !(store is DatabasePeopleStore) else { return }
        store.onChange = nil
        let attached = DatabasePeopleStore(database: database, context: context)
        attached.updateUpcoming(upcoming)
        attached.focus(selectedPersonID)
        store = attached
        store.onChange = { [weak self] in self?.storeChanged() }
        storeChanged()
    }

    public var selectedPerson: Person? { selectedPersonID.flatMap { store.person(id: $0) } }
    public func showList() { isActive = true; selectedPersonID = nil; store.focus(nil) }
    public func open(_ id: UUID) { isActive = true; selectedPersonID = id; personTab = .meetings; editError = nil; store.focus(id) }
    public func leave() { isActive = false; selectedPersonID = nil; store.focus(nil) }
    /// A person deleted while their page is open sends the window back to the list for good:
    /// an agent re-creating the same email (same id) must not reopen the page on its own.
    /// The people observation stopped: the screens say so and offer Try again.
    public private(set) var loadError: String?
    public func retryLoad() { store.retryObservation(); storeChanged() }
    func storeChanged() {
        let error = store.observationError
        if loadError != error { loadError = error }
        revision &+= 1
        invalidateProjections()
        if let id = selectedPersonID, store.person(id: id) == nil {
            selectedPersonID = nil
            store.focus(nil)
        }
        storeToken &+= 1
    }

    // Rows, days and stats are read by the list and person page bodies (each body
    // read used to sort every person or query their meetings again). They are kept
    // until the store changes, the section closes, or the minute turns over.
    private struct ProjectionKey: Equatable { let revision: Int; let minute: Int64; let timeZone: TimeZone; var sort: PeopleListSort = .lastMet }
    private var projectionKey: ProjectionKey { .init(revision: revision, minute: Int64((now().timeIntervalSince1970 / 60).rounded(.down)), timeZone: timeZone) }
    @ObservationIgnored private var rowsCache: (key: ProjectionKey, rows: [PeopleListRow])?
    @ObservationIgnored private var daysCache: [UUID: (key: ProjectionKey, days: [PersonMeetingDay])] = [:]
    @ObservationIgnored private var statsCache: [UUID: (key: ProjectionKey, stats: PersonMeetingStats)] = [:]
    private func invalidateProjections() { rowsCache = nil; daysCache = [:]; statsCache = [:] }

    /// List order by `sort`: Last met puts the most recently met first and people never met
    /// last; Meetings the most met first; Name A to Z. Ties go by name.
    public var rows: [PeopleListRow] {
        var key = projectionKey
        key.sort = sort
        if let cached = rowsCache, cached.key == key { return cached.rows }
        let current = now()
        let rows = Self.sorted(store.allPeople().map { person in
            let stats = store.listStats(personID: person.id, now: current)
            return PeopleListRow(person: person, meetingCount: stats.count, lastMet: stats.lastMet)
        }, by: sort)
        rowsCache = (key, rows)
        return rows
    }
    static func sorted(_ rows: [PeopleListRow], by sort: PeopleListSort) -> [PeopleListRow] {
        let byName = { (lhs: PeopleListRow, rhs: PeopleListRow) -> Bool in
            let order = lhs.person.displayName.localizedCaseInsensitiveCompare(rhs.person.displayName)
            return order == .orderedSame ? lhs.person.id.uuidString < rhs.person.id.uuidString : order == .orderedAscending
        }
        return rows.sorted { lhs, rhs in
            switch sort {
            case .name: return byName(lhs, rhs)
            case .meetings: return lhs.meetingCount != rhs.meetingCount ? lhs.meetingCount > rhs.meetingCount : byName(lhs, rhs)
            case .lastMet:
                switch (lhs.lastMet, rhs.lastMet) {
                case let (l?, r?) where l != r: return l > r
                case (.some, nil): return true
                case (nil, .some): return false
                default: return byName(lhs, rhs)
                }
            }
        }
    }
    /// People linked to a meeting card through `meetingPeople` (never by name).
    public func participants(forCard id: UUID) -> [Person] { store.participants(forCard: id) }
    /// Past meetings grouped by day, newest first, as on Meetings.
    public func days(for id: UUID) -> [PersonMeetingDay] {
        let key = projectionKey
        if let cached = daysCache[id], cached.key == key { return cached.days }
        let current = now()
        let past = store.meetings(personID: id).filter { $0.start <= current }
        let grouped = Dictionary(grouping: past) { calendar.startOfDay(for: $0.start) }
        let days = grouped.keys.sorted(by: >).map { PersonMeetingDay(date: $0, meetings: grouped[$0, default: []].sorted { $0.start > $1.start }) }
        daysCache[id] = (key, days)
        return days
    }
    public func stats(for id: UUID) -> PersonMeetingStats {
        let key = projectionKey
        if let cached = statsCache[id], cached.key == key { return cached.stats }
        let current = now()
        let all = store.meetings(personID: id)
        let past = all.filter { $0.start <= current }
        let stats = PersonMeetingStats(first: past.map(\.start).min(), last: past.map(\.start).max(),
            next: all.filter { $0.start > current }.map(\.start).min(), total: past.count,
            duration: past.reduce(0) { $0 + max(0, $1.end.timeIntervalSince($1.start)) })
        statsCache[id] = (key, stats)
        return stats
    }

    /// Text edits return false when refused: the page keeps the draft open and says why.
    @discardableResult public func setName(_ value: String, for id: UUID, originalName: String? = nil) -> Bool {
        apply(.name(value, original: originalName), id)
    }
    public func setLabel(_ value: UUID?, for id: UUID) {
        let previous = store.person(id: id)?.labelID
        guard apply(.label(value), id), previous != value else { return }
        undo?.record(value == nil ? "Label removed" : "Label changed", name: "Change Label") { [weak self] in self?.setLabel(previous, for: id) }
    }
    @discardableResult public func setRole(_ value: String, for id: UUID) -> Bool { apply(.role(value), id) }
    public func setCompany(_ value: PersonCompanyChange, for id: UUID) { apply(.company(value), id) }
    @discardableResult public func setAbout(_ value: String, for id: UUID) -> Bool { apply(.about(value), id) }
    public func setPhoto(_ value: Data?, for id: UUID) { apply(.photo(value), id) }
    public func clearError() { editError = nil }
    @discardableResult private func apply(_ edit: PersonEdit, _ id: UUID) -> Bool {
        do { try store.apply(edit, to: id); editError = nil } catch { editError = error.localizedDescription }
        invalidateProjections()
        storeToken &+= 1
        return editError == nil
    }

    /// Feed context (disabled calendars, first launch, zone): counts follow the Meetings feed.
    func syncContext(disabledIDs: Set<String>, firstLaunch: Date?, timeZone: TimeZone) {
        context = .init(disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        (store as? DatabasePeopleStore)?.configure(context)
        invalidateProjections()
    }
    /// Live calendar events (Coming up) for «Next» and participants of meetings not stored yet.
    /// Kept here too: the calendar can answer before the database store is attached.
    func syncUpcoming(_ events: [CalendarEvent]) {
        upcoming = events
        (store as? DatabasePeopleStore)?.updateUpcoming(events)
        invalidateProjections()
    }
    @ObservationIgnored private var context = DatabasePeopleStore.Context()
    @ObservationIgnored private var upcoming: [CalendarEvent] = []

    // MARK: Formatting (en_US, display time zone)

    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }
    func format(_ date: Date, _ pattern: String) -> String { DisplayDateFormatters.string(date, pattern, timeZone: timeZone) }
    /// «Today», «Wed, Oct 21» — the Meetings day label.
    func dayLabel(_ date: Date) -> String {
        calendar.isDate(date, inSameDayAs: now()) ? "Today" : format(date, "EEE, MMM d")
    }
    /// «Today», «Yesterday», «Oct 21», or «Oct 21, 2025» for another year.
    func shortDate(_ date: Date) -> String {
        let current = now()
        if calendar.isDate(date, inSameDayAs: current) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: current), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: current), calendar.isDate(date, inSameDayAs: tomorrow) { return "Tomorrow" }
        return calendar.component(.year, from: date) == calendar.component(.year, from: current)
            ? format(date, "MMM d") : format(date, "MMM d, yyyy")
    }
    /// Person page «Next»: «Today», «Tomorrow», else «Mon, Nov 23».
    func nextLabel(_ date: Date) -> String {
        let current = now()
        if calendar.isDate(date, inSameDayAs: current) { return "Today" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: current), calendar.isDate(date, inSameDayAs: tomorrow) { return "Tomorrow" }
        return format(date, "EEE, MMM d")
    }
    func time(_ date: Date) -> String { format(date, timeFormat.pattern("HH:mm")) }
    /// List «Last met»: «Today», «Yesterday», «3d ago», «2w ago» (exact date on hover).
    func relative(_ date: Date) -> String { RelativeDate.short(date, now: now(), calendar: calendar) }
    /// «12 meetings · 9 h», «1 meeting», «3 meetings · 45 min».
    static func totalLine(_ stats: PersonMeetingStats) -> String {
        let count = CountFormat.meetings(stats.total)
        guard stats.total > 1, stats.duration >= 60 else { return count }
        let minutes = Int((stats.duration / 60).rounded())
        return count + " · " + (minutes >= 60 ? "\(Int((Double(minutes) / 60).rounded())) h" : "\(minutes) min")
    }
}

/// English counts for labels and VoiceOver: «1 meeting», «3 meetings», «1 person», «2 people».
enum CountFormat {
    static func phrase(_ count: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(count) " + (count == 1 ? singular : plural ?? singular + "s")
    }
    static func meetings(_ count: Int) -> String { phrase(count, "meeting") }
    static func people(_ count: Int) -> String { phrase(count, "person", "people") }
}
