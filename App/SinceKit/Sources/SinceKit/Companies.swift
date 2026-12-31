import Observation
import Foundation
import GRDB

// Companies: the screen layer over the Companies data layer. The app
// uses `DatabaseCompaniesStore`; `InMemoryCompaniesStore` backs previews and tests.
// The screens talk to `CompaniesModel`, which reads people (photos, names) from
// the window's `PeopleModel`.

/// Storage boundary for the Companies screens and Settings › Labels.
@MainActor public protocol CompaniesStore: AnyObject {
    /// Companies, labels and the owner's domains (cheap, always current).
    var directory: PeopleDirectory { get }
    /// Every company with its people and counts; a store may start counting on first read.
    func summaries() -> [CompanySummary]
    /// The open company page; nil until loaded or once deleted.
    func page(_ id: UUID) -> CompanyPage?
    /// The open page (nil: none); a store observes only that company's feed.
    func focus(_ id: UUID?)
    /// The Companies list closed: stop recounting on every write.
    func releaseSummaries()
    /// False until the first counted list arrives (no «No companies yet» flash).
    var summariesLoaded: Bool { get }
    func createCompany(name: String) throws -> UUID
    func updateCompany(_ id: UUID, _ changes: CompanyChanges) throws
    func deleteCompany(_ id: UUID) throws
    func createLabel(name: String) throws -> UUID
    func updateLabel(_ id: UUID, name: String?, icon: String?, color: String?) throws
    func deleteLabel(_ id: UUID) throws
    /// Called after any change, including ones made elsewhere (agent, calendar).
    var onChange: (() -> Void)? { get set }
    /// Why an observation stopped (GRDB ends it after an error); nil while it runs.
    var observationError: String? { get }
    /// Starts the stopped observations again.
    func retryObservation()
}

extension CompaniesStore {
    public var observationError: String? { nil }
    public func retryObservation() {}
}

public enum CompaniesStoreError: LocalizedError, Equatable {
    case rejected(String)
    public var errorDescription: String? { switch self { case .rejected(let message): message } }
    /// The data layer writes for agents (tool names, fields); the owner reads plain English.
    static func owner(_ error: Error) -> CompaniesStoreError {
        switch error as? CompanyError {
        case .domainTaken(let domain, _)?: return .rejected("\(domain) already belongs to another company.")
        case .hasPeople?: return .rejected("Move this company's people first: only an empty company can be deleted.")
        case .notFound?: return .rejected("This company no longer exists.")
        case .labelTaken(let name)?: return .rejected("A label named “\(name)” already exists.")
        case .nameTaken(let name, _)?: return .rejected("A company named “\(name)” already exists.")
        case .labelNotFound?: return .rejected("This label no longer exists.")
        case .invalid(let message)? where message.contains("personal mailbox"): return .rejected("A personal email domain can't identify a company.")
        case .invalid(let message)? where message.contains("is not a domain"): return .rejected("Enter an email domain, like acme.com.")
        case .invalid(let message)? where message.contains("without domains"): return .rejected("A company without a domain needs a name.")
        default: return .rejected("Not saved: use one line of at most \(CompanyFieldLimit.name) characters.")
        }
    }
}

/// The open company: its summary and counted meetings, newest first.
public struct CompanyPage: Equatable {
    public let summary: CompanySummary
    public let meetings: [PersonMeeting]
    public init(summary: CompanySummary, meetings: [PersonMeeting]) { self.summary = summary; self.meetings = meetings }
}

/// Companies list order: a click on a column header, matching `PeopleListSort`.
public enum CompaniesListSort: String, CaseIterable, Sendable {
    case lastMet, name, people, meetings
}

/// One Companies list row.
public struct CompanyListRow: Identifiable, Equatable {
    public var id: UUID { company.id }
    public let company: CompanyRecord
    public let own: Bool
    /// The company's people, most meetings first (the avatar stack shows five).
    public let people: [Person]
    public let meetingCount: Int
    public let lastMet: Date?
}

/// People card row on the company page.
public struct CompanyPersonRow: Identifiable, Equatable {
    public var id: UUID { person.id }
    public let person: Person
    public let meetingCount: Int
}

