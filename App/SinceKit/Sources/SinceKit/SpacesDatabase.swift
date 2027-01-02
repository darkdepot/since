import Foundation
import GRDB

// Since Spaces data layer. A space is a row in
// `spaces` with ordered `spaceResources`. A card (recording id, else calendar
// meeting id) is in a space when it has a `cardSpaces` row; a card without one is
// in the Inbox (there is no Inbox table). The row follows the card when a
// recording links to its meeting (`CardTextTable.spaces`). A calendar meeting's
// card without a row gets placed automatically whenever its meeting is stored (`SpacePlacement`). The app and
// the agent socket write through the same functions here.

/// Who wrote a card's space. Ranked owner > agent > rule: a weaker writer never
/// replaces a stronger one (Since's rules never write over an existing row).
public enum SpaceSource: String, Sendable, CaseIterable, Comparable {
    case owner, agent, rule
    var rank: Int { switch self { case .owner: 3; case .agent: 2; case .rule: 1 } }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

/// Who asks to place a card (`assignSpace`).
public enum SpaceActor: Equatable, Sendable {
    case owner
    /// The agent's name goes into a proposal; an assignment records only `agent`.
    case agent(String)
    var source: SpaceSource { if case .owner = self { return .owner }; return .agent }
}

enum SpaceFieldLimit {
    static let name = 60
    static let description = 200
    static let context = 4000
    static let resources = 20
    static let resourceTitle = 200
    static let reason = 200
}

public struct SpaceResource: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let url: String
    /// "" shows the site instead.
    public let title: String
    public let position: Int
}

/// One resource of a full-list write (`resources` replaces the list).
public struct SpaceResourceInput: Equatable, Hashable, Sendable {
    public var url: String
    public var title: String
    public init(url: String, title: String = "") { self.url = url; self.title = title }
}

public struct SpaceRecord: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    /// One line under the name.
    public let description: String
    /// A curated Lucide name, one emoji, or "" (the screen shows its default).
    public let icon: String
    /// A preset (`green`) or `#rrggbb`; only with a Lucide icon, else "".
    public let color: String
    /// Free text for the owner and the agent.
    public let context: String
    public let position: Int
    public let createdAt: String
    public let updatedAt: String
    public let resources: [SpaceResource]
    public var isPersonal: Bool { id == AppDatabase.personalSpaceID }
    /// `.lucide(name, color)` / `.emoji` / nil, as the meeting icon picker reads it.
    public var cardIcon: CardIcon? {
        if icon.isEmpty { return nil }
        if IconCatalog.shared.containsIcon(icon) { return .lucide(icon, color: NoteIconColor(rawValue: color)) }
        return .emoji(icon)
    }
}

/// A card's space row.
public struct CardSpace: Equatable, Hashable, Sendable {
    public let cardID: UUID
    public let spaceID: UUID
    public let source: SpaceSource
    public let updatedAt: String
}

/// An agent's suggestion for an Inbox card; the card stays in the Inbox.
public struct SpaceProposal: Equatable, Hashable, Sendable {
    public let cardID: UUID
    public let spaceID: UUID
    public let reason: String
    public let agent: String
    public let createdAt: String
}

/// A person's space: set explicitly, or derived from their latest cards.
public struct PersonSpace: Equatable, Hashable, Sendable {
    public enum Source: String, Sendable { case explicit, derived }
    public let spaceID: UUID
    public let source: Source
}

/// Space fields to change; nil leaves a field unchanged, "" clears it.
public struct SpaceChanges: Equatable, Sendable {
    public var name: String?
    public var description: String?
    /// Lucide name or one emoji; "" clears. `color` alone recolors the current Lucide icon.
    public var icon: String?
    public var color: String?
    public var context: String?
    /// The value the editor or agent started from. When the stored value has
    /// changed since, the write is refused with `conflict` instead of overwriting it.
    /// nil writes without the check.
    public var contextBase: String?
    public var descriptionBase: String?
    /// Targeted edits applied in order in the write transaction: a concurrent
    /// edit of another resource is never undone by a stale list.
    public var resources: [SpaceResourceChange]
    public init(name: String? = nil, description: String? = nil, icon: String? = nil, color: String? = nil,
                context: String? = nil, resources: [SpaceResourceChange] = [], contextBase: String? = nil, descriptionBase: String? = nil) {
        self.name = name; self.description = description; self.icon = icon; self.color = color
        self.context = context; self.resources = resources; self.contextBase = contextBase; self.descriptionBase = descriptionBase
    }
    public var isEmpty: Bool { name == nil && description == nil && icon == nil && color == nil && context == nil && resources.isEmpty }
}

/// One edit of a space's resources.
public enum SpaceResourceChange: Equatable, Sendable {
    /// Adds the link at the end. An address already in the space keeps its place and
    /// id and only takes the new title, when one is given.
    case add(SpaceResourceInput)
    /// Changes one resource by id; `resource_not_found` once it is gone.
    case update(UUID, SpaceResourceInput)
    /// Removes one resource by id; nothing happens when it is already gone.
    case remove(UUID)
    /// Removes the resource with this address (agents read urls); nothing happens without one.
    case removeURL(String)
}

/// The space a write gives a person (`save_person space`, the person page).
public enum PersonSpaceChange: Equatable, Sendable {
    /// No explicit space: Since derives one from the latest cards again.
    case none
    case id(UUID)
    /// Exact name, case-insensitive.
    case named(String)
    static func parse(_ raw: String) -> Self {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value.lowercased() == "none" { return .none }
        if let id = UUID(uuidString: value) { return .id(id) }
        return .named(value)
    }
}

public enum SpaceError: LocalizedError, Equatable {
    case notFound([String])
    /// The owner chose the card's space: only the owner changes it.
    case locked(SpaceRecord)
    case nameTaken(String)
    case invalid(String)
    /// `field` changed after it was read; nothing was written.
    case conflict(String)
    case resourceNotFound
    public var code: String {
        switch self {
        case .notFound: return "space_not_found"
        case .locked: return "space_locked"
        case .nameTaken: return "space_name_taken"
        case .invalid: return "invalid_request"
        case .conflict: return "conflict"
        case .resourceNotFound: return "resource_not_found"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound(let names):
            return "Space not found. Pass an id or exact name from list_spaces" + (names.isEmpty ? "." : ": " + names.joined(separator: ", ") + ".")
        case .locked(let space):
            return "The owner chose the space “\(space.name)”: agents never change it. Leave the meeting as it is; if you think it belongs elsewhere, tell the owner."
        case .nameTaken(let name): return "A space named “\(name)” already exists: space names are unique."
        case .invalid(let message): return message
        case .conflict(let field):
            return "The space \(field) changed after you read it; nothing was written. Read the space again with get_space, merge, and pass the new value with \(field)Base."
        case .resourceNotFound: return "This resource is no longer in the space. Read the space again with get_space."
        }
    }
}

/// Spaces, card rows, proposals, calendar and person settings in one value: small
/// tables the app observes always (sidebar, feed labels, Inbox, pickers).
public struct SpaceDirectory: Equatable, Sendable {
    public var spaces: [SpaceRecord] = []
    public var cardSpaces: [UUID: CardSpace] = [:]
    public var proposals: [UUID: SpaceProposal] = [:]
    public var calendarSpaces: [String: UUID] = [:]
    /// Explicit person spaces only (derived ones: `AppDatabase.derivedPersonSpaces`).
    public var personSpaces: [UUID: UUID] = [:]
    public init() {}
    public func space(_ id: UUID?) -> SpaceRecord? { id.flatMap { id in spaces.first { $0.id == id } } }
    static func load(in db: Database) throws -> SpaceDirectory {
        var directory = SpaceDirectory()
        directory.spaces = try AppDatabase.allSpaces(in: db)
        for row in try Row.fetchAll(db, sql: "SELECT * FROM cardSpaces") { if let value = AppDatabase.cardSpace(row) { directory.cardSpaces[value.cardID] = value } }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM cardSpaceProposals") { if let value = AppDatabase.proposal(row) { directory.proposals[value.cardID] = value } }
        for row in try Row.fetchAll(db, sql: "SELECT calendarID, spaceID FROM calendarSpaces") {
            if let space = UUID(uuidString: row["spaceID"]) { directory.calendarSpaces[row["calendarID"]] = space }
        }
        for row in try Row.fetchAll(db, sql: "SELECT personID, spaceID FROM personSpaces") {
            if let person = UUID(uuidString: row["personID"]), let space = UUID(uuidString: row["spaceID"]) { directory.personSpaces[person] = space }
        }
        return directory
    }
}

