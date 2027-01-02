import Foundation
import GRDB

// Since People data layer. A person is a row in
// `people`, keyed by a normalized email that never changes; `meetingPeople`
// links calendar meetings to people. The app and the agent socket write through
// the same functions here, so the last saved edit wins for every field.

/// Email rules shared by EventKit conversion, reconcile and agent writes.
public enum PersonEmail {
    /// Reserved keys keep a stable UUIDv5 without inventing a contact address.
    static let speakerSuffix = "@voice.invalid"
    static func visible(_ email: String) -> String? {
        email.lowercased().hasSuffix(speakerSuffix) ? nil : email
    }

    /// Google calendar addresses are never people: rooms and resources
    /// (`resource.`), groups (`group.`) and the `unknownorganizer@` placeholder.
    static let nonPersonDomains = ["calendar.google.com"]

    /// Trimmed, lowercase, without `mailto:` and its `?parameters`; percent escapes decoded.
    public static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("mailto:") { value = String(value.dropFirst(7)) }
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        value = value.removingPercentEncoding ?? value
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    /// One `@` with a local part and a dotted domain, no whitespace.
    public static func isValid(_ email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
              email.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, email.count <= 320 else { return false }
        return true
    }
    /// Valid and not a room, resource or group address.
    public static func isPerson(_ email: String) -> Bool {
        guard isValid(email), let domain = email.split(separator: "@").last.map(String.init) else { return false }
        return !nonPersonDomains.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }
    /// A real calendar name or "": empty, an address, or the email itself is no name.
    public static func calendarName(_ raw: String, email: String) -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("@"), name.lowercased() != email.lowercased(),
              name.rangeOfCharacter(from: .newlines) == nil else { return "" }
        return String(name.prefix(PersonFieldLimit.text))
    }
}

enum PersonFieldLimit {
    static let text = 200
    static let about = 500
}

public struct PersonRecord: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let email: String
    /// "" until the calendar, the owner or an agent fills it.
    public let name: String
    public let role: String
    /// The linked company (`companies`); nil without one.
    public let companyID: UUID?
    /// The owner or an agent chose or removed the company: automatic linking leaves it.
    public let companyManual: Bool
    /// The person's label (`labels`); nil without one.
    public let labelID: UUID?
    /// The "who is this" line.
    public let about: String
    public let hasPhoto: Bool
    public let createdAt: String
    public let updatedAt: String
    var contactEmail: String? { PersonEmail.visible(email) }
    public var displayName: String { name.isEmpty ? (contactEmail ?? "Unnamed person") : name }
}

/// A person with the shared meeting count (see `PersonMeetings`).
public struct PersonSummary: Equatable, Sendable, Identifiable {
    public let person: PersonRecord
    public let meetingsCount: Int
    /// `start` of the earliest and latest counted card; nil without meetings.
    public let firstMeetingAt: String?
    public let lastMeetingAt: String?
    public var id: UUID { person.id }
}

/// One invitee of a meeting. Stored meetings always carry `person`; a live
/// calendar participant whose person row does not exist yet has only email/name.
public struct MeetingParticipant: Equatable, Sendable, Identifiable {
    public let person: PersonRecord?
    public let email: String
    /// The person's name, else the calendar name, else "".
    public let name: String
    public let declined: Bool
    public let organizer: Bool
    public var id: String { email }
    public var displayName: String { name.isEmpty ? (PersonEmail.visible(email) ?? "Unnamed person") : name }
}

/// Card fields to change; nil leaves a field unchanged, "" clears it.
public struct PersonChanges: Equatable, Sendable {
    public var name: String?
    public var label: PersonLabelChange?
    public var role: String?
    /// Any company change is manual: automatic linking leaves the person afterwards.
    public var company: PersonCompanyChange?
    public var about: String?
    public var photo: PersonPhotoChange?
    /// The explicit space; `.none` lets Since derive it from the latest cards again.
    public var space: PersonSpaceChange?
    public init(name: String? = nil, label: PersonLabelChange? = nil, role: String? = nil, company: PersonCompanyChange? = nil,
                about: String? = nil, photo: PersonPhotoChange? = nil, space: PersonSpaceChange? = nil) {
        self.name = name; self.label = label; self.role = role; self.company = company; self.about = about; self.photo = photo
        self.space = space
    }
    var isEmpty: Bool { name == nil && label == nil && role == nil && company == nil && about == nil && photo == nil && space == nil }
}

public enum PersonPhotoChange: Equatable, Sendable {
    /// JPEG from `PersonPhoto.jpeg` or `PersonPhoto.load`.
    case set(Data)
    case remove
}

public enum PersonError: LocalizedError, Equatable {
    case notFound
    case hasMeetings(Int)
    case invalid(String)
    case ambiguous([PersonRecord])
    case photo(String)
    public var code: String {
        switch self {
        case .notFound: return "person_not_found"
        case .hasMeetings: return "has_meetings"
        case .invalid: return "invalid_request"
        case .ambiguous: return "ambiguous"
        case .photo: return "invalid_photo"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: return "Person not found. Find them with list_people and pass an id or email."
        case .hasMeetings(let count): return "This person has \(count) meeting(s): only a person without meetings can be deleted."
        case .invalid(let message): return message
        case .ambiguous(let people):
            return "\(people.count) people have this name. Pass one of these ids or emails: " + people.map {
                $0.id.uuidString + ($0.contactEmail.map { ", " + $0 } ?? "")
            }.joined(separator: "; ")
        case .photo(let message): return "Photo not accepted: \(message)"
        }
    }
}