/// Screen state for Companies and Settings › Labels. Owns navigation inside the section.
@MainActor @Observable public final class CompaniesModel {
    /// Every read of the store registers `storeToken` (as in `PeopleModel`).
    public private(set) var store: any CompaniesStore {
        get { _ = storeToken; return storage }
        set { storage = newValue }
    }
    @ObservationIgnored private var storage: any CompaniesStore
    private var storeToken = 0
    @ObservationIgnored let followsDatabase: Bool
    @ObservationIgnored public let people: PeopleModel
    /// Companies section is shown instead of Meetings.
    public var isActive = false {
        didSet { if !isActive { storage.releaseSummaries(); invalidateProjections() } }
    }
    /// Open company page; nil shows the list.
    public var selectedCompanyID: UUID?
    /// The list's order; Last met (most recent first) by default.
    public var sort: CompaniesListSort = .lastMet
    public private(set) var editError: String?
    /// Which label row failed a rename, so the error sits under that row instead of the page bottom.
    public internal(set) var labelRenameErrorID: UUID?
    /// Delete label confirmation for this label; nil when closed.
    public var pendingLabelDeletion: UUID?
    public var timeFormat: MeetTimeFormat = .twentyFourHour
    @ObservationIgnored private let now: () -> Date
    public var timeZone: TimeZone