/// A person on a space page (explicit or derived member), with their meetings in this space.
public struct SpacePerson: Equatable, Sendable, Identifiable {
    public let person: PersonRecord
    public let meetingsCount: Int
    public var id: UUID { person.id }
}

/// The space page: cards by `cardSpaces.spaceID` (feed rules, newest
/// first), promises of those cards, people whose space it is (explicit or derived).
public struct SpacePageData: Equatable, Sendable {
    public let space: SpaceRecord
    public let cards: [MeetingCard]
    public let promises: [PromiseListItem]
    public let people: [SpacePerson]
}

/// What the Inbox lists: feed cards without a space and promises in a
/// triage-stage status, wherever their meeting is.
public struct SpaceInbox: Equatable, Sendable {
    public let cards: [MeetingCard]
    public let promises: [PromiseListItem]
    public var count: Int { cards.count + promises.count }
    /// The shared Inbox rule, for the app's Inbox and counter and MCP `space none`:
    /// the feed cards (`MeetingRules.feed`) that have no space row.
    public static func cards(_ feed: [MeetingCard], placed: [UUID: CardSpace]) -> [MeetingCard] {
        feed.filter { !$0.isSecondaryRecording && placed[$0.id] == nil }
    }
    /// The row's source: every Inbox item has no space, so it says only where it came from.
    public static func reason(for card: MeetingCard) -> String {
        card.meeting == nil ? "Recording" : "Calendar"
    }
}

extension AppDatabase {
    static let spaceNamespace = UUID(uuidString: "637499AF-FFEA-5DDC-8923-95111CB851F3")!
    /// Created by the migration; a fixed id on every Mac.
    public static let personalSpaceID = uuidV5(namespace: spaceNamespace, name: "personal")

    // MARK: Migration

