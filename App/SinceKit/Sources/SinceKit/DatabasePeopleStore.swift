import Foundation
import GRDB

/// The app's People store: reads and observes `AppDatabase` and writes
/// owner edits through `updatePerson`, the same write layer the agent socket uses,
/// so an owner edit and an agent edit reach each other through observation.
/// Counts come from `PersonMeetings.cards`; «Next» comes from the live calendar.
@MainActor public final class DatabasePeopleStore: PeopleStore {
    /// The Meetings feed context: counted cards follow the same calendars and first launch.
    public struct Context: Equatable {
        public var disabledIDs: Set<String>
        public var firstLaunch: Date?
        public var timeZone: TimeZone
        public init(disabledIDs: Set<String> = [], firstLaunch: Date? = nil, timeZone: TimeZone = .current) {
            self.disabledIDs = disabledIDs; self.firstLaunch = firstLaunch; self.timeZone = timeZone
        }
    }

    private let database: AppDatabase
    private let now: @Sendable () -> Date
    private var context: Context
    /// People cards (records, photo flag): cheap, always observed for feed avatars and pickers.
    private var records: [UUID: PersonRecord] = [:]
    /// Meeting counts for the People list; observed only while someone reads them (see `listStats`).
    private var counts: [UUID: PersonSummary] = [:]
    private var countsObservation: AnyDatabaseCancellable?
    private var byEmail: [String: UUID] = [:]
    private var byName: [String: UUID?] = [:]
    /// Photo bytes keyed by person, refreshed when `updatedAt` changes.
    private var photos: [UUID: (stamp: String, data: Data)] = [:]
    private var cardParticipants: [UUID: [MeetingParticipant]] = [:]
    private var upcoming: [CalendarEvent] = [] {
        didSet {
            var byID: [UUID: CalendarEvent] = [:]
            for event in upcoming where byID[event.meetingID] == nil { byID[event.meetingID] = event }
            upcomingByID = byID
        }
    }
    /// Feed rows look up their live event by card id; `meetingID` hashes on every call.
    private var upcomingByID: [UUID: CalendarEvent] = [:]
    private var focusedID: UUID?
    private var focusedCards: [MeetingCard] = []
    private var peopleObservation: AnyDatabaseCancellable?
    private var participantsObservation: AnyDatabaseCancellable?
    private var focusObservation: AnyDatabaseCancellable?
    public private(set) var observationError: String?
    public var onChange: (() -> Void)?