    public convenience init(store: any CompaniesStore, people: PeopleModel, timeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) {
        self.init(store: store, people: people, timeZone: timeZone, now: now, followsDatabase: false)
    }
    init(store: any CompaniesStore, people: PeopleModel, timeZone: TimeZone, now: @escaping () -> Date, followsDatabase: Bool) {
        self.storage = store; self.people = people; self.timeZone = timeZone; self.now = now; self.followsDatabase = followsDatabase
        self.storage.onChange = { [weak self] in self?.storeChanged() }
    }
    /// The window's model; `attachDatabase` replaces the empty store with `DatabaseCompaniesStore`.
    static func app(people: PeopleModel) -> CompaniesModel {
        CompaniesModel(store: InMemoryCompaniesStore(), people: people, timeZone: .current, now: Date.init, followsDatabase: true)
    }
    func attachDatabase(_ database: MeetDatabase?) {
        guard followsDatabase, let database, !(storage is DatabaseCompaniesStore) else { return }
        storage.onChange = nil
        let attached = DatabaseCompaniesStore(database: database, context: context)
        storage = attached
        storage.onChange = { [weak self] in self?.storeChanged() }
        storage.focus(selectedCompanyID)
        invalidateProjections()
        storeToken &+= 1
    }
    func syncContext(disabledIDs: Set<String>, firstLaunch: Date?, timeZone: TimeZone) {
        context = .init(disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        (storage as? DatabaseCompaniesStore)?.configure(context)
        invalidateProjections()
    }
    @ObservationIgnored private var context = DatabasePeopleStore.Context()

    public var directory: PeopleDirectory { store.directory }
    public var labels: [LabelRecord] { directory.labels }
    public func label(_ id: UUID?) -> LabelRecord? { directory.label(id) }
    public func company(_ id: UUID?) -> CompanyRecord? { directory.company(id) }
    public var selectedCompany: CompanyRecord? { company(selectedCompanyID) }

    public func showList() { isActive = true; selectedCompanyID = nil; storage.focus(nil); editError = nil }
    public func open(_ id: UUID) { isActive = true; selectedCompanyID = id; editError = nil; storage.focus(id) }
    public func leave() { isActive = false; selectedCompanyID = nil; storage.focus(nil) }
    /// A companies observation stopped: the screens say so and offer Try again.
    public private(set) var loadError: String?
    public func retryLoad() { storage.retryObservation(); storeChanged() }
    private func storeChanged() {
        let error = storage.observationError
        if loadError != error { loadError = error }
        invalidateProjections()
        if let id = selectedCompanyID, storage.directory.company(id) == nil {
            selectedCompanyID = nil
            storage.focus(nil)
        }
        if let id = pendingLabelDeletion, storage.directory.label(id) == nil { pendingLabelDeletion = nil }
        storeToken &+= 1
    }

    // Rows are read by the list body; kept until the store or people change or the minute turns.
    private struct ProjectionKey: Equatable { let token: Int; let people: Int; let minute: Int64; var sort: CompaniesListSort = .lastMet }
    @ObservationIgnored private var rowsCache: (key: ProjectionKey, rows: [CompanyListRow])?
    private func invalidateProjections() { rowsCache = nil }
    private var projectionKey: ProjectionKey {
        .init(token: storeToken, people: people.revision, minute: Int64((now().timeIntervalSince1970 / 60).rounded(.down)))
    }

    /// List order by `sort`: Last met puts the most recent meeting first; People and Meetings
    /// sort descending; Name A to Z. Empty values go last and ties go by name.
    public var rows: [CompanyListRow] {
        var key = projectionKey
        key.sort = sort
        if let cached = rowsCache, cached.key == key { return cached.rows }
        let rows = Self.sorted(store.summaries().map { summary in
            CompanyListRow(company: summary.company, own: summary.own, people: summary.people.map(person(from:)),
                           meetingCount: summary.meetingsCount, lastMet: summary.lastMeetingAt.flatMap(PlaudTime.parseUTC))
        }, by: sort)
        rowsCache = (key, rows)
        return rows
    }
    static func sorted(_ rows: [CompanyListRow], by sort: CompaniesListSort) -> [CompanyListRow] {
        let byName = { (lhs: CompanyListRow, rhs: CompanyListRow) -> Bool in
            let left = lhs.company.displayName, right = rhs.company.displayName
            if left.isEmpty != right.isEmpty { return !left.isEmpty }
            let order = left.localizedCaseInsensitiveCompare(right)
            return order == .orderedSame ? lhs.company.id.uuidString < rhs.company.id.uuidString : order == .orderedAscending
        }
        return rows.sorted { lhs, rhs in
            switch sort {
            case .name: return byName(lhs, rhs)
            case .people: return lhs.people.count != rhs.people.count ? lhs.people.count > rhs.people.count : byName(lhs, rhs)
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
    /// People card rows of the open company, most meetings first.
    public func peopleRows(_ id: UUID) -> [CompanyPersonRow] {
        (store.page(id)?.summary.people ?? []).map { CompanyPersonRow(person: person(from: $0), meetingCount: $0.meetingsCount) }
    }
    /// Past meetings of the company's people grouped by day, newest first.
    public func days(for id: UUID) -> [PersonMeetingDay] {
        guard let page = store.page(id) else { return [] }
        let current = now()
        let past = page.meetings.filter { $0.start <= current }
        let grouped = Dictionary(grouping: past) { calendar.startOfDay(for: $0.start) }
        return grouped.keys.sorted(by: >).map { PersonMeetingDay(date: $0, meetings: grouped[$0, default: []].sorted { $0.start > $1.start }) }
    }
    /// Feed row avatars: the company's people linked to that meeting card.
    public func avatars(card id: UUID, company: UUID) -> [Person] {
        let members = Set((store.page(company)?.summary.people ?? []).map(\.id))
        return people.participants(forCard: id).filter { members.contains($0.id) }
    }
    /// True once the counted list arrived.
    public var rowsLoaded: Bool { store.summariesLoaded }
    /// True once the page's first read arrived (avoids a «No meetings yet» flash).
    public func isLoaded(_ id: UUID) -> Bool { store.page(id) != nil }
    private func person(from summary: PersonSummary) -> Person {
        people.store.person(id: summary.id) ?? Person(record: summary.person)
    }
    /// Companies for the person page picker: the most recently met first when the list
    /// is already counted, else the most people first, then by name. Never starts counting.
    public var pickerCompanies: [CompanyRecord] {
        let cached = rowsCache.map { $0.key.sort == .lastMet ? $0.rows : Self.sorted($0.rows, by: .lastMet) } ?? []
        let recency = Dictionary(uniqueKeysWithValues: cached.map(\.id).enumerated().map { ($1, $0) })
        var members: [UUID: Int] = [:]
        for person in people.store.allPeople() { if let company = person.companyID { members[company, default: 0] += 1 } }
        return directory.companies.values.sorted { a, b in
            if let x = recency[a.id], let y = recency[b.id], x != y { return x < y }
            let m = members[a.id] ?? 0, n = members[b.id] ?? 0
            if m != n { return m > n }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }
    /// Number of people with each label (Settings › Labels).
    public var labelCounts: [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for person in people.store.allPeople() { if let label = person.labelID { counts[label, default: 0] += 1 } }
        return counts
    }

    // MARK: Edits

    /// Text edits return false when refused: the page keeps the draft open and says why.
    @discardableResult public func setName(_ value: String, for id: UUID) -> Bool {
        run { try store.updateCompany(id, CompanyChanges(name: value)) }; return editError == nil
    }
    @discardableResult public func setDescription(_ value: String, for id: UUID) -> Bool {
        run { try store.updateCompany(id, CompanyChanges(description: value)) }; return editError == nil
    }
    /// A prepared PNG (`PersonPhoto.logo`, shrunk off the main thread) or nil: back to the favicon.
    public func setLogo(_ png: Data?, for id: UUID) { run { try store.updateCompany(id, CompanyChanges(logo: png.map(CompanyLogoChange.set) ?? .remove)) } }
    /// The page edits the first domain; others stay for the agent.
    @discardableResult public func setDomain(_ value: String, for id: UUID) -> Bool {
        guard let company = company(id) else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = company.domains.first
        guard trimmed.lowercased() != old else { return true }
        run {
            if trimmed.isEmpty {
                try store.updateCompany(id, CompanyChanges(removeDomains: old.map { [$0] } ?? []))
            } else {
                guard let domain = CompanyDomain.normalize(trimmed) else { throw CompanyError.invalid("“\(trimmed)” is not a domain.") }
                try store.updateCompany(id, CompanyChanges(addDomains: [domain], removeDomains: old.map { [$0] } ?? []))
            }
        }
        return editError == nil
    }
    /// Deletes an empty company and returns to the list.
    public func delete(_ id: UUID) {
        run { try store.deleteCompany(id) }
        if editError == nil, selectedCompanyID == id { showList() }
    }
    /// The person page Company picker.
    public func setCompany(_ change: PersonCompanyChange, for person: UUID) {
        if storage is DatabaseCompaniesStore { people.setCompany(change, for: person); return }
        switch change {
        case .create(let name), .named(let name):
            do { people.setCompany(.id(try store.createCompany(name: name)), for: person) }
            catch { editError = CompaniesStoreError.owner(error).localizedDescription }
        default: people.setCompany(change, for: person)
        }
    }
    public func addLabel() -> UUID? {
        var name = "New label", index = 2
        while labels.contains(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) { name = "New label \(index)"; index += 1 }
        var id: UUID?
        run { id = try store.createLabel(name: name) }
        return id
    }
    @discardableResult public func renameLabel(_ id: UUID, to name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clearError()
            return true
        }
        run { try store.updateLabel(id, name: name, icon: nil, color: nil) }
        labelRenameErrorID = editError == nil ? nil : id
        return editError == nil
    }
    public func setLabelLook(_ id: UUID, icon: String? = nil, color: String? = nil) { run { try store.updateLabel(id, name: nil, icon: icon, color: color) } }
    public func deleteLabel(_ id: UUID) { run { try store.deleteLabel(id) } }
    public func clearError() { editError = nil; labelRenameErrorID = nil }
    private func run(_ body: () throws -> Void) {
        labelRenameErrorID = nil
        do { try body(); editError = nil } catch { editError = CompaniesStoreError.owner(error).localizedDescription }
        invalidateProjections()
        storeToken &+= 1
    }

    // MARK: Formatting

    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }
    func dayLabel(_ date: Date) -> String { calendar.isDate(date, inSameDayAs: now()) ? "Today" : DisplayDateFormatters.string(date, "EEE, MMM d", timeZone: timeZone) }
    func time(_ date: Date) -> String { DisplayDateFormatters.string(date, timeFormat.pattern("HH:mm"), timeZone: timeZone) }
    func relative(_ date: Date) -> String { MeetRelativeDate.short(date, now: now(), calendar: calendar) }
    func exactDate(_ date: Date) -> String { DisplayDateFormatters.string(date, "EEE, MMM d, yyyy", timeZone: timeZone) }
}

/// «Today», «Yesterday», «2d ago» … «13d ago», «2w ago» … «4w ago», then months and
/// years (People and Companies «Last met»; the exact date is on hover).
enum MeetRelativeDate {
    static func short(_ date: Date, now: Date, calendar: Calendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ..<1: return "Today"
        case 1: return "Yesterday"
        case 2..<14: return "\(days)d ago"
        case 14..<35: return "\(days / 7)w ago"
        case 35..<365: return "\(max(1, days / 30))mo ago"
        default: return "\(days / 365)y ago"
        }
    }
}

// MARK: - In-memory store

/// Previews and tests: fixed companies, labels and counts.
@MainActor public final class InMemoryCompaniesStore: CompaniesStore {
    public private(set) var directory: PeopleDirectory
    private var summaryList: [CompanySummary]
    private var pages: [UUID: [PersonMeeting]]
    public var onChange: (() -> Void)?
    public init(directory: PeopleDirectory = PeopleDirectory(), summaries: [CompanySummary] = [], pages: [UUID: [PersonMeeting]] = [:]) {
        self.directory = directory; summaryList = summaries; self.pages = pages
    }
    public func summaries() -> [CompanySummary] { summaryList.filter { directory.companies[$0.id] != nil }.map(refreshed) }
    public func page(_ id: UUID) -> CompanyPage? {
        guard directory.companies[id] != nil, let summary = summaryList.first(where: { $0.id == id }) else { return nil }
        return CompanyPage(summary: refreshed(summary), meetings: pages[id] ?? [])
    }
    public func focus(_ id: UUID?) {}
    public func releaseSummaries() {}
    public var summariesLoaded: Bool { true }
    private func refreshed(_ summary: CompanySummary) -> CompanySummary {
        guard let company = directory.companies[summary.id] else { return summary }
        return CompanySummary(company: company, own: directory.isOwn(company), people: summary.people,
                              meetingsCount: summary.meetingsCount, lastMeetingAt: summary.lastMeetingAt)
    }
    public func createCompany(name: String) throws -> UUID {
        let name = try MeetDatabase.text(name, "name", limit: CompanyFieldLimit.name)
        let id = UUID()
        directory.companies[id] = CompanyRecord(id: id, name: name, description: "", auto: false, domains: [], createdAt: "", updatedAt: "")
        onChange?()
        return id
    }
    public func updateCompany(_ id: UUID, _ changes: CompanyChanges) throws {
        guard let old = directory.companies[id] else { throw CompanyError.notFound }
        var domains = old.domains.filter { !changes.removeDomains.contains($0) }
        for domain in changes.addDomains {
            if let owner = directory.domainCompany[domain], owner != id { throw CompanyError.domainTaken(domain: domain, company: owner) }
            if !domains.contains(domain) { domains.append(domain) }
        }
        let name = try changes.name.map { try MeetDatabase.text($0, "name", limit: CompanyFieldLimit.name) } ?? old.name
        guard !name.isEmpty || !domains.isEmpty else { throw CompanyError.invalid("A company without domains needs a name.") }
        for domain in old.domains { directory.domainCompany[domain] = nil }
        for domain in domains { directory.domainCompany[domain] = id }
        directory.companies[id] = CompanyRecord(id: id, name: name,
            description: try changes.description.map { try MeetDatabase.text($0, "description", limit: CompanyFieldLimit.description) } ?? old.description,
            auto: false, domains: domains, createdAt: old.createdAt, updatedAt: old.updatedAt,
            logo: changes.logo.map { change -> Data? in if case .set(let data) = change { return data } else { return nil } } ?? old.logo)
        onChange?()
    }
    public func deleteCompany(_ id: UUID) throws {
        let count = summaryList.first { $0.id == id }?.people.count ?? 0
        guard count == 0 else { throw CompanyError.hasPeople(count) }
        for domain in directory.companies[id]?.domains ?? [] { directory.domainCompany[domain] = nil }
        directory.companies[id] = nil
        onChange?()
    }
    public func createLabel(name: String) throws -> UUID {
        let id = UUID()
        directory.labels.append(LabelRecord(id: id, name: name, icon: "bookmark", color: "gray", position: (directory.labels.map(\.position).max() ?? -1) + 1))
        onChange?()
        return id
    }
    public func updateLabel(_ id: UUID, name: String?, icon: String?, color: String?) throws {
        guard let index = directory.labels.firstIndex(where: { $0.id == id }) else { throw CompanyError.labelNotFound([]) }
        let old = directory.labels[index]
        if let name, directory.labels.contains(where: { $0.id != id && $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) {
            throw CompanyError.labelTaken(name)
        }
        directory.labels[index] = LabelRecord(id: id, name: name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? old.name,
                                              icon: icon ?? old.icon, color: color ?? old.color, position: old.position)
        onChange?()
    }
    public func deleteLabel(_ id: UUID) throws {
        directory.labels.removeAll { $0.id == id }
        onChange?()
    }
}

// MARK: - Database store

/// The app's Companies store: observes the directory always, counts only while the
/// list is open, and the open company's page only while it is open. Counting runs
/// on GRDB's reader queue (`.async`): it resolves every feed card.
@MainActor public final class DatabaseCompaniesStore: CompaniesStore {
    private let database: MeetDatabase
    private let now: @Sendable () -> Date
    private var context: DatabasePeopleStore.Context
    public private(set) var directory = PeopleDirectory()
    private var summaryList: [CompanySummary] = []
    private var summariesObservation: AnyDatabaseCancellable?
    private var directoryObservation: AnyDatabaseCancellable?
    private var focusedID: UUID?
    private var focusedPage: CompanyPage?
    private var focusObservation: AnyDatabaseCancellable?
    public private(set) var observationError: String?
    public var onChange: (() -> Void)?

    public init(database: MeetDatabase, context: DatabasePeopleStore.Context = .init(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database; self.context = context; self.now = now
        observeDirectory()
    }
    public func retryObservation() {
        observationError = nil
        observeDirectory()
        if summariesObservation != nil { summariesObservation = nil; observeSummaries() }
        if let focusedID { observeFocus(focusedID) }
    }
    private func observeDirectory() {
        directoryObservation = database.observeDirectory(onError: { [weak self] in self?.failed($0) }) { [weak self] directory in
            guard let self else { return }
            self.directory = directory
            self.onChange?()
        }
        warmSummaries()
    }
    /// PERF-02: counting resolves every card (~0.4 s on 1,500 meetings in Debug). The app
    /// counts once in the background at launch and keeps the last list after the Companies
    /// list closes, so opening it shows rows at once while the observation brings them up to date.
    private func warmSummaries() {
        guard database.writer is DatabasePool else { return }
        let database = database, context = context, now = now
        Task { [weak self] in
            let list = try? await database.writer.read { db in
                try MeetDatabase.companySummaries(in: db, now: now(), disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch,
                                                  timeZone: context.timeZone)
            }
            guard let self, let list, !self.summariesLoaded, self.context == context else { return }
            self.summaryList = list
            self.summariesLoaded = true
            self.onChange?()
        }
    }
    public func configure(_ next: DatabasePeopleStore.Context) {
        guard next != context else { return }
        context = next
        if summariesObservation == nil, summariesLoaded { summariesLoaded = false; summaryList = []; warmSummaries() }
        if summariesObservation != nil { summariesObservation = nil; observeSummaries() }
        if let focusedID { observeFocus(focusedID) }
    }
    public func summaries() -> [CompanySummary] { observeSummaries(); return summaryList }
    public func page(_ id: UUID) -> CompanyPage? { id == focusedID ? focusedPage : nil }
    public func focus(_ id: UUID?) {
        guard id != focusedID else { return }
        focusObservation = nil; focusedID = id; focusedPage = nil
        if let id { observeFocus(id) }
    }
    /// Stops counting; the last list stays for the next open, which brings it up to date.
    public func releaseSummaries() { summariesObservation = nil }
    public private(set) var summariesLoaded = false
    var observesSummaries: Bool { summariesObservation != nil }

    public func createCompany(name: String) throws -> UUID { try database.createCompany(name: name).id }
    public func updateCompany(_ id: UUID, _ changes: CompanyChanges) throws { try database.updateCompany(id, changes) }
    public func deleteCompany(_ id: UUID) throws { try database.deleteCompany(id) }
    public func createLabel(name: String) throws -> UUID { try database.createLabel(name: name).id }
    public func updateLabel(_ id: UUID, name: String?, icon: String?, color: String?) throws {
        try database.updateLabel(id, name: name, icon: icon, color: color)
    }
    public func deleteLabel(_ id: UUID) throws { try database.deleteLabel(id) }

    private func observeSummaries() {
        guard summariesObservation == nil else { return }
        let context = context
        summariesObservation = database.observeCompanySummaries(now: now, disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch,
                                                                timeZone: context.timeZone, onError: { [weak self] in self?.failed($0) }) { [weak self] list in
            guard let self, self.summariesObservation != nil else { return }
            self.summaryList = list
            self.summariesLoaded = true
            self.onChange?()
        }
    }
    private func observeFocus(_ id: UUID) {
        let context = context
        focusObservation = database.observeCompanyPage(id, now: now, disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch,
                                                       timeZone: context.timeZone, onError: { [weak self] in self?.failed($0) }) { [weak self] page in
            guard let self, self.focusedID == id else { return }
            self.focusedPage = page.map { CompanyPage(summary: $0.summary, meetings: PersonMeeting.rows($0.cards)) }
            self.onChange?()
        }
    }
    private func failed(_ error: Error) {
        observationError = error.localizedDescription
        onChange?()
    }
}