/// The shared counting unit: feed cards whose calendar meeting lists the
/// person without `declined`. The People list, the person page, `list_people`,
/// `get_person` and `list_meetings(person)` all count through this function.
public enum PersonMeetings {
    /// Cards in feed order (newest first). The app passes its disabled calendars
    /// and first launch like the Meetings feed; the helper keeps the defaults.
    public static func cards(meetingIDs: Set<UUID>, in cards: [MeetingCard], now: Date,
                             disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                             timeZone: TimeZone = .current) -> [MeetingCard] {
        MeetingRules.feed(cards: cards.filter { card in card.meeting.map { meetingIDs.contains($0.id) } ?? false },
                          disabledIDs: disabledIDs, firstLaunch: firstLaunch, now: now, timeZone: timeZone)
    }
}

/// The Meetings feed settings every count follows: disabled calendars and
/// the first launch. The app passes its own; the helper reads the app's defaults,
/// so `list_people`, `get_person` and `list_meetings(person)` match the People screen.
public struct PersonFeedSettings: Equatable, Sendable {
    public var disabledIDs: Set<String>
    public var firstLaunch: Date?
    public init(disabledIDs: Set<String> = [], firstLaunch: Date? = nil) {
        self.disabledIDs = disabledIDs; self.firstLaunch = firstLaunch
    }
    /// The keys `CalendarModel` and `AppModel` write.
    public init(defaults: UserDefaults) {
        self.init(disabledIDs: Set(defaults.stringArray(forKey: CalendarPreferences.disabledIDsKey) ?? []),
                  firstLaunch: defaults.object(forKey: DefaultsFeedPreferences.firstLaunchKey) as? Date)
    }
}

extension AppDatabase {
    /// Separate UUIDv5 namespace: a person id is a pure function of the normalized email.
    public static let personNamespace = UUID(uuidString: "D8B5AF61-8AAF-5044-99B8-139E265C6FB9")!
    public static func personID(for email: String) -> UUID { uuidV5(namespace: personNamespace, name: PersonEmail.normalize(email)) }

    // MARK: Reads (app and helper)

    public func person(_ id: UUID) throws -> PersonRecord? {
        try writer.read { try Self.person(id, in: $0) }
    }
    public func person(email: String) throws -> PersonRecord? {
        try writer.read { try Self.person(Self.personID(for: email), in: $0) }
    }
    /// Every person with meetingsCount and first/last meeting, ordered by name or email.
    public func people(now: Date = Date(), disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                       timeZone: TimeZone = .current) throws -> [PersonSummary] {
        try writer.read { try Self.peopleSummaries(in: $0, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone) }
    }
    /// The person's counted cards, newest first (the person page feed).
    public func personMeetings(_ id: UUID, now: Date = Date(), disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                               timeZone: TimeZone = .current) throws -> [MeetingCard] {
        try writer.read { try Self.personCards(id, in: $0, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone) }
    }
    /// Invitees of one card (recording id or calendar id), organizer first.
    public func meetingParticipants(forCard id: UUID) throws -> [MeetingParticipant] {
        try writer.read { try Self.participants(forCards: [id], in: $0)[id] ?? [] }
    }
    /// 256 px JPEG or nil.
    public func personPhoto(_ id: UUID) throws -> Data? {
        try writer.read { try Data.fetchOne($0, sql: "SELECT image FROM personPhotos WHERE personID = ?", arguments: [id.uuidString]) }
    }

    // MARK: Observation (app)