    static func registerSpacesMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v20-spaces") { db in
            // Forward only, no data moves: every existing card starts without a row,
            // which is the Inbox. personSpaces is UNIQUE by person for now; several
            // spaces per person later only drops that constraint.
            try db.execute(sql: """
                CREATE TABLE spaces (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT '',
                    icon TEXT NOT NULL DEFAULT '',
                    color TEXT NOT NULL DEFAULT '',
                    context TEXT NOT NULL DEFAULT '',
                    position INTEGER NOT NULL,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE spaceResources (
                    id TEXT PRIMARY KEY NOT NULL,
                    spaceID TEXT NOT NULL,
                    url TEXT NOT NULL,
                    urlKey TEXT NOT NULL,
                    title TEXT NOT NULL DEFAULT '',
                    position INTEGER NOT NULL,
                    UNIQUE(spaceID, urlKey)
                ) STRICT;
                CREATE TABLE cardSpaces (
                    cardID TEXT PRIMARY KEY NOT NULL,
                    spaceID TEXT NOT NULL,
                    source TEXT NOT NULL CHECK (source IN ('owner', 'agent', 'rule')),
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE INDEX cardSpaces_space ON cardSpaces(spaceID);
                CREATE TABLE cardSpaceProposals (
                    cardID TEXT PRIMARY KEY NOT NULL,
                    spaceID TEXT NOT NULL,
                    reason TEXT NOT NULL DEFAULT '',
                    agent TEXT NOT NULL DEFAULT '',
                    createdAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE calendarSpaces (
                    calendarID TEXT PRIMARY KEY NOT NULL,
                    spaceID TEXT NOT NULL
                ) STRICT;
                CREATE TABLE personSpaces (
                    personID TEXT NOT NULL,
                    spaceID TEXT NOT NULL,
                    PRIMARY KEY(personID, spaceID),
                    UNIQUE(personID)
                ) STRICT;
                CREATE INDEX personSpaces_space ON personSpaces(spaceID);
                CREATE TRIGGER meetings_spaces_delete AFTER DELETE ON meetings BEGIN
                    DELETE FROM cardSpaces WHERE cardID = old.id;
                    DELETE FROM cardSpaceProposals WHERE cardID = old.id;
                END;
                """)
            let stamp = timestamp(Date())
            try db.execute(sql: "INSERT INTO spaces(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, 'Personal', 'user', '#e78f41', 0, ?, ?)",
                           arguments: [personalSpaceID.uuidString, stamp, stamp])
        }
    }

    // MARK: Reads (app and helper)

    public func spaces() throws -> [SpaceRecord] { try writer.read(Self.allSpaces) }
    public func space(_ id: UUID) throws -> SpaceRecord? { try writer.read { try Self.space(id, in: $0) } }
    public func spaceDirectory() throws -> SpaceDirectory { try writer.read(SpaceDirectory.load) }
    /// The card's space row; nil means the Inbox.
    public func cardSpace(_ cardID: UUID) throws -> CardSpace? { try writer.read { try Self.cardSpace(cardID, in: $0) } }
    /// The person's explicit space, else the derived one.
    public func personSpace(_ personID: UUID) throws -> PersonSpace? { try writer.read { try Self.personSpace(personID, in: $0) } }
    public func spacePage(_ id: UUID, feed: PersonFeedSettings = PersonFeedSettings(), now: Date = Date(),
                          timeZone: TimeZone = .current) throws -> SpacePageData? {
        try writer.read { try Self.spacePage(id, in: $0, feed: feed, now: now, timeZone: timeZone) }
    }
    /// Feed cards without a space plus triage promises (the Inbox and its counter).
    public func inbox(feed: PersonFeedSettings = PersonFeedSettings(), now: Date = Date(), timeZone: TimeZone = .current) throws -> SpaceInbox {
        try writer.read { try Self.inbox(in: $0, feed: feed, now: now, timeZone: timeZone) }
    }
    public func inboxCount(feed: PersonFeedSettings = PersonFeedSettings(), now: Date = Date(), timeZone: TimeZone = .current) throws -> Int {
        try inbox(feed: feed, now: now, timeZone: timeZone).count
    }

    // MARK: Observation (app)

    /// Small tables: spaces, card rows, proposals, calendar and person settings.
    @MainActor func observeSpaceDirectory(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                          onChange: @escaping @MainActor @Sendable (SpaceDirectory) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.spaces, fetch: SpaceDirectory.load).removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// Derived person spaces for the person page Space field, off the main queue.
    @MainActor func observeDerivedPersonSpaces(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                               onChange: @escaping @MainActor @Sendable ([UUID: UUID]) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.derivedPersonSpaces, fetch: Self.derivedPersonSpaces).removeDuplicates()
            .start(in: writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
    }
    /// Triage-stage promises for the Inbox. Resolves only their cards' titles, off the main queue.
    @MainActor func observeInboxPromises(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                         onChange: @escaping @MainActor @Sendable ([PromiseListItem]) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.inboxPromises, fetch: Self.inboxPromiseItems).removeDuplicates()
            .start(in: writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
    }
    /// Triage promises with the titles of their own cards, not a full card index.
    static func inboxPromiseItems(in db: Database) throws -> [PromiseListItem] {
        let ids = try String.fetchAll(db, sql: """
            SELECT DISTINCT promises.cardID FROM promises JOIN promiseStatuses s ON s.id = promises.status
            WHERE s.stage = ? AND promises.cardID IS NOT NULL
            """, arguments: [PromiseStage.triage.rawValue]).compactMap(UUID.init(uuidString:))
        return try promiseItems(PromiseQuery(stages: [.triage]), in: db, cards: try MeetingCardResolver.cards(ids, in: db))
    }
    /// The open space page; started only while it is open.
    @MainActor func observeSpacePage(_ id: UUID, feed: PersonFeedSettings, now: @escaping @Sendable () -> Date, timeZone: TimeZone,
                                     onError: @escaping @MainActor @Sendable (Error) -> Void,
                                     onChange: @escaping @MainActor @Sendable (SpacePageData?) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.spacePage) { db in try Self.spacePage(id, in: db, feed: feed, now: now(), timeZone: timeZone) }.removeDuplicates()
            .start(in: writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
    }

    // MARK: Writes (app and socket)

    @discardableResult
    public func createSpace(name: String, description: String = "", icon: String = "", color: String? = nil, context: String = "",
                            resources: [SpaceResourceInput] = [], at date: Date = Date()) throws -> SpaceRecord {
        let name = try Self.spaceName(name)
        let description = try Self.spaceLine(description, "description", limit: SpaceFieldLimit.description)
        let context = try Self.spaceContext(context)
        let look = try Self.spaceLook(icon: icon, color: color, current: nil)
        let resources = try Self.validatedResources(resources)
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            try Self.ensureFreeName(name, except: nil, in: db)
            let id = UUID(), stamp = Self.timestamp(date)
            let position = (try Int.fetchOne(db, sql: "SELECT max(position) FROM spaces") ?? -1) + 1
            try db.execute(sql: """
                INSERT INTO spaces(id, name, description, icon, color, context, position, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id.uuidString, name, description, look.icon, look.color, context, position, stamp, stamp])
            try Self.replaceResources(resources, of: id, in: db)
            if trackSync {
                var stampedFields = ["name", "position", "createdAt"]
                if !description.isEmpty { stampedFields.append("description") }
                if !look.icon.isEmpty { stampedFields.append("icon") }
                if !look.color.isEmpty { stampedFields.append("color") }
                if !context.isEmpty { stampedFields.append("context") }
                for resID in try String.fetchAll(db, sql: "SELECT id FROM spaceResources WHERE spaceID = ?", arguments: [id.uuidString]) {
                    for field in ["url", "urlKey", "title", "position"] {
                        stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: resID, field: field))
                    }
                }
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.space, id: id.uuidString, fields: stampedFields, at: date, in: db)
            }
            return try Self.writtenSpace(id, in: db)
        }
    }
    @discardableResult
    public func updateSpace(_ id: UUID, _ changes: SpaceChanges, at date: Date = Date()) throws -> SpaceRecord {
        let name = try changes.name.map(Self.spaceName)
        let description = try changes.description.map { try Self.spaceLine($0, "description", limit: SpaceFieldLimit.description) }
        let context = try changes.context.map(Self.spaceContext)
        let resources = try Self.validatedResourceChanges(changes.resources)
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let old = try Self.space(id, in: db) else { throw SpaceError.notFound(try Self.allSpaces(in: db).map(\.name)) }
            // Refuse to overwrite a value someone else changed after it was read.
            if let base = changes.contextBase, let context, context != old.context,
               old.context != base.trimmingCharacters(in: .whitespacesAndNewlines) { throw SpaceError.conflict("context") }
            if let base = changes.descriptionBase, let description, description != old.description,
               old.description != base.trimmingCharacters(in: .whitespacesAndNewlines) { throw SpaceError.conflict("description") }
            if let name { try Self.ensureFreeName(name, except: id, in: db) }
            var sets: [String] = [], values: [DatabaseValueConvertible] = [], stampedFields: [String] = []
            if let name, name != old.name { sets.append("name = ?"); values.append(name); if trackSync { stampedFields.append("name") } }
            if let description, description != old.description { sets.append("description = ?"); values.append(description); if trackSync { stampedFields.append("description") } }
            if let context, context != old.context { sets.append("context = ?"); values.append(context); if trackSync { stampedFields.append("context") } }
            if changes.icon != nil || changes.color != nil {
                let look = try Self.spaceLook(icon: changes.icon, color: changes.color, current: old)
                if look.icon != old.icon { sets.append("icon = ?"); values.append(look.icon); if trackSync { stampedFields.append("icon") } }
                if look.color != old.color { sets.append("color = ?"); values.append(look.color); if trackSync { stampedFields.append("color") } }
            }
            var touched = !sets.isEmpty
            let resourceChange = try Self.applyResourceChanges(resources, of: id, recordStamps: trackSync, in: db)
            if resourceChange.changed {
                touched = true
                if trackSync { stampedFields.append(contentsOf: resourceChange.stampedFields) }
            }
            if touched {
                let updateSQL = "UPDATE spaces SET " + sets.map { $0 + ", " }.joined() + "updatedAt = ? WHERE id = ?"
                try db.cachedStatement(sql: updateSQL)
                    .execute(arguments: StatementArguments(values + [Self.timestamp(date), id.uuidString]))
                if trackSync {
                    if !resourceChange.removedPrefixes.isEmpty {
                        try Self.pruneSyncItemFieldStamps(kind: ItemSyncKind.space, id: id.uuidString, prefixes: resourceChange.removedPrefixes, in: db)
                    }
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.space, id: id.uuidString, fields: stampedFields, at: date, in: db)
                }
            }
            return try Self.writtenSpace(id, in: db)
        }
    }
    /// Deletes a space in one transaction: its cards go back to the Inbox, its context and
    /// resources go, people and calendars lose it; people and promises stay.
    public func deleteSpace(_ id: UUID) throws {
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard try Self.space(id, in: db) != nil else { throw SpaceError.notFound(try Self.allSpaces(in: db).map(\.name)) }
            let affectedPeople: [(id: String, email: String, companyID: String?, companyManual: Bool)] = trackSync
                ? try Row.fetchAll(
                    db,
                    sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual
                        FROM personSpaces ps
                        JOIN people p ON p.id = ps.personID
                        WHERE ps.spaceID = ?
                        """,
                    arguments: [id.uuidString]
                ).map {
                    (id: $0["id"], email: $0["email"], companyID: $0["companyID"], companyManual: ($0["companyManual"] as Int) != 0)
                }
                : []
            for table in ["cardSpaces", "cardSpaceProposals", "personSpaces", "calendarSpaces", "spaceResources"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE spaceID = ?", arguments: [id.uuidString])
            }
            try db.execute(sql: "DELETE FROM spaces WHERE id = ?", arguments: [id.uuidString])
            if trackSync {
                let now = syncClock()
                for person in affectedPeople {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: person.id, fields: ["spaceID"], at: now, in: db)
                }
                if !affectedPeople.isEmpty {
                    let personIDs = Set(affectedPeople.map(\.id))
                    let domains = Set(affectedPeople.filter { !$0.companyManual }.compactMap { ItemSyncStore.syncWorkDomain(email: $0.email) })
                    let companyIDs = Set(affectedPeople.compactMap(\.companyID))
                    let orphanCompanyIDs = Set(affectedPeople.filter { !$0.companyManual }.compactMap(\.companyID))
                    try Self.linkCompanies(
                        in: db,
                        at: now,
                        syncTracking: true,
                        createMissingAutoCompanies: .none,
                        scope: ItemSyncStore.CompanyReconcileScope(
                            domains: domains,
                            companyIDs: companyIDs,
                            personIDs: personIDs
                        ),
                        foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                            directPersonIDs: personIDs,
                            orphanCleanupCompanyIDs: orphanCompanyIDs
                        )
                    )
                }
            }
        }
    }
    /// The sidebar order; `ids` must list every space once.
    public func reorderSpaces(_ ids: [UUID]) throws {
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let all = try Self.allSpaces(in: db).map(\.id)
            guard Set(ids) == Set(all), ids.count == all.count else { throw SpaceError.invalid("Pass every space exactly once.") }
            let now = trackSync ? syncClock() : Date.distantPast
            for (position, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE spaces SET position = ? WHERE id = ? AND position <> ?", arguments: [position, id.uuidString, position])
                if trackSync && db.changesCount > 0 {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.space, id: id.uuidString, fields: ["position"], at: now, in: db)
                }
            }
        }
    }

    /// The single place a card gets a space (screens and MCP). nil moves it to the
    /// Inbox. The owner overwrites anything; an agent writes over agent and rule rows
    /// only (`space_locked` with the owner's space otherwise). Placing a card teaches its
    /// meeting's participants without an explicit space through derived placement: the card is
    /// one of their latest placed meetings, so a later move counts again.
    /// Clears the card's proposal. Returns the card's row after the write.
    @discardableResult
    public func assignSpace(_ spaceID: UUID?, toCard cardID: UUID, by actor: SpaceActor, at date: Date = Date()) throws -> CardSpace? {
        try writer.write { db in try Self.assignSpace(spaceID, card: cardID, by: actor, at: date, in: db) }
    }
    /// An agent's suggestion: the card stays in the Inbox; placing it clears this.
    @discardableResult
    public func proposeSpace(_ spaceID: UUID, forCard cardID: UUID, reason: String, agent: String, at date: Date = Date()) throws -> SpaceProposal {
        let reason = try Self.spaceLine(reason, "proposeReason", limit: SpaceFieldLimit.reason)
        return try writer.write { db in try Self.proposeSpace(spaceID, card: cardID, reason: reason, agent: agent, at: date, in: db) }
    }
    /// Settings › Calendars: nil is No space.
    public func setCalendarSpace(_ spaceID: UUID?, calendarID: String) throws {
        try writer.write { db in
            guard let spaceID else {
                try db.execute(sql: "DELETE FROM calendarSpaces WHERE calendarID = ?", arguments: [calendarID]); return
            }
            try Self.requireSpace(spaceID, in: db)
            try db.execute(sql: "INSERT INTO calendarSpaces(calendarID, spaceID) VALUES (?, ?) ON CONFLICT(calendarID) DO UPDATE SET spaceID = excluded.spaceID",
                           arguments: [calendarID, spaceID.uuidString])
        }
    }
    /// The person's explicit space (nil: derive again). Owner and agent alike.
    public func setPersonSpace(_ spaceID: UUID?, person personID: UUID) throws {
        try writer.write { db in
            guard let existingPerson = try Self.person(personID, in: db) else { throw PersonError.notFound }
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard trackSync else {
                try Self.writePersonSpace(spaceID.map(PersonSpaceChange.id) ?? .none, person: personID, in: db)
                return
            }
            let previousAccountHash: String = try String.fetchOne(
                db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                arguments: [ItemSyncKind.person, personID.uuidString]
            ) ?? ""
            let scopeAccount = try ItemSyncStore.resolveActiveOrLastItemSyncAccount(in: db)
            let isForeignCard = !ItemSyncStore.itemBelongsToActiveAccount(previousAccountHash, activeAccount: scopeAccount)
            let before = try String.fetchOne(db.cachedStatement(sql: "SELECT spaceID FROM personSpaces WHERE personID = ?"), arguments: [personID.uuidString])
            try Self.writePersonSpace(spaceID.map(PersonSpaceChange.id) ?? .none, person: personID, in: db)
            let after = try String.fetchOne(db.cachedStatement(sql: "SELECT spaceID FROM personSpaces WHERE personID = ?"), arguments: [personID.uuidString])
            if before == after && isForeignCard {
                return
            }
            let now = syncClock()
            if before != after {
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: personID.uuidString, fields: ["spaceID"], at: now, in: db)
            }
            try Self.linkCompanies(
                in: db,
                at: now,
                syncTracking: true,
                createMissingAutoCompanies: .none,
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: existingPerson.companyManual ? [] : (ItemSyncStore.syncWorkDomain(email: existingPerson.email).map { [$0] } ?? []),
                    companyIDs: existingPerson.companyID.map { [$0.uuidString] } ?? [],
                    personIDs: [personID.uuidString]
                ),
                foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                    directPersonIDs: [personID.uuidString],
                    orphanCleanupCompanyIDs: existingPerson.companyManual ? [] : (existingPerson.companyID.map { [$0.uuidString] } ?? [])
                )
            )
        }
    }

    // MARK: Rules and writes inside a transaction

    static func assignSpace(_ spaceID: UUID?, card raw: UUID, by actor: SpaceActor, at date: Date, in db: Database) throws -> CardSpace? {
        let card = try MeetingCardResolver.resolve(raw, in: db)
        if let spaceID { try requireSpace(spaceID, in: db) }
        let current = try cardSpace(card.id, in: db)
        // An owner row pointing at a missing space (no foreign keys) locks nothing;
        // the card shows in the Inbox, so the agent may place it.
        if let current, current.source == .owner, actor.source != .owner, let locked = try space(current.spaceID, in: db) {
            if current.spaceID == spaceID { return current }
            throw SpaceError.locked(locked)
        }
        try db.execute(sql: "DELETE FROM cardSpaceProposals WHERE cardID = ?", arguments: [card.id.uuidString])
        guard let spaceID else {
            try db.execute(sql: "DELETE FROM cardSpaces WHERE cardID = ?", arguments: [card.id.uuidString])
            return nil
        }
        try db.execute(sql: """
            INSERT INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES (?, ?, ?, ?)
            ON CONFLICT(cardID) DO UPDATE SET spaceID = excluded.spaceID, source = excluded.source, updatedAt = excluded.updatedAt
            """, arguments: [card.id.uuidString, spaceID.uuidString, actor.source.rawValue, timestamp(date)])
        return try cardSpace(card.id, in: db)
    }
    static func proposeSpace(_ spaceID: UUID, card raw: UUID, reason: String, agent: String, at date: Date, in db: Database) throws -> SpaceProposal {
        let card = try MeetingCardResolver.resolve(raw, in: db)
        try requireSpace(spaceID, in: db)
        if let current = try cardSpace(card.id, in: db), let placed = try space(current.spaceID, in: db) {
            if current.source == .owner { throw SpaceError.locked(placed) }
            // The owner sees proposals only in the Inbox, so a proposal for a
            // placed meeting would be stored unseen and erased by the next move.
            throw SpaceError.invalid("This meeting is already in the space “\(placed.name)” (set by \(current.source.rawValue)). proposeSpace is for meetings in the Inbox: to move it, pass space instead.")
        }
        try db.execute(sql: """
            INSERT INTO cardSpaceProposals(cardID, spaceID, reason, agent, createdAt) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(cardID) DO UPDATE SET spaceID = excluded.spaceID, reason = excluded.reason, agent = excluded.agent, createdAt = excluded.createdAt
            """, arguments: [card.id.uuidString, spaceID.uuidString, reason, agent, timestamp(date)])
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM cardSpaceProposals WHERE cardID = ?", arguments: [card.id.uuidString]),
              let written = proposal(row) else { throw SpaceError.notFound(try allSpaces(in: db).map(\.name)) }
        return written
    }
    static func writePersonSpace(_ change: PersonSpaceChange, person: UUID, in db: Database) throws {
        let spaceID: UUID?
        switch change {
        case .none: spaceID = nil
        case .id(let id): try requireSpace(id, in: db); spaceID = id
        case .named(let name): spaceID = try resolveSpace(name, in: db).id
        }
        if let spaceID {
            try db.cachedStatement(sql: """
                INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)
                ON CONFLICT(personID) DO UPDATE SET spaceID = excluded.spaceID
                WHERE personSpaces.spaceID <> excluded.spaceID
                """).execute(arguments: [person.uuidString, spaceID.uuidString])
        } else {
            try db.cachedStatement(sql: "DELETE FROM personSpaces WHERE personID = ?")
                .execute(arguments: [person.uuidString])
        }
    }

    /// Primary card of meeting `m`: an active local recording first, then earliest active Plaud link, else `m.id`.
    static let primaryMeetingCardSQL = """
        COALESCE((SELECT l.noteID FROM noteMeetings l
                  JOIN notes n ON n.id = l.noteID
                  WHERE l.meetingID = m.id AND n.plaudID <> '' AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                  ORDER BY (n.plaudID GLOB '\(RecordingNote.prefix)*') DESC, l.rowid LIMIT 1), m.id)
        """
    /// The explicit row, else the strict leader among the person's latest 10
    /// cards that have a space (cards of meetings starting before `before` when
    /// given, excluding `excluding`; meetings they declined do not count); a tie gives none.
    /// `derivedPersonSpaces` computes the same for everyone at once.
    static func personSpace(_ personID: UUID, before: String? = nil, excluding meeting: UUID? = nil, in db: Database) throws -> PersonSpace? {
        if let raw = try String.fetchOne(db, sql: "SELECT spaceID FROM personSpaces WHERE personID = ?", arguments: [personID.uuidString]),
           let id = UUID(uuidString: raw) { return PersonSpace(spaceID: id, source: .explicit) }
        var filters = ["mp.personID = ?", "mp.declined = 0"], arguments: [DatabaseValueConvertible] = [personID.uuidString]
        if let before { filters.append("m.start < ?"); arguments.append(before) }
        if let meeting { filters.append("m.id <> ?"); arguments.append(meeting.uuidString) }
        let spaces = try String.fetchAll(db, sql: """
            SELECT cs.spaceID FROM meetingPeople mp
            JOIN meetings m ON m.id = mp.meetingID
            JOIN cardSpaces cs ON cs.cardID = \(primaryMeetingCardSQL)
            WHERE \(filters.joined(separator: " AND "))
            ORDER BY m.start DESC, m.id LIMIT 10
            """, arguments: StatementArguments(arguments))
        return leader(spaces.compactMap(UUID.init(uuidString:))).map { PersonSpace(spaceID: $0, source: .derived) }
    }
    /// Derived space for every person without an explicit space, in one query: person -> derived space.
    /// The app observes it; space pages and `list_spaces` count these people too.
    static func derivedPersonSpaces(in db: Database) throws -> [UUID: UUID] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT personID, spaceID FROM (
                SELECT mp.personID, cs.spaceID,
                       ROW_NUMBER() OVER (PARTITION BY mp.personID ORDER BY m.start DESC, m.id) AS n
                FROM meetingPeople mp
                JOIN meetings m ON m.id = mp.meetingID
                JOIN cardSpaces cs ON cs.cardID = \(primaryMeetingCardSQL)
                WHERE mp.declined = 0 AND mp.personID NOT IN (SELECT personID FROM personSpaces)
            ) WHERE n <= 10
            """)
        var spaces: [UUID: [UUID]] = [:]
        for row in rows {
            if let person = UUID(uuidString: row["personID"]), let space = UUID(uuidString: row["spaceID"]) { spaces[person, default: []].append(space) }
        }
        return spaces.compactMapValues(leader)
    }
    /// Each person's space: explicit rows over derived ones.
    static func personSpaceMap(in db: Database) throws -> [UUID: UUID] {
        var result = try derivedPersonSpaces(in: db)
        for row in try Row.fetchAll(db, sql: "SELECT personID, spaceID FROM personSpaces") {
            if let person = UUID(uuidString: row["personID"]), let space = UUID(uuidString: row["spaceID"]) { result[person] = space }
        }
        return result
    }
    /// The single most frequent value; nil when empty or tied at the top.
    static func leader(_ values: [UUID]) -> UUID? {
        var counts: [UUID: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        guard let top = counts.values.max() else { return nil }
        let leaders = counts.filter { $0.value == top }
        return leaders.count == 1 ? leaders.first!.key : nil
    }

    // MARK: Helpers

    static func allSpaces(in db: Database) throws -> [SpaceRecord] {
        var resources: [String: [SpaceResource]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM spaceResources ORDER BY position, rowid") {
            if let resource = resource(row) { resources[row["spaceID"], default: []].append(resource) }
        }
        return try Row.fetchAll(db, sql: "SELECT * FROM spaces ORDER BY position, name COLLATE NOCASE, id").compactMap {
            spaceRecord($0, resources: resources[$0["id"]] ?? [])
        }
    }
    static func space(_ id: UUID, in db: Database) throws -> SpaceRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM spaces WHERE id = ?", arguments: [id.uuidString]) else { return nil }
        let resources = try Row.fetchAll(db, sql: "SELECT * FROM spaceResources WHERE spaceID = ? ORDER BY position, rowid",
                                         arguments: [id.uuidString]).compactMap(resource)
        return spaceRecord(row, resources: resources)
    }
    /// The space this transaction just wrote; a missing row is reported, never force-unwrapped.
    static func writtenSpace(_ id: UUID, in db: Database) throws -> SpaceRecord {
        guard let space = try space(id, in: db) else { throw SpaceError.notFound(try allSpaces(in: db).map(\.name)) }
        return space
    }
    static func cardSpace(_ cardID: UUID, in db: Database) throws -> CardSpace? {
        try Row.fetchOne(db, sql: "SELECT * FROM cardSpaces WHERE cardID = ?", arguments: [cardID.uuidString]).flatMap(cardSpace)
    }
    static func cardProposal(_ cardID: UUID, in db: Database) throws -> SpaceProposal? {
        try Row.fetchOne(db, sql: "SELECT * FROM cardSpaceProposals WHERE cardID = ?", arguments: [cardID.uuidString]).flatMap(proposal)
    }
    static func cardSpace(_ row: Row) -> CardSpace? {
        guard let card = UUID(uuidString: row["cardID"]), let space = UUID(uuidString: row["spaceID"]),
              let source = SpaceSource(rawValue: row["source"]) else { return nil }
        return CardSpace(cardID: card, spaceID: space, source: source, updatedAt: row["updatedAt"])
    }
    static func proposal(_ row: Row) -> SpaceProposal? {
        guard let card = UUID(uuidString: row["cardID"]), let space = UUID(uuidString: row["spaceID"]) else { return nil }
        return SpaceProposal(cardID: card, spaceID: space, reason: row["reason"], agent: row["agent"], createdAt: row["createdAt"])
    }
    private static func resource(_ row: Row) -> SpaceResource? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return SpaceResource(id: id, url: row["url"], title: row["title"], position: row["position"])
    }
    private static func spaceRecord(_ row: Row, resources: [SpaceResource]) -> SpaceRecord? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return SpaceRecord(id: id, name: row["name"], description: row["description"], icon: row["icon"], color: row["color"],
                           context: row["context"], position: row["position"], createdAt: row["createdAt"], updatedAt: row["updatedAt"],
                           resources: resources)
    }
    static func requireSpace(_ id: UUID, in db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM spaces WHERE id = ?)", arguments: [id.uuidString]) == true else {
            throw SpaceError.notFound(try allSpaces(in: db).map(\.name))
        }
    }
    /// An id or an exact case-insensitive name.
    static func resolveSpace(_ reference: String, in db: Database) throws -> SpaceRecord {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = try allSpaces(in: db)
        if let id = UUID(uuidString: value), let space = all.first(where: { $0.id == id }) { return space }
        if let space = all.first(where: { $0.name.compare(value, options: .caseInsensitive) == .orderedSame }) { return space }
        throw SpaceError.notFound(all.map(\.name))
    }
    private static func ensureFreeName(_ name: String, except id: UUID?, in db: Database) throws {
        if let other = try allSpaces(in: db).first(where: { $0.id != id && $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) {
            throw SpaceError.nameTaken(other.name)
        }
    }
    /// Replaces the list; keeps the id of a resource whose address stays. True when anything changed.
    @discardableResult
    private static func replaceResources(_ resources: [(url: String, urlKey: String, title: String)], of id: UUID, in db: Database) throws -> Bool {
        let old = try Row.fetchAll(db, sql: "SELECT * FROM spaceResources WHERE spaceID = ? ORDER BY position, rowid", arguments: [id.uuidString])
        let before = old.map { [$0["url"] as String, $0["title"] as String] }
        guard before != resources.map({ [$0.url, $0.title] }) else { return false }
        var ids: [String: String] = [:]
        for row in old { ids[row["urlKey"]] = row["id"] }
        try db.execute(sql: "DELETE FROM spaceResources WHERE spaceID = ?", arguments: [id.uuidString])
        for (position, resource) in resources.enumerated() {
            try db.execute(sql: "INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [ids[resource.urlKey] ?? UUID().uuidString, id.uuidString, resource.url, resource.urlKey, resource.title, position])
        }
        return true
    }
    enum ValidatedResourceChange {
        case add(url: String, urlKey: String, title: String)
        case update(UUID, url: String, urlKey: String, title: String)
        case remove(UUID)
        case removeKey(String)
    }
    static func validatedResourceChanges(_ changes: [SpaceResourceChange]) throws -> [ValidatedResourceChange] {
        try changes.map { change in
            switch change {
            case .add(let item):
                let resource = try validatedResource(item)
                return .add(url: resource.url, urlKey: resource.urlKey, title: resource.title)
            case .update(let id, let item):
                let resource = try validatedResource(item)
                return .update(id, url: resource.url, urlKey: resource.urlKey, title: resource.title)
            case .remove(let id): return .remove(id)
            case .removeURL(let url): return .removeKey(try validatedResource(SpaceResourceInput(url: url)).urlKey)
            }
        }
    }
    private static func validatedResource(_ item: SpaceResourceInput) throws -> (url: String, urlKey: String, title: String) {
        guard let resource = try validatedResources([item]).first else { throw SpaceError.invalid("Pass a resource url.") }
        return resource
    }
    /// Applies targeted edits to the stored list inside the transaction.
    private static func applyResourceChanges(_ changes: [ValidatedResourceChange], of id: UUID, recordStamps: Bool, in db: Database) throws -> (changed: Bool, stampedFields: [String], removedPrefixes: [String]) {
        var changed = false
        var stampedFields: [String] = []
        var removedPrefixes: [String] = []
        let listStmt = try db.cachedStatement(sql: "SELECT * FROM spaceResources WHERE spaceID = ? ORDER BY position, rowid")
        func rows() throws -> [Row] {
            try Row.fetchAll(listStmt, arguments: [id.uuidString])
        }
        for change in changes {
            let current = try rows()
            switch change {
            case let .add(url, urlKey, title):
                if let existing = current.first(where: { ($0["urlKey"] as String) == urlKey }) {
                    guard !title.isEmpty, title != existing["title"] as String else { continue }
                    let existingID: String = existing["id"]
                    try db.cachedStatement(sql: "UPDATE spaceResources SET title = ? WHERE id = ?")
                        .execute(arguments: [title, existingID])
                    if recordStamps {
                        stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: existingID, field: "title"))
                    }
                } else {
                    guard current.count < SpaceFieldLimit.resources else {
                        throw SpaceError.invalid("A space keeps at most \(SpaceFieldLimit.resources) resources; remove one first.")
                    }
                    let position = (current.map { $0["position"] as Int }.max() ?? -1) + 1
                    let newID = UUID().uuidString
                    try db.cachedStatement(sql: "INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position) VALUES (?, ?, ?, ?, ?, ?)")
                        .execute(arguments: [newID, id.uuidString, url, urlKey, title, position])
                    if recordStamps {
                        for field in ["url", "urlKey", "title", "position"] {
                            stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: newID, field: field))
                        }
                    }
                }
            case let .update(resource, url, urlKey, title):
                guard let existing = current.first(where: { ($0["id"] as String) == resource.uuidString }) else { throw SpaceError.resourceNotFound }
                if current.contains(where: { ($0["urlKey"] as String) == urlKey && ($0["id"] as String) != resource.uuidString }) { throw NoteLinkError.duplicate }
                let oldURL: String = existing["url"]
                let oldURLKey: String = existing["urlKey"]
                let oldTitle: String = existing["title"]
                guard url != oldURL || urlKey != oldURLKey || title != oldTitle else { continue }
                try db.cachedStatement(sql: "UPDATE spaceResources SET url = ?, urlKey = ?, title = ? WHERE id = ?")
                    .execute(arguments: [url, urlKey, title, resource.uuidString])
                if recordStamps {
                    if url != oldURL || urlKey != oldURLKey {
                        stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: resource.uuidString, field: "url"))
                        stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: resource.uuidString, field: "urlKey"))
                    }
                    if title != oldTitle { stampedFields.append(ItemSyncStore.childStampKey("resources", rowID: resource.uuidString, field: "title")) }
                }
            case .remove(let resource):
                try db.cachedStatement(sql: "DELETE FROM spaceResources WHERE id = ? AND spaceID = ?")
                    .execute(arguments: [resource.uuidString, id.uuidString])
                guard db.changesCount > 0 else { continue }
                if recordStamps {
                    removedPrefixes.append(ItemSyncStore.childStampPrefix("resources", rowID: resource.uuidString))
                }
            case .removeKey(let urlKey):
                let matchingIDs = recordStamps
                    ? current.filter { ($0["urlKey"] as String) == urlKey }.map { $0["id"] as String }
                    : []
                try db.cachedStatement(sql: "DELETE FROM spaceResources WHERE urlKey = ? AND spaceID = ?")
                    .execute(arguments: [urlKey, id.uuidString])
                guard db.changesCount > 0 else { continue }
                for removedID in matchingIDs {
                    removedPrefixes.append(ItemSyncStore.childStampPrefix("resources", rowID: removedID))
                }
            }
            changed = true
        }
        return (changed, stampedFields, removedPrefixes)
    }
    static func validatedResources(_ raw: [SpaceResourceInput]) throws -> [(url: String, urlKey: String, title: String)] {
        guard raw.count <= SpaceFieldLimit.resources else { throw SpaceError.invalid("A space has at most \(SpaceFieldLimit.resources) resources.") }
        var result: [(url: String, urlKey: String, title: String)] = []
        for item in raw {
            let title = try spaceLine(item.title, "resources.title", limit: SpaceFieldLimit.resourceTitle)
            let link: NormalizedNoteLink
            do { link = try NormalizedNoteLink.normalize(item.url, title: title) }
            catch { throw SpaceError.invalid("Resource “\(item.url)”: pass an http(s) link, like https://linear.app/team.") }
            guard !result.contains(where: { $0.urlKey == link.urlKey }) else { continue }
            result.append((link.url, link.urlKey, title))
        }
        return result
    }
    static func spaceName(_ raw: String) throws -> String {
        let name = try spaceLine(raw, "name", limit: SpaceFieldLimit.name)
        guard !name.isEmpty else { throw SpaceError.invalid("name is blank. Pass the space name.") }
        guard name.lowercased() != "none" else { throw SpaceError.invalid("The name none is reserved: list_meetings uses it for the Inbox.") }
        // A UUID-shaped name would resolve as an id, never by name.
        guard UUID(uuidString: name) == nil else { throw SpaceError.invalid("A space name can't look like an id (UUID): spaces are found by id first. Choose a name in words.") }
        return name
    }
    static func spaceLine(_ value: String, _ field: String, limit: Int) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.rangeOfCharacter(from: .newlines) == nil, trimmed.count <= limit else {
            throw SpaceError.invalid("\(field) must be one line of at most \(limit) characters.")
        }
        try AgentInput.check(trimmed, field: field, multiline: false)
        return trimmed
    }
    static func spaceContext(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= SpaceFieldLimit.context else { throw SpaceError.invalid("context is too long: at most \(SpaceFieldLimit.context) characters.") }
        try AgentInput.check(trimmed, field: "context", multiline: true)
        return trimmed
    }
    /// The meeting icon rules (`update_meeting`): Lucide name with an optional
    /// color, or one emoji without color; "" clears. `color` alone recolors the
    /// current Lucide icon.
    static func spaceLook(icon: String?, color: String?, current: SpaceRecord?) throws -> (icon: String, color: String) {
        let rawIcon = icon ?? current?.icon
        if icon == nil, color != nil, !(rawIcon.map(IconCatalog.shared.containsIcon) ?? false) {
            throw SpaceError.invalid("Pass iconColor only for a Lucide icon.")
        }
        let parsed: CardIcon?
        do { parsed = try MeetingCardUpdate.icon(rawIcon ?? "", color: color ?? (icon == nil ? current?.color.nilIfBlank : nil)) }
        catch { throw SpaceError.invalid(error.localizedDescription) }
        switch parsed {
        case .lucide(let name, let color)?: return (name, color?.rawValue ?? "")
        case .emoji(let emoji)?: return (emoji, "")
        default: return ("", "")
        }
    }

    // MARK: Inbox and page

    /// The Meetings feed rules over resolved cards (`MeetingRules.feed`, the app's own filter).
    static func feedCards(_ cards: [MeetingCard], feed: PersonFeedSettings, now: Date, timeZone: TimeZone) -> [MeetingCard] {
        MeetingRules.feed(cards: cards, disabledIDs: feed.disabledIDs, firstLaunch: feed.firstLaunch, now: now, timeZone: timeZone)
    }
    static func inbox(in db: Database, feed: PersonFeedSettings, now: Date, timeZone: TimeZone) throws -> SpaceInbox {
        let placed = try SpaceDirectory.load(in: db).cardSpaces
        let all = MeetingCardResolver(snapshot: try fetchMeetingSnapshot(db)).cards
        let cards = feedCards(all, feed: feed, now: now, timeZone: timeZone)
        let index = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
        return SpaceInbox(cards: SpaceInbox.cards(cards, placed: placed),
                          promises: try promiseItems(PromiseQuery(stages: [.triage]), in: db, cards: index))
    }
    static func spacePage(_ id: UUID, in db: Database, feed: PersonFeedSettings, now: Date, timeZone: TimeZone) throws -> SpacePageData? {
        guard let space = try space(id, in: db) else { return nil }
        let members = Set(try String.fetchAll(db, sql: "SELECT cardID FROM cardSpaces WHERE spaceID = ?", arguments: [id.uuidString])
            .compactMap(UUID.init(uuidString:)))
        // Only this space's cards, promises and people: not every card, promise and attendance row.
        let all = Array(try MeetingCardResolver.cards(members, in: db).values)
        let cards = feedCards(all, feed: feed, now: now, timeZone: timeZone)
            .sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
        let index = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
        let promises = members.isEmpty ? [] : try promiseItems(PromiseQuery(cardIDs: members), in: db, cards: index)
        let meetingCards = Dictionary(cards.compactMap { card in card.meeting.map { ($0.id, card.id) } }) { first, _ in first }
        // The space's people: explicit members and people whose meetings lead here.
        let people = try personSpaceMap(in: db).filter { $0.value == id }.keys.compactMap { try person($0, in: db) }
            .map { person in
                let attended = try attendedMeetings(in: db, person: person.id)[person.id] ?? []
                return SpacePerson(person: person, meetingsCount: Set(attended.compactMap { meetingCards[$0] }).count)
            }
            .sorted { $0.meetingsCount == $1.meetingsCount ? sortKey($0.person) < sortKey($1.person) : $0.meetingsCount > $1.meetingsCount }
        return SpacePageData(space: space, cards: cards, promises: promises, people: people)
    }
}

/// The automatic space a calendar meeting's card gets while it has none. Runs in
/// the transaction that stores the meeting row (new, or its invitees or calendar changed)
/// or links a recording to it, whatever the path, and once over the history
/// (`placeUnplaced`). A card with a row is never touched.
public enum SpacePlacement {
    public enum Rule: String, Sendable {
        /// The card already has a row (a manual choice, the agent's, any earlier one): Since leaves it.
        case existing
        /// The previous occurrence of the same series that has a space.
        case series
        /// The single space most of the participants (not the owner) have.
        case participants
        /// The space of the meeting's calendar.
        case calendar
    }
    public struct Result: Equatable, Sendable {
        public let spaceID: UUID
        public let rule: Rule
    }
    /// nil: no rule matched, the card stays in the Inbox. `card` is the meeting's
    /// card: its linked recording, else the meeting id.
    public static func resolve(_ meeting: CalendarMeeting, card: UUID, in db: Database) throws -> Result? {
        try resolve(Target(id: meeting.id, series: meeting.calendarItemExternalID, start: meeting.start, calendarID: meeting.calendarID), card: card, in: db)
    }
    /// The meeting columns the rules read.
    struct Target: Sendable {
        let id: UUID, series: String, start: String, calendarID: String
        init(id: UUID, series: String, start: String, calendarID: String) { self.id = id; self.series = series; self.start = start; self.calendarID = calendarID }
        init?(_ row: Row) {
            guard let id = UUID(uuidString: row["id"]) else { return nil }
            self.init(id: id, series: row["calendarItemExternalID"], start: row["start"], calendarID: row["calendarID"])
        }
    }
    /// `repeated`: the series ids with more than one stored meeting, when the caller knows them
    /// (the history pass): the series rule is skipped for the rest without scanning `meetings`.
    static func resolve(_ meeting: Target, card: UUID, repeated: Set<String>? = nil, in db: Database) throws -> Result? {
        if let row = try AppDatabase.cardSpace(card, in: db) { return Result(spaceID: row.spaceID, rule: .existing) }
        // (a) The nearest earlier occurrence whose card has a space. Its card is the
        // linked recording when there is one (every past occurrence on a real base is).
        if !meeting.series.isEmpty, repeated?.contains(meeting.series) ?? true, let raw = try String.fetchOne(db, sql: """
            SELECT cs.spaceID FROM meetings m
            JOIN cardSpaces cs ON cs.cardID = \(AppDatabase.primaryMeetingCardSQL)
            WHERE m.calendarItemExternalID = ? AND m.id <> ? AND m.start < ?
            ORDER BY m.start DESC LIMIT 1
            """, arguments: [meeting.series, meeting.id.uuidString, meeting.start]), let id = UUID(uuidString: raw) {
            return Result(spaceID: id, rule: .series)
        }
        // (b) Participants' spaces (meetingPeople never holds the owner; declined guests do
        // not count): a strict leader only.
        let people = try String.fetchAll(db, sql: "SELECT personID FROM meetingPeople WHERE meetingID = ? AND declined = 0", arguments: [meeting.id.uuidString])
            .compactMap(UUID.init(uuidString:))
        let spaces = try people.compactMap { try AppDatabase.personSpace($0, before: meeting.start, excluding: meeting.id, in: db)?.spaceID }
        if let id = AppDatabase.leader(spaces) { return Result(spaceID: id, rule: .participants) }
        // (c) The calendar's space.
        if let raw = try String.fetchOne(db, sql: "SELECT spaceID FROM calendarSpaces WHERE calendarID = ?", arguments: [meeting.calendarID]),
           let id = UUID(uuidString: raw) { return Result(spaceID: id, rule: .calendar) }
        return nil
    }
    /// Resolves and writes the result as `source = rule`; returns what was decided.
    @discardableResult
    static func place(_ meeting: Target, card: UUID, repeated: Set<String>? = nil, at date: Date, in db: Database) throws -> Result? {
        guard let result = try resolve(meeting, card: card, repeated: repeated, in: db) else { return nil }
        if result.rule != .existing {
            try db.execute(sql: "INSERT OR IGNORE INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES (?, ?, 'rule', ?)",
                           arguments: [card.uuidString, result.spaceID.uuidString, AppDatabase.timestamp(date)])
        }
        return result
    }
    /// The stored meeting's cards (each linked recording, else the meeting itself) without a
    /// space row; `meeting` nil lists every meeting, oldest first.
    static func unplaced(_ meeting: UUID?, in db: Database) throws -> [(target: Target, card: UUID)] {
        try Row.fetchAll(db, sql: """
            SELECT m.id, m.calendarItemExternalID, m.start, m.calendarID, COALESCE(l.noteID, m.id) AS card
            FROM meetings m LEFT JOIN noteMeetings l ON l.meetingID = m.id
            WHERE \(meeting == nil ? "1" : "m.id = ?")
              AND NOT EXISTS (SELECT 1 FROM cardSpaces cs WHERE cs.cardID = COALESCE(l.noteID, m.id))
            ORDER BY m.start, m.id, l.rowid
            """, arguments: StatementArguments(meeting.map { [$0.uuidString] } ?? [])).compactMap { row in
            guard let target = Target(row), let card = UUID(uuidString: row["card"]) else { return nil }
            return (target, card)
        }
    }
    /// Every card of this stored meeting that has no space yet.
    static func place(meetingID: UUID, at date: Date, in db: Database) throws {
        for item in try unplaced(meetingID, in: db) { try place(item.target, card: item.card, at: date, in: db) }
    }
    /// The work of the history pass: unplaced cards oldest first, and the series with more than one meeting.
    static func history(in db: Database) throws -> (items: [(target: Target, card: UUID)], repeated: Set<String>) {
        (try unplaced(nil, in: db),
         Set(try String.fetchAll(db, sql: "SELECT calendarItemExternalID FROM meetings WHERE calendarItemExternalID <> '' GROUP BY 1 HAVING count(*) > 1")))
    }
}

extension AppDatabase {
    /// `N5`: one-time passes are recorded in the database itself, so a restored or replaced
    /// database runs a pass it never had, and a database that had it never runs it again.
    static let spacesHistoryMarker = "spacesHistoryPlaced"
    static func createDatabaseMarkers(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE databaseMarkers (
                name TEXT PRIMARY KEY NOT NULL,
                createdAt TEXT NOT NULL
            ) STRICT;
            """)
        // A new database has no history: its cards are placed as they arrive.
        let empty = try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM meetings) + (SELECT count(*) FROM notes)") == 0
        if empty { try setMarker(spacesHistoryMarker, in: db) }
    }
    static func hasMarker(_ name: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM databaseMarkers WHERE name = ?)", arguments: [name]) ?? false
    }
    static func setMarker(_ name: String, in db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO databaseMarkers(name, createdAt) VALUES (?, ?)", arguments: [name, timestamp(Date())])
    }
    /// The history pass, unless this database already had it. Returns nil when it had;
    /// a failed pass leaves no marker and runs again at the next launch.
    public func placeHistoryOnce(at date: Date = Date()) async throws -> Int? {
        guard !(try await writer.read { try Self.hasMarker(Self.spacesHistoryMarker, in: $0) }) else { return nil }
        let placed = try await placeUnplacedMeetings(at: date)
        try await writer.write { try Self.setMarker(Self.spacesHistoryMarker, in: $0) }
        return placed
    }

    /// One pass over the stored history (v20 left every card in the Inbox), run once at
    /// launch. Oldest first, so a placed occurrence or a person's placed meetings place the next
    /// one. Writes in short transactions (`chunk` cards each) so the owner's writes and the
    /// calendar pass never wait long; each card is resolved again inside its transaction, so a
    /// choice made meanwhile wins. Idempotent; cards no rule places stay in the Inbox.
    /// Returns how many cards it placed.
    @discardableResult
    public func placeUnplacedMeetings(at date: Date = Date(), chunk: Int = 200) async throws -> Int {
        let work = try await writer.read { db in try SpacePlacement.history(in: db) }
        let items = work.items.map { (target: $0.target, card: $0.card) }, repeated = work.repeated
        var placed = 0
        for start in stride(from: 0, to: items.count, by: max(1, chunk)) {
            let slice = Array(items[start..<min(start + max(1, chunk), items.count)])
            placed += try await writer.write { db in
                var count = 0
                for item in slice {
                    if let result = try SpacePlacement.place(item.target, card: item.card, repeated: repeated, at: date, in: db),
                       result.rule != .existing { count += 1 }
                }
                return count
            }
        }
        return placed
    }
}