    public init(database: AppDatabase, context: Context = Context(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database; self.context = context; self.now = now
        startObservation()
        prefetchCounts()
    }

    /// Restarts the counting observations when the feed context changes.
    public func configure(_ next: Context) {
        guard next != context else { return }
        context = next
        if countsObservation == nil { counts = [:]; prefetchCounts() }
        startObservation()
        if let focusedID { observeFocus(focusedID) }
    }
    public func updateUpcoming(_ events: [CalendarEvent]) {
        guard events != upcoming else { return }
        upcoming = events
        onChange?()
    }

    // MARK: PeopleStore

    public func allPeople() -> [Person] { records.values.map { person(from: $0) } }
    public func person(id: UUID) -> Person? { records[id].map { person(from: $0) } }
    public func person(email: String) -> Person? { byEmail[PersonEmail.normalize(email)].flatMap(person(id:)) }
    public func person(matching nameOrEmail: String) -> Person? {
        PeopleLookup.resolve(nameOrEmail, byEmail: person(email:), byName: byName, byID: person(id:))
    }
    public func meetings(personID id: UUID) -> [PersonMeeting] {
        let cards = id == focusedID ? focusedCards : ((try? database.personMeetings(id, now: now(), disabledIDs: context.disabledIDs,
            firstLaunch: context.firstLaunch, timeZone: context.timeZone)) ?? [])
        return PersonMeeting.rows(cards) + upcomingMeetings(id)
    }
    public func listStats(personID: UUID, now: Date) -> (count: Int, lastMet: Date?) {
        observeCounts()
        guard let summary = counts[personID] else { return (0, nil) }
        return (summary.meetingsCount, summary.lastMeetingAt.flatMap(PlaudTime.parseUTC))
    }
    /// Stored links first; a live meeting not stored yet links by its invitees' emails.
    public func participants(forCard id: UUID) -> [Person] {
        if let stored = cardParticipants[id], !stored.isEmpty {
            return stored.compactMap { $0.person.map { person(from: $0) } }
        }
        guard let event = upcomingByID[id] else { return [] }
        // Same order as stored links (organizer first, then name): EventKit's guest order changes between reads.
        let organizers = Set(event.participants.filter(\.organizer).map(\.email))
        var seen = Set<UUID>()
        return event.participants.compactMap { person(email: $0.email) }.filter { seen.insert($0.id).inserted }.sorted {
            let a = organizers.contains($0.email), b = organizers.contains($1.email)
            if a != b { return a }
            let x = $0.displayName.lowercased(), y = $1.displayName.lowercased()
            return x == y ? $0.email < $1.email : x < y
        }
    }
    public func focus(_ personID: UUID?) {
        guard personID != focusedID else { return }
        focusObservation?.cancel(); focusObservation = nil
        focusedID = personID; focusedCards = []
        if let personID { observeFocus(personID) }
    }
    public func apply(_ edit: PersonEdit, to personID: UUID) throws {
        var changes = PersonChanges()
        var originalName: String?
        var limit = PersonFieldLimit.text
        do {
            switch edit {
            case .name(let value, let original):
                changes.name = value ?? ""
                originalName = original
            case .label(let value): changes.label = value.map(PersonLabelChange.id) ?? PersonLabelChange.none
            case .role(let value): changes.role = value ?? ""
            case .company(let value): changes.company = value; limit = CompanyFieldLimit.name
            case .about(let value): changes.about = value ?? ""; limit = PersonFieldLimit.about
            case .photo(let data): changes.photo = try data.map { .set(try PersonPhoto.jpeg($0)) } ?? .remove
            }
            try database.updatePerson(personID, changes, originalName: originalName)
        }
        // PersonError messages are written for agents (Russian, field names); the owner reads English.
        catch PersonError.notFound { throw PeopleStoreError.personNotFound }
        catch PersonError.photo { throw PeopleStoreError.rejected("This file can't be used as a photo. Choose a JPEG, PNG, HEIC, GIF or WebP image.") }
        catch PersonError.invalid { throw PeopleStoreError.rejected("Not saved: use one line of at most \(limit) characters.") }
        catch let error as CompanyError {
            switch error {
            case .notFound: throw PeopleStoreError.rejected("This company no longer exists.")
            case .labelNotFound: throw PeopleStoreError.rejected("This label no longer exists.")
            default: throw PeopleStoreError.rejected("Not saved: use one line of at most \(limit) characters.")
            }
        }
    }

    // MARK: Observation

    public func retryObservation() {
        observationError = nil
        startObservation()
        if let focusedID { observeFocus(focusedID) }
    }
    private func startObservation() {
        // Cards only: counting meetings resolves every card, which on each database
        // write cost ~0.5 s per 130 meetings before dates were parsed once.
        peopleObservation = ObservedRegion.observation(ObservedRegion.people) { try AppDatabase.allPeople(in: $0) }.removeDuplicates()
            .start(in: database.writer, scheduling: .immediate, onError: { [weak self] in self?.failed($0) }) { [weak self] list in
                self?.receive(list)
            }
        if countsObservation != nil { countsObservation = nil; observeCounts() }
        participantsObservation = database.observeMeetingParticipants(onError: { [weak self] in self?.failed($0) }) { [weak self] map in
            self?.cardParticipants = map
            self?.onChange?()
        }
    }
    private func observeFocus(_ id: UUID) {
        let context = context
        focusObservation = database.observePersonMeetings(id, now: now, disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch,
                                                          timeZone: context.timeZone, onError: { [weak self] in self?.failed($0) }) { [weak self] cards in
            guard let self, self.focusedID == id else { return }
            self.focusedCards = cards
            self.onChange?()
        }
    }
    /// Starts the counts observation on first read (the People list) until `releaseCounts`.
    /// With counts already known (`N7`: read once off the main thread after launch, or kept
    /// from the last visit) the list shows them at once and the observation starts off the
    /// main thread. Without them the first value arrives synchronously, without `onChange`,
    /// so a read inside a view body does not publish during the update.
    private func observeCounts() {
        guard countsObservation == nil else { return }
        let context = context, now = now
        countsPrefetch?.cancel(); countsPrefetch = nil
        countsStarting = true
        countsObservation = database.observePeople(now: now, disabledIDs: context.disabledIDs, firstLaunch: context.firstLaunch,
                                                   timeZone: context.timeZone, firstValueOffMain: !counts.isEmpty,
                                                   onError: { [weak self] in self?.failed($0) }) { [weak self] list in
            guard let self else { return }
            let next = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            guard next != self.counts else { return }
            self.counts = next
            if !self.countsStarting { self.onChange?() }
        }
        countsStarting = false
    }
    private var countsStarting = false
    private var countsPrefetch: Task<Void, Never>?
    /// One read of the counts off the main thread, so the first People open does not count on it.
    private func prefetchCounts() {
        let database = database, context = context, now = now
        countsPrefetch?.cancel()
        countsPrefetch = Task { [weak self] in
            let list = try? await database.writer.read { db in
                try AppDatabase.peopleSummaries(in: db, now: now(), disabledIDs: context.disabledIDs,
                                                 firstLaunch: context.firstLaunch, timeZone: context.timeZone)
            }
            guard !Task.isCancelled, let self, let list, self.countsObservation == nil, self.context == context else { return }
            self.counts = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            self.countsPrefetch = nil
        }
    }
    /// The People list closed: stop recounting on every write. The last counts stay for the
    /// next visit, which refreshes them off the main thread.
    public func releaseCounts() { countsObservation = nil }
    var observesCounts: Bool { countsObservation != nil }
    var knownCounts: Int { counts.count }
    private func receive(_ list: [PersonRecord]) {
        observationError = nil
        records = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        byEmail = Dictionary(list.map { ($0.email, $0.id) }, uniquingKeysWith: { first, _ in first })
        byName = PeopleLookup.byName(list.map { ($0.id, $0.name) })
        var missing: [UUID: String] = [:]
        for record in list {
            if !record.hasPhoto { photos[record.id] = nil; continue }
            if photos[record.id]?.stamp != record.updatedAt { missing[record.id] = record.updatedAt }
        }
        for id in photos.keys where records[id] == nil { photos[id] = nil }
        onChange?()
        if !missing.isEmpty { loadPhotos(missing) }
    }
    /// New or changed photos in one background read (`WHERE personID IN (...)`), not one
    /// main-thread read per person; avatars show initials until it lands.
    private func loadPhotos(_ stamps: [UUID: String]) {
        let database = database, ids = Array(stamps.keys)
        Task { [weak self] in
            guard let images = try? await database.writer.read({ try AppDatabase.personPhotos(ids, in: $0) }), let self else { return }
            var changed = false
            for (id, image) in images where self.records[id]?.updatedAt == stamps[id] {
                self.photos[id] = (stamps[id]!, image); changed = true
            }
            if changed { self.onChange?() }
        }
    }
    private func failed(_ error: Error) {
        observationError = error.localizedDescription
        onChange?()
    }
    private func person(from record: PersonRecord) -> Person { Person(record: record, photo: photos[record.id]?.data) }
    private func upcomingMeetings(_ id: UUID) -> [PersonMeeting] {
        guard let email = records[id]?.email else { return [] }
        let current = now()
        var seen = Set<UUID>()
        return upcoming.filter { event in
            event.isMeeting && !context.disabledIDs.contains(event.calendarID) && event.start > current && event.participants.contains { $0.email == email && !$0.declined } && seen.insert(event.meetingID).inserted
        }.map(PersonMeeting.init(event:))
    }
}