    /// The People list; follows people, photos, links and meetings.
    @MainActor public func observePeople(now: @escaping @Sendable () -> Date = { Date() }, disabledIDs: Set<String> = [],
                                         firstLaunch: Date? = nil, timeZone: TimeZone = .current, firstValueOffMain: Bool = false,
                                         onError: @escaping @MainActor @Sendable (Error) -> Void,
                                         onChange: @escaping @MainActor @Sendable ([PersonSummary]) -> Void) -> AnyDatabaseCancellable {
        let observation = ObservedRegion.observation(ObservedRegion.peopleCounts) { db in
            try Self.peopleSummaries(in: db, now: now(), disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        }.removeDuplicates()
        return firstValueOffMain
            ? observation.start(in: writer, scheduling: .mainActor, onError: onError, onChange: onChange)
            : observation.start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// One person; nil once deleted.
    @MainActor public func observePerson(_ id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                         onChange: @escaping @MainActor @Sendable (PersonRecord?) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.person(id, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// The person page feed: counted cards, newest first.
    @MainActor public func observePersonMeetings(_ id: UUID, now: @escaping @Sendable () -> Date = { Date() },
                                                 disabledIDs: Set<String> = [], firstLaunch: Date? = nil, timeZone: TimeZone = .current,
                                                 onError: @escaping @MainActor @Sendable (Error) -> Void,
                                                 onChange: @escaping @MainActor @Sendable ([MeetingCard]) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.peopleCounts) { db in
            try Self.personCards(id, in: db, now: now(), disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        }.removeDuplicates().start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// Participants of every stored meeting, keyed by card id (recording cards
    /// use their linked meeting's people). For feed avatars.
    @MainActor public func observeMeetingParticipants(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                                      onChange: @escaping @MainActor @Sendable ([UUID: [MeetingParticipant]]) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.participants) { db in try Self.allCardParticipants(in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    @MainActor public func observePersonPhoto(_ id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                              onChange: @escaping @MainActor @Sendable (Data?) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in
            try Data.fetchOne(db, sql: "SELECT image FROM personPhotos WHERE personID = ?", arguments: [id.uuidString])
        }.removeDuplicates().start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }

    // MARK: Writes (app and socket; the helper opens the database read-only)

    func createSpeaker(named name: String) throws -> PersonRecord {
        let key = UUID().uuidString + PersonEmail.speakerSuffix
        return try savePerson(email: key, PersonChanges(name: name)).person
    }

    /// Creates the person for `email`, or changes the existing one (`created: false`).
    /// The owner's addresses, rooms and groups are never people.
    @discardableResult
    public func savePerson(
        email: String,
        _ changes: PersonChanges = PersonChanges(),
        originalName: String? = nil,
        at date: Date = Date()
    ) throws -> (person: PersonRecord, created: Bool) {
        let email = PersonEmail.normalize(email)
        guard PersonEmail.isValid(email) else { throw PersonError.invalid("Pass the person's email, like name@example.com.") }
        guard PersonEmail.isPerson(email) else { throw PersonError.invalid("This address is a room, resource or group, not a person.") }
        let values = try Self.validated(changes)
        let (result, syncDirty) = try writer.write { db -> ((person: PersonRecord, created: Bool), Bool) in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard try !Self.ownerEmails(in: db).contains(email) else {
                throw PersonError.invalid("This is the owner's address: the owner is not a person card.")
            }
            let id = Self.personID(for: email)
            let existingPerson = try Self.person(id, in: db)
            let created = existingPerson == nil
            let isForeignCard: Bool
            if trackSync && !created {
                let previousAccountHash: String = try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.person, id.uuidString]
                ) ?? ""
                let scopeAccount = try ItemSyncStore.resolveActiveOrLastItemSyncAccount(in: db)
                isForeignCard = !ItemSyncStore.itemBelongsToActiveAccount(previousAccountHash, activeAccount: scopeAccount)
            } else {
                isForeignCard = false
            }
            if created {
                let stamp = Self.timestamp(date)
                try db.execute(sql: "INSERT INTO people(id, email, createdAt, updatedAt) VALUES (?, ?, ?, ?)",
                               arguments: [id.uuidString, email, stamp, stamp])
                if trackSync {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: id.uuidString, fields: ["email", "createdAt"], at: date, in: db)
                }
            }
            let applied = try Self.apply(
                values,
                changes,
                originalName: originalName,
                isForeignCard: isForeignCard,
                to: id,
                at: date,
                recordStamps: trackSync,
                in: db
            )
            if !created && !applied.touched && isForeignCard {
                return ((existingPerson!, false), false)
            }
            if applied.manualNameEdit || created {
                let savedName = try Self.person(id, in: db)!.name
                try Self.reconcilePreservedPeopleNames([(id.uuidString, .manual(newName: savedName))], in: db)
            }
            let dirty = applied.manualNameEdit ? try Self.markOwnSyncMeetingsDirty(forPerson: id, at: syncClock(), includeReceived: true, in: db) : false
            if created {
                let newCompanyID = trackSync ? try String.fetchOne(db.cachedStatement(sql: "SELECT companyID FROM people WHERE id = ?"), arguments: [id.uuidString]) : nil
                try Self.linkCompanies(
                    in: db,
                    at: date,
                    syncTracking: trackSync,
                    createMissingAutoCompanies: .emails([email]),
                    scope: ItemSyncStore.CompanyReconcileScope(
                        domains: ItemSyncStore.syncWorkDomain(email: email).map { [$0] } ?? [],
                        companyIDs: newCompanyID.map { [$0] } ?? [],
                        personIDs: [id.uuidString]
                    ),
                    foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                        directPersonIDs: [id.uuidString],
                        allowReadOnlyForeignCompanyFallback: true
                    )
                )
            } else if trackSync || changes.company != nil {
                let newCompanyID = trackSync ? try String.fetchOne(db.cachedStatement(sql: "SELECT companyID FROM people WHERE id = ?"), arguments: [id.uuidString]) : nil
                let isUnchangedManualLink = existingPerson?.companyManual == true && changes.company == nil
                try Self.linkCompanies(
                    in: db,
                    at: date,
                    syncTracking: trackSync,
                    createMissingAutoCompanies: .none,
                    scope: ItemSyncStore.CompanyReconcileScope(
                        domains: isUnchangedManualLink ? [] : (ItemSyncStore.syncWorkDomain(email: email).map { [$0] } ?? []),
                        companyIDs: Set([existingPerson?.companyID?.uuidString, newCompanyID].compactMap { $0 }),
                        personIDs: [id.uuidString]
                    ),
                    foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                        directPersonIDs: [id.uuidString],
                        orphanCleanupCompanyIDs: isUnchangedManualLink ? [] : (existingPerson?.companyID.map { [$0.uuidString] } ?? [])
                    )
                )
            }
            return ((try Self.person(id, in: db)!, created), dirty)
        }
        if syncDirty { notifySyncDirty() }
        return result
    }
    /// Partial UPDATE by id; email never changes. An empty change is a no-op read.
    @discardableResult
    public func updatePerson(
        _ id: UUID,
        _ changes: PersonChanges,
        originalName: String? = nil,
        at date: Date = Date()
    ) throws -> PersonRecord {
        let values = try Self.validated(changes)
        let (person, syncDirty) = try writer.write { db -> (PersonRecord, Bool) in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let existingPerson = try Self.person(id, in: db) else { throw PersonError.notFound }
            let isForeignCard: Bool
            if trackSync {
                let previousAccountHash: String = try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.person, id.uuidString]
                ) ?? ""
                let scopeAccount = try ItemSyncStore.resolveActiveOrLastItemSyncAccount(in: db)
                isForeignCard = !ItemSyncStore.itemBelongsToActiveAccount(previousAccountHash, activeAccount: scopeAccount)
            } else {
                isForeignCard = false
            }
            let applied = try Self.apply(
                values,
                changes,
                originalName: originalName,
                isForeignCard: isForeignCard,
                to: id,
                at: date,
                recordStamps: trackSync,
                in: db
            )
            if !applied.touched && isForeignCard {
                return (existingPerson, false)
            }
            if applied.manualNameEdit {
                let updatedName = try Self.person(id, in: db)!.name
                try Self.reconcilePreservedPeopleNames([(id.uuidString, .manual(newName: updatedName))], in: db)
            }
            let dirty = applied.manualNameEdit ? try Self.markOwnSyncMeetingsDirty(forPerson: id, at: syncClock(), includeReceived: true, in: db) : false
            let newCompanyID = trackSync ? try String.fetchOne(db.cachedStatement(sql: "SELECT companyID FROM people WHERE id = ?"), arguments: [id.uuidString]) : nil
            let isUnchangedManualLink = existingPerson.companyManual && changes.company == nil
            try Self.linkCompanies(
                in: db,
                at: date,
                syncTracking: trackSync,
                createMissingAutoCompanies: .none,
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: isUnchangedManualLink ? [] : (ItemSyncStore.syncWorkDomain(email: existingPerson.email).map { [$0] } ?? []),
                    companyIDs: Set([existingPerson.companyID?.uuidString, newCompanyID].compactMap { $0 }),
                    personIDs: [id.uuidString]
                ),
                foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                    directPersonIDs: [id.uuidString],
                    orphanCleanupCompanyIDs: isUnchangedManualLink ? [] : (existingPerson.companyID.map { [$0.uuidString] } ?? [])
                )
            )
            return (try Self.person(id, in: db)!, dirty)
        }
        if syncDirty { notifySyncDirty() }
        return person
    }
    /// Sets (JPEG from `PersonPhoto`) or removes (nil) the photo.
    public func setPersonPhoto(_ id: UUID, jpeg: Data?, at date: Date = Date()) throws {
        try updatePerson(id, PersonChanges(photo: jpeg.map(PersonPhotoChange.set) ?? .remove), at: date)
    }
    /// Only a person without meetings can be deleted (`has_meetings` otherwise).
    public func deletePerson(_ id: UUID) throws {
        let syncDirty = try writer.write { db -> Bool in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let existingPerson = try Self.person(id, in: db) else { throw PersonError.notFound }
            let links = try Int.fetchOne(db, sql: "SELECT count(*) FROM meetingPeople WHERE personID = ?", arguments: [id.uuidString]) ?? 0
            guard links == 0 else { throw PersonError.hasMeetings(links) }
            let dirty = try Self.erasePerson(id, at: syncClock(), isManual: true, in: db)
            if trackSync {
                try ItemSyncStore.saveDeferredManualCompanyID(nil, for: id.uuidString, in: db)
            }
            try Self.linkCompanies(
                in: db,
                syncTracking: trackSync,
                createMissingAutoCompanies: .none,
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: ItemSyncStore.syncWorkDomain(email: existingPerson.email).map { [$0] } ?? [],
                    companyIDs: existingPerson.companyID.map { [$0.uuidString] } ?? []
                ),
                foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                    orphanCleanupCompanyIDs: existingPerson.companyID.map { [$0.uuidString] } ?? []
                )
            )
            return dirty
        }
        if syncDirty { notifySyncDirty() }
    }

    // MARK: Calendar side (reconcile and every meeting store)

    /// Rebuilds one meeting's links from its calendar invitees. People are
    /// created on demand; the calendar name only fills an empty name. Only an
    /// event that lists at least one person rebuilds: a stored meeting outside
    /// the read window, or an event without guests, keeps its links.
    @discardableResult
    static func storeMeetingPeople(_ meetingID: UUID, _ participants: [CalendarParticipant], at date: Date = Date(),
                                   owner known: Set<String>? = nil, syncTracking: Bool? = nil, in db: Database) throws -> Bool {
        let owner = try known ?? ownerEmails(in: db)
        var syncDirty = false
        var insertedEmails: Set<String> = []
        var desired: [String: (declined: Bool, organizer: Bool)] = [:]
        var calendarNameChanges: [(personID: String, source: PersonNameChangeSource)] = []
        for participant in participants where PersonEmail.isPerson(participant.email) && !owner.contains(participant.email) {
            let ensured = try ensurePerson(participant, at: date, nameChanges: &calendarNameChanges, in: db)
            if ensured.syncDirty { syncDirty = true }
            if ensured.inserted { insertedEmails.insert(participant.email) }
            let key = personID(for: participant.email).uuidString
            let old = desired[key]
            desired[key] = (participant.declined && (old?.declined ?? true), participant.organizer || (old?.organizer ?? false))
        }
        if !calendarNameChanges.isEmpty {
            try reconcilePreservedPeopleNames(calendarNameChanges, in: db)
        }
        // A list without a single person (only the owner, rooms or groups, or a
        // copy EventKit returned without guests) is no list: keep the links.
        guard !desired.isEmpty else { return syncDirty }
        // People this store created get their company automatically.
        if !insertedEmails.isEmpty {
            let trackSync = try syncTracking ?? hasSyncItemsTriggers(in: db)
            try linkCompanies(
                in: db,
                at: date,
                syncTracking: trackSync,
                userInitiated: false,
                createMissingAutoCompanies: trackSync ? .emails(insertedEmails) : .allUnlinked,
                scope: trackSync
                    ? ItemSyncStore.CompanyReconcileScope(
                        domains: Set(insertedEmails.compactMap(ItemSyncStore.syncWorkDomain(email:))),
                        personIDs: Set(insertedEmails.map { personID(for: $0).uuidString })
                    )
                    : nil
            )
        }
        var current: [String: (declined: Bool, organizer: Bool)] = [:]
        let currentStmt = try db.cachedStatement(sql: "SELECT personID, declined, organizer FROM meetingPeople WHERE meetingID = ?")
        for row in try Row.fetchAll(currentStmt, arguments: [meetingID.uuidString]) {
            current[row["personID"]] = (row["declined"], row["organizer"])
        }
        var participantsChanged = false
        for key in current.keys where desired[key] == nil {
            try db.cachedStatement(sql: "DELETE FROM meetingPeople WHERE meetingID = ? AND personID = ?")
                .execute(arguments: [meetingID.uuidString, key])
            participantsChanged = true
        }
        for (key, value) in desired where current[key].map({ $0 != value }) ?? true {
            try db.cachedStatement(sql: """
                INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, ?, ?)
                ON CONFLICT(meetingID, personID) DO UPDATE SET declined = excluded.declined, organizer = excluded.organizer
                """).execute(arguments: [meetingID.uuidString, key, value.declined, value.organizer])
            participantsChanged = true
        }
        if participantsChanged {
            if try markOwnSyncMeetingsDirty(forMeeting: meetingID, at: date, in: db) { syncDirty = true }
        }
        return syncDirty
    }
    /// Reconcile: remember the owner's addresses, drop owner rows that carry
    /// nothing, then create people from every event of the window (future too).
    @discardableResult
    static func reconcilePeople(_ events: [CalendarEvent], enabledIDs: Set<String>, at date: Date = Date(), syncTracking: Bool = false, in db: Database) throws -> Bool {
        var syncDirty = false
        var owner = try ownerEmails(in: db)
        let incomingOwners = Set(events.flatMap(\.ownerEmails)).filter(PersonEmail.isValid)
        if !incomingOwners.isSubset(of: owner) {
            let insertOwnerStmt = try db.cachedStatement(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES (?)")
            for email in incomingOwners where !owner.contains(email) {
                try insertOwnerStmt.execute(arguments: [email])
                owner.insert(email)
            }
        }
        var erasedAny = false
        var erasedCompanyIDs: Set<String> = []
        var erasedDomains: Set<String> = []
        for email in owner {
            let id = personID(for: email)
            // An automatic company is no content (the owner's second address may first
            // arrive as a guest); a manual company, label, role, about, photo or explicit space is.
            guard let person = try person(id, in: db) else { continue }
            let hasExplicitSpace = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM personSpaces WHERE personID = ?)",
                arguments: [id.uuidString]
            ) ?? false
            guard isEmptyOwnerPerson(person, hasExplicitSpace: hasExplicitSpace) else { continue }
            if let cid = person.companyID { erasedCompanyIDs.insert(cid.uuidString) }
            if let domain = ItemSyncStore.syncWorkDomain(email: person.email) { erasedDomains.insert(domain) }
            if try erasePerson(id, at: date, isManual: false, in: db) { syncDirty = true }
            erasedAny = true
        }
        var seenEmails: [String: Bool] = [:]
        var insertedEmails: Set<String> = []
        var calendarNameChanges: [(personID: String, source: PersonNameChangeSource)] = []
        for event in events where enabledIDs.contains(event.calendarID) && event.isMeeting {
            for participant in event.participants where PersonEmail.isPerson(participant.email) && !owner.contains(participant.email) {
                // Skip duplicate checks within the same reconcile pass once we've already seen this email with a name (or without one if this copy also has none).
                if let hadName = seenEmails[participant.email], hadName || participant.name.isEmpty {
                    continue
                }
                let ensured = try ensurePerson(participant, at: date, nameChanges: &calendarNameChanges, in: db)
                if ensured.syncDirty { syncDirty = true }
                if ensured.inserted { insertedEmails.insert(participant.email) }
                seenEmails[participant.email] = (seenEmails[participant.email] ?? false) || !participant.name.isEmpty
            }
        }
        if !calendarNameChanges.isEmpty {
            try reconcilePreservedPeopleNames(calendarNameChanges, in: db)
        }
        if !syncTracking || erasedAny || !insertedEmails.isEmpty {
            try linkCompanies(
                in: db,
                at: date,
                syncTracking: syncTracking,
                userInitiated: false,
                createMissingAutoCompanies: syncTracking ? (insertedEmails.isEmpty ? .none : .emails(insertedEmails)) : .allUnlinked,
                scope: syncTracking
                    ? ItemSyncStore.CompanyReconcileScope(
                        domains: erasedDomains.union(insertedEmails.compactMap(ItemSyncStore.syncWorkDomain(email:))),
                        companyIDs: erasedCompanyIDs,
                        personIDs: Set(insertedEmails.map { personID(for: $0).uuidString })
                    )
                    : nil
            )
        }
        return syncDirty
    }
    /// INSERT OR IGNORE; a real calendar name fills only an empty name.
    @discardableResult
    private static func ensurePerson(
        _ participant: CalendarParticipant,
        at date: Date,
        nameChanges: inout [(personID: String, source: PersonNameChangeSource)],
        in db: Database
    ) throws -> (inserted: Bool, syncDirty: Bool) {
        let personUUID = personID(for: participant.email)
        let id = personUUID.uuidString
        let lookupStmt = try db.cachedStatement(sql: "SELECT name FROM people WHERE id = ?")
        if let existingName = try String.fetchOne(lookupStmt, arguments: [id]) {
            if !participant.name.isEmpty && existingName.isEmpty {
                try db.cachedStatement(sql: "UPDATE people SET name = ? WHERE id = ? AND name = ''")
                    .execute(arguments: [participant.name, id])
                if db.changesCount > 0 {
                    nameChanges.append((id, .external(newName: participant.name)))
                    return (false, try markOwnSyncMeetingsDirty(forPerson: personUUID, at: date, includeReceived: false, in: db))
                }
            }
            return (false, false)
        }
        let stamp = timestamp(date)
        try db.cachedStatement(sql: "INSERT OR IGNORE INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)")
            .execute(arguments: [id, participant.email, participant.name, stamp, stamp])
        let inserted = db.changesCount > 0
        if inserted {
            nameChanges.append((id, .external(newName: participant.name)))
        }
        return (inserted, false)
    }
    /// Photos of these people in one read (the feed and People avatars).
    static func personPhotos(_ ids: [UUID], in db: Database) throws -> [UUID: Data] {
        guard !ids.isEmpty else { return [:] }
        let encoded = String(decoding: try JSONEncoder().encode(ids.map(\.uuidString)), as: UTF8.self)
        var result: [UUID: Data] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT personID, image FROM personPhotos WHERE personID IN (SELECT value FROM json_each(?))", arguments: [encoded]) {
            if let id = UUID(uuidString: row["personID"]) { result[id] = row["image"] }
        }
        return result
    }
    static func ownerEmails(in db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT email FROM ownerEmails"))
    }
    @discardableResult
    private static func erasePerson(_ id: UUID, at date: Date = Date(), isManual: Bool, in db: Database) throws -> Bool {
        try reconcilePreservedPeopleNames([(id.uuidString, isManual ? .manualDelete : .externalDelete)], in: db)
        let syncDirty = try markOwnSyncMeetingsDirty(forPerson: id, at: date, includeReceived: isManual, in: db)
        try setMarker(forgetPrefix + id.uuidString, in: db)
        try db.execute(sql: "DELETE FROM meetingPeople WHERE personID = ?", arguments: [id.uuidString])
        try db.execute(sql: "DELETE FROM personPhotos WHERE personID = ?", arguments: [id.uuidString])
        try db.execute(sql: "DELETE FROM personSpaces WHERE personID = ?", arguments: [id.uuidString])
        try db.execute(sql: "DELETE FROM people WHERE id = ?", arguments: [id.uuidString])
        // Promises keep the second side by name (personName stays).
        try db.execute(sql: "UPDATE promises SET personID = NULL WHERE personID = ?", arguments: [id.uuidString])
        return syncDirty
    }

    // MARK: Helpers

    private static let personColumns = """
        p.*, EXISTS(SELECT 1 FROM personPhotos f WHERE f.personID = p.id) AS hasPhoto
        """
    static func person(_ id: UUID, in db: Database) throws -> PersonRecord? {
        try Row.fetchOne(db, sql: "SELECT \(personColumns) FROM people p WHERE p.id = ?", arguments: [id.uuidString]).flatMap(person)
    }
    static func allPeople(in db: Database) throws -> [PersonRecord] {
        try Row.fetchAll(db, sql: "SELECT \(personColumns) FROM people p").compactMap(person)
            .sorted { sortKey($0) == sortKey($1) ? $0.id.uuidString < $1.id.uuidString : sortKey($0) < sortKey($1) }
    }
    /// List order: name (or email when unnamed) without case, then id.
    static func sortKey(_ person: PersonRecord) -> String { person.displayName.lowercased() }
    private static func person(_ row: Row) -> PersonRecord? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return PersonRecord(id: id, email: row["email"], name: row["name"], role: row["role"],
                            companyID: (row["companyID"] as String?).flatMap(UUID.init(uuidString:)), companyManual: row["companyManual"],
                            labelID: (row["labelID"] as String?).flatMap(UUID.init(uuidString:)), about: row["about"], hasPhoto: row["hasPhoto"],
                            createdAt: row["createdAt"], updatedAt: row["updatedAt"])
    }
    /// person id -> meeting ids the person did not decline.
    static func attendedMeetings(in db: Database, person: UUID? = nil) throws -> [UUID: Set<UUID>] {
        var result: [UUID: Set<UUID>] = [:]
        let filter = person == nil ? "" : " AND personID = ?"
        let arguments = person.map { StatementArguments([$0.uuidString]) } ?? StatementArguments()
        for row in try Row.fetchAll(db, sql: "SELECT personID, meetingID FROM meetingPeople WHERE declined = 0\(filter)", arguments: arguments) {
            guard let personID = UUID(uuidString: row["personID"]), let meetingID = UUID(uuidString: row["meetingID"]) else { continue }
            result[personID, default: []].insert(meetingID)
        }
        return result
    }
    static func personCards(_ id: UUID, in db: Database, now: Date, disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                            timeZone: TimeZone = .current) throws -> [MeetingCard] {
        try peopleCards([id], in: db, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
    }
    /// Counted cards where any of these people did not decline, each card once (a person or a company).
    static func peopleCards(_ ids: Set<UUID>, in db: Database, now: Date, disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                            timeZone: TimeZone = .current) throws -> [MeetingCard] {
        guard !ids.isEmpty else { return [] }
        let meetings: Set<UUID> = ids.count == 1
            ? try attendedMeetings(in: db, person: ids.first!)[ids.first!] ?? []
            : Set(try attendedMeetings(in: db).filter { ids.contains($0.key) }.values.flatMap { $0 })
        guard !meetings.isEmpty else { return [] }
        return PersonMeetings.cards(meetingIDs: meetings, in: MeetingCardResolver(snapshot: try fetchMeetingSnapshot(db, meetings: meetings)).cards, now: now,
                                    disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
    }
    static func peopleSummaries(in db: Database, now: Date, disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                                timeZone: TimeZone = .current) throws -> [PersonSummary] {
        try PeopleCounting(in: db, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone).summaries
    }
    /// Card id -> participants. A recording card shows its linked meeting's people.
    static func participants(forCards ids: [UUID], in db: Database) throws -> [UUID: [MeetingParticipant]] {
        guard !ids.isEmpty else { return [:] }
        var meetingOf: [UUID: UUID] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT noteID, meetingID FROM noteMeetings WHERE noteID IN (\(placeholders))",
                                        arguments: StatementArguments(batch.map(\.uuidString))) {
                if let note = UUID(uuidString: row["noteID"]), let meeting = UUID(uuidString: row["meetingID"]) { meetingOf[note] = meeting }
            }
        }
        let byMeeting = try meetingParticipants(Array(Set(ids.map { meetingOf[$0] ?? $0 })), in: db)
        var result: [UUID: [MeetingParticipant]] = [:]
        for id in ids { if let list = byMeeting[meetingOf[id] ?? id] { result[id] = list } }
        return result
    }
    static func allCardParticipants(in db: Database) throws -> [UUID: [MeetingParticipant]] {
        let byMeeting = try meetingParticipants(nil, in: db)
        var result = byMeeting
        for row in try Row.fetchAll(db, sql: "SELECT noteID, meetingID FROM noteMeetings") {
            if let note = UUID(uuidString: row["noteID"]), let meeting = UUID(uuidString: row["meetingID"]), let list = byMeeting[meeting] {
                result[note] = list
            }
        }
        return result
    }
    /// meeting id -> participants, organizer first, then by name or email.
    private static func meetingParticipants(_ meetingIDs: [UUID]?, in db: Database) throws -> [UUID: [MeetingParticipant]] {
        var result: [UUID: [MeetingParticipant]] = [:]
        func load(_ filter: String, _ arguments: StatementArguments) throws {
            for row in try Row.fetchAll(db, sql: """
                SELECT m.meetingID, m.declined, m.organizer, \(personColumns) FROM meetingPeople m
                JOIN people p ON p.id = m.personID\(filter)
                """, arguments: arguments) {
                guard let meeting = UUID(uuidString: row["meetingID"]), let person = person(row) else { continue }
                result[meeting, default: []].append(MeetingParticipant(person: person, email: person.email, name: person.name,
                                                                      declined: row["declined"], organizer: row["organizer"]))
            }
        }
        if let meetingIDs {
            for start in stride(from: 0, to: meetingIDs.count, by: 500) {
                let batch = meetingIDs[start..<min(start + 500, meetingIDs.count)]
                try load(" WHERE m.meetingID IN (\(Array(repeating: "?", count: batch.count).joined(separator: ",")))",
                         StatementArguments(batch.map(\.uuidString)))
            }
        } else { try load("", StatementArguments()) }
        return result.mapValues(sortedParticipants)
    }
    /// A live event's invitees, matched to existing people (upcoming rows).
    static func liveParticipants(_ participants: [CalendarParticipant], in db: Database) throws -> [MeetingParticipant] {
        let owner = try ownerEmails(in: db)
        var seen = Set<String>()
        return sortedParticipants(try participants.compactMap { participant in
            guard PersonEmail.isPerson(participant.email), !owner.contains(participant.email), seen.insert(participant.email).inserted else { return nil }
            let person = try person(personID(for: participant.email), in: db)
            return MeetingParticipant(person: person, email: participant.email,
                                      name: person.map { $0.name.isEmpty ? participant.name : $0.name } ?? participant.name,
                                      declined: participant.declined, organizer: participant.organizer)
        })
    }
    private static func sortedParticipants(_ list: [MeetingParticipant]) -> [MeetingParticipant] {
        list.sorted {
            if $0.organizer != $1.organizer { return $0.organizer }
            let a = $0.displayName.lowercased(), b = $1.displayName.lowercased()
            return a == b ? $0.email < $1.email : a < b
        }
    }
    /// Validated text column values; photo, label and company are applied separately.
    private static func validated(_ changes: PersonChanges) throws -> [(String, String)] {
        func text(_ value: String?, _ field: String, limit: Int) throws -> (String, String)? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.rangeOfCharacter(from: .newlines) == nil, trimmed.count <= limit else {
                throw PersonError.invalid("\(field) must be one line of at most \(limit) characters.")
            }
            try AgentInput.check(trimmed, field: field, multiline: false)
            return (field, trimmed)
        }
        return try [text(changes.name, "name", limit: PersonFieldLimit.text),
                    text(changes.role, "role", limit: PersonFieldLimit.text),
                    text(changes.about, "about", limit: PersonFieldLimit.about)].compactMap { $0 }
    }
    /// Writes only differing columns and stamps updatedAt when anything changed.
    /// Reports whether anything changed (`touched`) and whether this call represents an explicit
    /// manual name edit (`manualNameEdit`):
    /// - if `originalName` is given (editor opened with that name), `submittedName != originalName`;
    /// - if `originalName` is nil (direct API/agent call), any change to `name`, or a same-name save
    ///   confirming a name currently written by an external source (never for an unmodified foreign-account card).
    @discardableResult
    private static func apply(
        _ values: [(String, String)],
        _ changes: PersonChanges,
        originalName: String? = nil,
        isForeignCard: Bool = false,
        to id: UUID,
        at date: Date,
        recordStamps: Bool,
        in db: Database
    ) throws -> (touched: Bool, manualNameEdit: Bool) {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM people WHERE id = ?", arguments: [id.uuidString]) else { throw PersonError.notFound }
        let submittedName = values.first(where: { $0.0 == "name" })?.1
        let manualNameEdit: Bool
        if let submittedName {
            if let originalName {
                manualNameEdit = submittedName != originalName.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                manualNameEdit = true
            }
        } else {
            manualNameEdit = false
        }
        if PersonEmail.visible(row["email"]) == nil {
            let effectiveName = manualNameEdit ? (submittedName ?? "") : (row["name"] as String)
            if effectiveName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw PersonError.invalid("Enter a name for this person.")
            }
        }
        var changed: [(String, DatabaseValueConvertible?)] = values.filter { column, value in
            if column == "name", !manualNameEdit { return false }
            return (row[column] as String) != value
        }.map { ($0.0, $0.1) }
        if let label = changes.label {
            let value = try resolveLabel(label, in: db)
            if (row["labelID"] as String?) != value { changed.append(("labelID", value)) }
        }
        var manualCompanyConfirmed = false
        var clearedDeferredCompany = false
        if let company = changes.company {
            let value = try resolveCompany(company, at: date, recordStamps: recordStamps, in: db)
            if recordStamps, try ItemSyncStore.loadDeferredManualCompanyID(for: id.uuidString, in: db) != nil {
                try ItemSyncStore.saveDeferredManualCompanyID(nil, for: id.uuidString, in: db)
                clearedDeferredCompany = true
            }
            if (row["companyID"] as String?) != value { changed.append(("companyID", value)) }
            if !(row["companyManual"] as Bool) {
                changed.append(("companyManual", true))
                manualCompanyConfirmed = true
            } else if clearedDeferredCompany {
                manualCompanyConfirmed = true
            }
        }
        var touched = !changed.isEmpty || clearedDeferredCompany
        var stampedFields: [String] = recordStamps ? changed.map(\.0) : []
        if recordStamps && manualCompanyConfirmed && !stampedFields.contains("companyID") {
            stampedFields.append("companyID")
        }
        let stamp = timestamp(date)
        if let space = changes.space {
            let before = try String.fetchOne(db, sql: "SELECT spaceID FROM personSpaces WHERE personID = ?", arguments: [id.uuidString])
            try writePersonSpace(space, person: id, in: db)
            let after = try String.fetchOne(db, sql: "SELECT spaceID FROM personSpaces WHERE personID = ?", arguments: [id.uuidString])
            if before != after {
                touched = true
                if recordStamps { stampedFields.append("spaceID") }
            }
        }
        switch changes.photo {
        case .set(let data)?:
            let existingPhoto = try Data.fetchOne(db, sql: "SELECT image FROM personPhotos WHERE personID = ?", arguments: [id.uuidString])
            if existingPhoto != data {
                try db.execute(sql: "INSERT INTO personPhotos(personID, image, updatedAt) VALUES (?, ?, ?) ON CONFLICT(personID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt",
                               arguments: [id.uuidString, data, stamp])
                touched = true
                if recordStamps { stampedFields.append("photo") }
            }
        case .remove?:
            try db.execute(sql: "DELETE FROM personPhotos WHERE personID = ?", arguments: [id.uuidString])
            if db.changesCount > 0 {
                touched = true
                if recordStamps { stampedFields.append("photo") }
            }
        case nil: break
        }
        let effectiveManualNameEdit = !isForeignCard && manualNameEdit
        guard touched else { return (false, effectiveManualNameEdit) }
        try db.execute(sql: "UPDATE people SET " + (changed.map { "\($0.0) = ?, " }.joined()) + "updatedAt = ? WHERE id = ?",
                       arguments: StatementArguments(changed.map { $0.1 } + [stamp, id.uuidString]))
        if recordStamps {
            try recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: id.uuidString, fields: stampedFields, at: date, in: db)
        }
        return (true, manualNameEdit)
    }
}