extension CardTextTable {
    /// The space row follows the card. When the destination (the recording) has
    /// no row, the meeting's row moves; when both have one, the stronger source stays
    /// (owner > agent > rule); when the meeting has none but another recording of the
    /// same meeting has one, the new recording takes that one. Only the owner's own
    /// choice keeps a calendar-only card alive (losing attendees must not drop
    /// where the owner filed it); agent and rule rows do not. Erased with its card.
    static let spaces = CardTextTable(name: "cardSpaces", move: { db, from, to in
        let source = try AppDatabase.cardSpace(from, in: db), target = try AppDatabase.cardSpace(to, in: db)
        switch (source, target) {
        case let (source?, nil):
            try db.execute(sql: "UPDATE cardSpaces SET cardID = ? WHERE cardID = ?", arguments: [to.uuidString, source.cardID.uuidString])
        case let (source?, target?):
            if source.source > target.source {
                try db.execute(sql: "DELETE FROM cardSpaces WHERE cardID = ?", arguments: [to.uuidString])
                try db.execute(sql: "UPDATE cardSpaces SET cardID = ? WHERE cardID = ?", arguments: [to.uuidString, from.uuidString])
            } else {
                try db.execute(sql: "DELETE FROM cardSpaces WHERE cardID = ?", arguments: [from.uuidString])
            }
        case (nil, nil):
            try db.execute(sql: """
                INSERT OR IGNORE INTO cardSpaces(cardID, spaceID, source, updatedAt)
                SELECT ?, cs.spaceID, cs.source, cs.updatedAt FROM noteMeetings l JOIN cardSpaces cs ON cs.cardID = l.noteID
                WHERE l.meetingID = ? AND l.noteID <> ? ORDER BY l.rowid LIMIT 1
                """, arguments: [to.uuidString, from.uuidString, to.uuidString])
        case (nil, _?): break
        }
        if try AppDatabase.cardProposal(to, in: db) == nil {
            try db.execute(sql: "UPDATE cardSpaceProposals SET cardID = ? WHERE cardID = ?", arguments: [to.uuidString, from.uuidString])
        } else {
            try db.execute(sql: "DELETE FROM cardSpaceProposals WHERE cardID = ?", arguments: [from.uuidString])
        }
    }, erasingDocuments: { db, id in
        try db.execute(sql: "DELETE FROM cardSpaces WHERE cardID = ?", arguments: [id.uuidString])
        try db.execute(sql: "DELETE FROM cardSpaceProposals WHERE cardID = ?", arguments: [id.uuidString])
        return []
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM cardSpaces WHERE cardID = ? AND source = 'owner')", arguments: [id.uuidString]) ?? false
    }, eraseAll: { db in
        try db.execute(sql: "DELETE FROM cardSpaces; DELETE FROM cardSpaceProposals")
    })
}

private extension String {
    var nilIfBlank: String? { isEmpty ? nil : self }
}

/// `list_meetings(space)`: one space, or the Inbox (cards without a space).
public enum SpaceFilter: Equatable, Sendable {
    case inbox
    case space(UUID)
}
