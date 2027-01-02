import Foundation
import GRDB

// Since Companies data layer. A company is a row in
// `companies` with zero or more email domains in `companyDomains`; a person links
// to one company (`people.companyID`). Since links people by their work domain
// until the owner or an agent chooses or removes a company by hand
// (`people.companyManual = 1`). Labels replace the four fixed person types.
// The app and the agent socket write through the same functions here.

/// Email domains: the work domain of an address and the bundled personal list.
public enum CompanyDomain {
    /// npm free-email-domains 1.16.8 (MIT), one domain per line; see Licenses/SOURCES.md.
    static let personal: Set<String> = {
        guard let url = Bundle.module.url(forResource: "free-email-domains", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }()
    /// The part after `@` of a normalized address; subdomains are kept as they are.
    public static func of(email: String) -> String? {
        let email = PersonEmail.normalize(email)
        guard PersonEmail.isValid(email), let domain = email.split(separator: "@").last else { return nil }
        return String(domain)
    }
    public static func isPersonal(_ domain: String) -> Bool { personal.contains(domain.lowercased()) }
    /// A domain that links people to a company: valid, a person's address, not a personal mailbox.
    public static func work(email: String) -> String? {
        let normalized = PersonEmail.normalize(email)
        guard PersonEmail.visible(normalized) != nil, PersonEmail.isPerson(normalized),
              let domain = of(email: normalized), !isPersonal(domain) else { return nil }
        return domain
    }
    /// «acme.com» from «Acme.com», «@acme.com», «https://www.acme.com/about»; nil when it is no domain.
    public static func normalize(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where value.hasPrefix(scheme) { value = String(value.dropFirst(scheme.count)) }
        if let slash = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { value = String(value[..<slash]) }
        if value.hasPrefix("@") { value.removeFirst() }
        if value.hasPrefix("www.") { value = String(value.dropFirst(4)) }
        while value.hasSuffix(".") { value.removeLast() }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard value.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0 == "-" || $0.isLetter || $0.isNumber }
        }) else { return nil }
        return value
    }
}

enum CompanyFieldLimit {
    static let name = 200
    static let description = 500
    static let domains = 20
}

public struct CompanyRecord: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    /// "" until the owner or an agent names it; the first domain is shown instead.
    public let name: String
    public let description: String
    /// Created by the automatic link; any manual edit clears it. An automatic
    /// company without people is removed by the next linking pass.
    public let auto: Bool
    /// In the order they were added; the company page edits the first one.
    public let domains: [String]
    public let createdAt: String
    public let updatedAt: String
    /// The owner's or agent's image (PNG from `PersonPhoto.logo`); wins over the favicon.
    public internal(set) var logo: Data? = nil
    public var hasLogo: Bool { logo != nil }
    /// The name, or the first domain while unnamed.
    public var displayName: String { name.isEmpty ? (domains.first ?? "") : name }
}

/// A person label from Settings › Labels (Team, Client, Partner, Personal by default).
public struct LabelRecord: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    /// A curated Lucide name (the `update_meeting` catalog).
    public let icon: String
    /// A preset (`green`) or `#rrggbb`, as `update_meeting` iconColor.
    public let color: String
    public let position: Int
}

/// A company with its people and the shared meeting count: the
/// distinct counted feed cards where at least one of its people did not decline.
public struct CompanySummary: Equatable, Sendable, Identifiable {
    public let company: CompanyRecord
    public let own: Bool
    /// The company's people, most meetings first, then by name.
    public let people: [PersonSummary]
    public let meetingsCount: Int
    public let lastMeetingAt: String?
    public var id: UUID { company.id }
}

/// Company fields to change; nil leaves a field unchanged, "" clears it.
public struct CompanyChanges: Equatable, Sendable {
    public var name: String?
    public var description: String?
    public var addDomains: [String]
    public var removeDomains: [String]
    public var logo: CompanyLogoChange?
    public init(name: String? = nil, description: String? = nil, addDomains: [String] = [], removeDomains: [String] = [],
                logo: CompanyLogoChange? = nil) {
        self.name = name; self.description = description; self.addDomains = addDomains; self.removeDomains = removeDomains; self.logo = logo
    }
    var isEmpty: Bool { name == nil && description == nil && addDomains.isEmpty && removeDomains.isEmpty && logo == nil }
}

public enum CompanyLogoChange: Equatable, Sendable {
    /// PNG from `PersonPhoto.logo`.
    case set(Data)
    /// Back to the site favicon, else the letter.
    case remove
}

/// The company a write gives a person. Any of these is a manual choice.
public enum PersonCompanyChange: Equatable, Sendable {
    /// No company; automatic linking stays off for this person.
    case none
    case id(UUID)
    /// The agent rule: the one company with this exact name (case-insensitive),
    /// else a new company without domains; namesakes return `ambiguous`.
    case named(String)
    /// The owner's «Create company “…”»: always a new company.
    case create(String)
    /// save_person `company`: "" clears, a UUID links by id, other text by name.
    static func parse(_ raw: String) -> Self {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .none }
        if let id = UUID(uuidString: value) { return .id(id) }
        return .named(value)
    }
}

/// The label a write gives a person.
public enum PersonLabelChange: Equatable, Sendable {
    case none
    case id(UUID)
    /// Exact name, case-insensitive; an unknown name lists the labels.
    case named(String)
    static func parse(_ raw: String) -> Self {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .none }
        if let id = UUID(uuidString: value) { return .id(id) }
        return .named(value)
    }
}

public enum CompanyError: LocalizedError, Equatable {
    case notFound
    case domainTaken(domain: String, company: UUID)
    case hasPeople(Int)
    case ambiguous([CompanyRecord])
    case invalid(String)
    case labelNotFound([String])
    case labelTaken(String)
    case logo(String)
    /// Another company already has this name (case-insensitive).
    case nameTaken(String, UUID)
    public var code: String {
        switch self {
        case .notFound: return "company_not_found"
        case .domainTaken: return "domain_taken"
        case .hasPeople: return "has_people"
        case .ambiguous: return "ambiguous"
        case .invalid: return "invalid_request"
        case .labelNotFound: return "label_not_found"
        case .labelTaken: return "label_taken"
        case .logo: return "invalid_logo"
        case .nameTaken: return "company_name_taken"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: return "Company not found. Find it with list_companies and pass an id, domain or exact name."
        case .domainTaken(let domain, let company):
            return "The domain \(domain) belongs to another company (\(company.uuidString)). Merge the companies with merge_companies or remove the domain there."
        case .hasPeople(let count): return "This company has \(count) people: only a company without people can be deleted. Move them with save_person company or merge the companies."
        case .invalid(let message): return message
        case .ambiguous(let companies):
            return "\(companies.count) companies have this name. Pass one of these ids: " + companies.map {
                $0.id.uuidString + ($0.domains.isEmpty ? "" : ", " + $0.domains.joined(separator: " "))
            }.joined(separator: "; ")
        case .labelNotFound(let names):
            return "No such label. Labels: " + (names.isEmpty ? "none (the owner adds them in Settings › Labels)" : names.joined(separator: ", "))
                + ". An empty string clears the label; agents never create labels."
        case .labelTaken(let name): return "A label named “\(name)” already exists."
        case .logo(let message): return "Logo not accepted: \(message)"
        case .nameTaken(let name, let company):
            return "A company named “\(name)” already exists (\(company.uuidString)). Change that company by id with save_company, or merge with merge_companies."
        }
    }
}

extension AppDatabase {
    static let labelNamespace = UUID(uuidString: "0A930C17-C918-531F-87AA-B8FB49FC0115")!
    /// Default labels (the orange one is «Friend» rather than «Personal» to avoid colliding with a seeded space:
    /// «Personal» is also the seeded space, and both sit side by side on the person page).
    static let defaultLabels: [(name: String, type: String, icon: String, color: String)] = [
        ("Team", "team", "users", "green"), ("Client", "client", "briefcase", "blue"),
        ("Partner", "partner", "handshake", "purple"), ("Friend", "personal", "user", "#e78f41")
    ]

    // MARK: Migration

    static func registerCompaniesMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v14-companies") { db in
            // Forward only. The free-text company and the fixed type move into
            // records; the old columns are dropped once nothing is lost.
            try db.execute(sql: """
                CREATE TABLE companies (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    auto INTEGER NOT NULL DEFAULT 0,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE companyDomains (
                    domain TEXT PRIMARY KEY NOT NULL,
                    companyID TEXT NOT NULL
                ) STRICT;
                CREATE INDEX companyDomains_company ON companyDomains(companyID);
                CREATE TABLE labels (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    icon TEXT NOT NULL,
                    color TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                ALTER TABLE people ADD COLUMN companyID TEXT;
                ALTER TABLE people ADD COLUMN companyManual INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE people ADD COLUMN labelID TEXT;
                CREATE INDEX people_company ON people(companyID);
                """)
            let stamp = timestamp(Date())
            for (position, label) in defaultLabels.enumerated() {
                let id = uuidV5(namespace: labelNamespace, name: label.type).uuidString
                try db.execute(sql: "INSERT INTO labels(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?, ?, ?)",
                               arguments: [id, label.name, label.icon, label.color, position, stamp, stamp])
                try db.execute(sql: "UPDATE people SET labelID = ? WHERE type = ?", arguments: [id, label.type])
            }
            try migrateCompanyText(at: stamp, in: db)
            try db.execute(sql: "ALTER TABLE people DROP COLUMN type; ALTER TABLE people DROP COLUMN company;")
        }
        migrator.registerMigration("v15-company-logos") { db in
            // Forward only, starts empty. A company's own image (PNG, 256 px) wins
            // over the site favicon; like personPhotos, one row per company.
            try db.execute(sql: """
                CREATE TABLE companyLogos (
                    companyID TEXT PRIMARY KEY NOT NULL,
                    image BLOB NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                """)
        }
    }
    /// Companies by the work domains of existing people, named by the most frequent
    /// non-empty text among them; a person whose text differs from their domain's
    /// company, or whose address is personal, keeps the text as a company by name.
    private static func migrateCompanyText(at stamp: String, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT id, email, company FROM people ORDER BY email")
        var byDomain: [String: [(id: String, text: String)]] = [:]
        var leftover: [(id: String, text: String)] = []
        for row in rows {
            let id: String = row["id"], email: String = row["email"]
            let text = (row["company"] as String).trimmingCharacters(in: .whitespacesAndNewlines)
            if let domain = CompanyDomain.work(email: email) { byDomain[domain, default: []].append((id, text)) }
            else if !text.isEmpty { leftover.append((id, text)) }
        }
        var named: [(id: String, name: String)] = []
        func companyNamed(_ name: String) throws -> String {
            if let found = named.first(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) { return found.id }
            let id = UUID().uuidString
            try db.execute(sql: "INSERT INTO companies(id, name, auto, createdAt, updatedAt) VALUES (?, ?, 0, ?, ?)", arguments: [id, name, stamp, stamp])
            named.append((id, name))
            return id
        }
        var manual: [(id: String, text: String)] = []
        for domain in byDomain.keys.sorted() {
            let people = byDomain[domain]!
            var counts: [String: Int] = [:]
            for person in people where !person.text.isEmpty { counts[person.text, default: 0] += 1 }
            let name = counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key ?? ""
            let company = UUID().uuidString
            try db.execute(sql: "INSERT INTO companies(id, name, auto, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                           arguments: [company, name, name.isEmpty, stamp, stamp])
            try db.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [domain, company])
            if !name.isEmpty { named.append((company, name)) }
            for person in people {
                if person.text.isEmpty || person.text.compare(name, options: .caseInsensitive) == .orderedSame {
                    try db.execute(sql: "UPDATE people SET companyID = ? WHERE id = ?", arguments: [company, person.id])
                } else {
                    manual.append(person)
                }
            }
        }
        for person in manual + leftover {
            try db.execute(sql: "UPDATE people SET companyID = ?, companyManual = 1 WHERE id = ?", arguments: [try companyNamed(person.text), person.id])
        }
    }

    // MARK: Reads (app and helper)

    public func companies() throws -> [CompanyRecord] { try writer.read(Self.allCompanies) }
    public func company(_ id: UUID) throws -> CompanyRecord? { try writer.read { try Self.company(id, in: $0) } }
    public func labels() throws -> [LabelRecord] { try writer.read(Self.allLabels) }
    /// Every company with people and meeting counts (the Companies list and `list_companies`).
    public func companySummaries(now: Date = Date(), disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                                 timeZone: TimeZone = .current) throws -> [CompanySummary] {
        try writer.read { try Self.companySummaries(in: $0, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone) }
    }
    /// The company page feed: counted cards of its people, newest first.
    public func companyMeetings(_ id: UUID, now: Date = Date(), disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                                timeZone: TimeZone = .current) throws -> [MeetingCard] {
        try writer.read { db in
            try Self.peopleCards(Set(try Self.companyPeopleIDs(id, in: db)), in: db, now: now, disabledIDs: disabledIDs,
                                 firstLaunch: firstLaunch, timeZone: timeZone)
        }
    }

    // MARK: Observation (app)

    /// Companies, labels and the owner's domains: small tables, always observed.
    @MainActor func observeDirectory(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                     onChange: @escaping @MainActor @Sendable (PeopleDirectory) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.directory) { try PeopleDirectory.load(in: $0) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// The Companies list with counts; started only while the list is open.
    @MainActor func observeCompanySummaries(now: @escaping @Sendable () -> Date, disabledIDs: Set<String>, firstLaunch: Date?, timeZone: TimeZone,
                                            onError: @escaping @MainActor @Sendable (Error) -> Void,
                                            onChange: @escaping @MainActor @Sendable ([CompanySummary]) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.companyCounts) { db in
            try Self.companySummaries(in: db, now: now(), disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        }.removeDuplicates().start(in: writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
    }
    /// The open company page: its summary (people with counts) and feed.
    @MainActor func observeCompanyPage(_ id: UUID, now: @escaping @Sendable () -> Date, disabledIDs: Set<String>, firstLaunch: Date?, timeZone: TimeZone,
                                       onError: @escaping @MainActor @Sendable (Error) -> Void,
                                       onChange: @escaping @MainActor @Sendable (CompanyPageData?) -> Void) -> AnyDatabaseCancellable {
        ObservedRegion.observation(ObservedRegion.companyCounts) { db -> CompanyPageData? in
            try Self.companyPage(id, in: db, now: now(), disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        }.removeDuplicates().start(in: writer, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
    }

    // MARK: Writes (app and socket)

    /// Creates a company (manual) with a name and/or domains; links people of those domains.
    @discardableResult
    public func createCompany(name: String, description: String = "", domains: [String] = [], logo: Data? = nil,
                              at date: Date = Date(), id: UUID = UUID()) throws -> CompanyRecord {
        let name = try Self.text(name, "name", limit: CompanyFieldLimit.name)
        let description = try Self.text(description, "description", limit: CompanyFieldLimit.description)
        let domains = try Self.validatedDomains(domains)
        guard !name.isEmpty || !domains.isEmpty else { throw CompanyError.invalid("Pass name or at least one domain in domains.") }
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            if !name.isEmpty { try Self.ensureNameFree(name, for: id, in: db) }
            for domain in domains { try Self.ensureFree(domain, for: id, in: db) }
            let stamp = Self.timestamp(date)
            try db.execute(sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, ?, ?, 0, ?, ?)",
                           arguments: [id.uuidString, name, description, stamp, stamp])
            var stampedFields: [String] = trackSync ? ["auto", "createdAt"] : []
            if trackSync && !name.isEmpty { stampedFields.append("name") }
            if trackSync && !description.isEmpty { stampedFields.append("description") }
            for domain in domains {
                try db.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [domain, id.uuidString])
                if trackSync {
                    stampedFields.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "domain"))
                    stampedFields.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "position"))
                }
            }
            if let logo {
                try Self.writeLogo(.set(logo), for: id, stamp: stamp, in: db)
                if trackSync { stampedFields.append("logo") }
            }
            if trackSync {
                try ItemSyncStore.replaceCompanyDomainClaims(domains, for: id.uuidString, in: db)
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.company, id: id.uuidString, fields: stampedFields, at: date, in: db)
            }
            try Self.linkCompanies(
                in: db,
                at: date,
                syncTracking: trackSync,
                createMissingAutoCompanies: .none,
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: Set(domains),
                    domainsWithChangedClaims: Set(domains),
                    companyIDs: [id.uuidString]
                )
            )
            return try Self.company(id, in: db)!
        }
    }
    /// Partial update; any change makes the company manual. Removing a domain keeps its people.
    @discardableResult
    public func updateCompany(_ id: UUID, _ changes: CompanyChanges, at date: Date = Date()) throws -> CompanyRecord {
        let name = try changes.name.map { try Self.text($0, "name", limit: CompanyFieldLimit.name) }
        let description = try changes.description.map { try Self.text($0, "description", limit: CompanyFieldLimit.description) }
        let add = try Self.validatedDomains(changes.addDomains)
        let remove = Set(changes.removeDomains.compactMap(CompanyDomain.normalize))
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let old = try Self.company(id, in: db) else { throw CompanyError.notFound }
            let previousAccountHash: String = trackSync
                ? (try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.company, id.uuidString]
                ) ?? "")
                : ""
            let scopeAccount: String = trackSync
                ? try ItemSyncStore.resolveActiveOrLastItemSyncAccount(in: db)
                : ""
            let isForeignCard = trackSync
                && !ItemSyncStore.itemBelongsToActiveAccount(previousAccountHash, activeAccount: scopeAccount)
            if let name, !name.isEmpty, name.compare(old.name, options: .caseInsensitive) != .orderedSame {
                try Self.ensureNameFree(name, for: id, in: db)
            }
            let existingClaimed = trackSync
                ? try ItemSyncStore.loadEffectiveClaimedCompanyDomains(for: id.uuidString, activeDomains: old.domains, in: db)
                : old.domains
            for domain in add where !existingClaimed.contains(domain) { try Self.ensureFree(domain, for: id, in: db) }
            let domains = old.domains.filter { !remove.contains($0) } + add.filter { !old.domains.contains($0) && !remove.contains($0) }
            let nextClaimed = existingClaimed.filter { !remove.contains($0) } + add.filter { !existingClaimed.contains($0) && !remove.contains($0) }
            guard !(name ?? old.name).isEmpty || !domains.isEmpty || !nextClaimed.isEmpty else {
                throw CompanyError.invalid("A company without domains needs a name.")
            }
            guard max(domains.count, nextClaimed.count) <= CompanyFieldLimit.domains else { throw CompanyError.invalid("A company has at most \(CompanyFieldLimit.domains) domains.") }
            var touched = false
            var stampedFields: [String] = []
            var removedStampPrefixes: [String] = []
            for domain in remove where existingClaimed.contains(domain) {
                try db.execute(
                    sql: "DELETE FROM companyDomains WHERE companyID = ? AND (domain = ? OR domain = ?)",
                    arguments: [id.uuidString, domain, "www." + domain]
                )
                touched = true
                if trackSync {
                    removedStampPrefixes.append(ItemSyncStore.childStampPrefix("domains", rowID: domain))
                }
            }
            for domain in add where !existingClaimed.contains(domain) && !remove.contains(domain) {
                try db.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [domain, id.uuidString]); touched = true
                if trackSync {
                    stampedFields.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "domain"))
                    stampedFields.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "position"))
                }
            }
            if trackSync && nextClaimed != existingClaimed {
                try ItemSyncStore.replaceCompanyDomainClaims(nextClaimed, for: id.uuidString, in: db)
            }
            if let logo = changes.logo, try Self.writeLogo(logo, for: id, stamp: Self.timestamp(date), in: db) {
                touched = true
                if trackSync { stampedFields.append("logo") }
            }
            var sets: [String] = [], values: [DatabaseValueConvertible] = []
            if let name, name != old.name { sets.append("name = ?"); values.append(name); if trackSync { stampedFields.append("name") } }
            if let description, description != old.description { sets.append("description = ?"); values.append(description); if trackSync { stampedFields.append("description") } }
            let didChange = touched || !sets.isEmpty || old.auto
            if didChange {
                if trackSync && old.auto { stampedFields.append("auto") }
                try db.execute(sql: "UPDATE companies SET " + (sets.map { $0 + ", " }.joined()) + "auto = 0, updatedAt = ? WHERE id = ?",
                               arguments: StatementArguments(values + [Self.timestamp(date), id.uuidString]))
                if trackSync {
                    if !removedStampPrefixes.isEmpty {
                        try Self.pruneSyncItemFieldStamps(kind: ItemSyncKind.company, id: id.uuidString, prefixes: removedStampPrefixes, in: db)
                    }
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.company, id: id.uuidString, fields: stampedFields, at: date, in: db)
                }
            } else if isForeignCard {
                return old
            }

            let preEffectiveClaimed = Set(existingClaimed).union(old.domains.compactMap(CompanyDomain.normalize))
            let addedDomains = Set(add.filter { !existingClaimed.contains($0) && !remove.contains($0) })
            let removedDomains = Set(remove.filter { preEffectiveClaimed.contains($0) })
            let droppedAnyDomain = !removedDomains.isEmpty
            let allClaimedDomains = preEffectiveClaimed.union(nextClaimed)

            let domainsToReconcile: Set<String>
            let changedClaimDomains: Set<String>
            if isForeignCard {
                let newAccountHash: String = try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.company, id.uuidString]
                ) ?? ""
                let reboundToActiveAccount = !previousAccountHash.isEmpty
                    && !newAccountHash.isEmpty
                    && previousAccountHash != newAccountHash
                domainsToReconcile = reboundToActiveAccount ? allClaimedDomains : addedDomains.union(removedDomains)
                changedClaimDomains = domainsToReconcile
            } else {
                let resavedDomains = Set(add.filter { !remove.contains($0) })
                domainsToReconcile = allClaimedDomains
                changedClaimDomains = resavedDomains.union(removedDomains).union(old.auto ? allClaimedDomains : [])
            }

            if !isForeignCard || !domainsToReconcile.isEmpty {
                let directAffectedPeople: Set<String> = (trackSync && droppedAnyDomain)
                    ? Set(try String.fetchAll(db, sql: "SELECT id FROM people WHERE companyID = ? AND companyManual = 0", arguments: [id.uuidString]))
                    : []
                try Self.linkCompanies(
                    in: db,
                    at: date,
                    syncTracking: trackSync,
                    createMissingAutoCompanies: .none,
                    scope: ItemSyncStore.CompanyReconcileScope(
                        domains: domainsToReconcile,
                        domainsWithChangedClaims: changedClaimDomains,
                        companyIDs: [id.uuidString],
                        personIDs: directAffectedPeople,
                        companiesWithDroppedDomains: droppedAnyDomain ? [id.uuidString] : []
                    ),
                    foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                        directCompanyIDs: [id.uuidString],
                        directPersonIDs: directAffectedPeople
                    )
                )
            }
            return try Self.company(id, in: db)!
        }
    }
    /// `from` joins `into`: its domains and people move, its name/description fill
    /// empty ones of `into`, then `from` is deleted. One transaction.
    @discardableResult
    public func mergeCompanies(into: UUID, from: UUID, at date: Date = Date()) throws -> CompanyRecord {
        guard into != from else { throw CompanyError.invalid("into and from must be different companies.") }
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let target = try Self.company(into, in: db), let source = try Self.company(from, in: db) else { throw CompanyError.notFound }
            let targetPreviousAccountHash: String = trackSync
                ? (try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.company, into.uuidString]
                ) ?? "")
                : ""
            let movedManualPeople = trackSync
                ? try String.fetchAll(db, sql: "SELECT id FROM people WHERE companyID = ? AND companyManual = 1", arguments: [from.uuidString])
                : []
            let movedAutoPeople = trackSync
                ? try String.fetchAll(db, sql: "SELECT id FROM people WHERE companyID = ? AND companyManual = 0", arguments: [from.uuidString])
                : []
            let targetClaimed = trackSync
                ? try ItemSyncStore.loadEffectiveClaimedCompanyDomains(for: into.uuidString, activeDomains: target.domains, in: db)
                : target.domains
            let movedDomains = trackSync
                ? try ItemSyncStore.loadEffectiveClaimedCompanyDomains(for: from.uuidString, activeDomains: source.domains, in: db)
                : source.domains
            let combinedClaimed = targetClaimed + movedDomains.filter { !targetClaimed.contains($0) }
            let visibleTargetDomains = target.domains + source.domains.filter { !target.domains.contains($0) }
            try db.execute(sql: "UPDATE companyDomains SET companyID = ? WHERE companyID = ?", arguments: [into.uuidString, from.uuidString])
            if trackSync {
                // Only update already-manual people directly (and stamp their manual choice).
                // Non-manual people are reassigned by reconciliation inside the apply guard so
                // merging on one Mac never stamps `companyID` and overwrites a peer's manual choice.
                if !movedManualPeople.isEmpty {
                    try db.execute(sql: "UPDATE people SET companyID = ? WHERE companyID = ? AND companyManual = 1", arguments: [into.uuidString, from.uuidString])
                }
            } else {
                try db.execute(sql: "UPDATE people SET companyID = ? WHERE companyID = ?", arguments: [into.uuidString, from.uuidString])
            }
            try db.execute(sql: "UPDATE companies SET name = ?, description = ?, auto = 0, updatedAt = ? WHERE id = ?",
                           arguments: [target.name.isEmpty ? source.name : target.name,
                                       target.description.isEmpty ? source.description : target.description,
                                       Self.timestamp(date), into.uuidString])
            // The kept company's own image stays; else it takes from's.
            try db.execute(sql: "UPDATE OR IGNORE companyLogos SET companyID = ? WHERE companyID = ?", arguments: [into.uuidString, from.uuidString])
            try db.execute(sql: "DELETE FROM companyLogos WHERE companyID = ?", arguments: [from.uuidString])
            try db.execute(sql: "DELETE FROM companies WHERE id = ?", arguments: [from.uuidString])
            if trackSync {
                try ItemSyncStore.recordExplicitCompanyDeletion(id: from.uuidString, at: date, in: db)
                try ItemSyncStore.replaceCompanyDomainClaims(combinedClaimed, for: into.uuidString, in: db)
                var targetStamps = ["auto"]
                if target.name.isEmpty && !source.name.isEmpty { targetStamps.append("name") }
                if target.description.isEmpty && !source.description.isEmpty { targetStamps.append("description") }
                if !target.hasLogo && source.hasLogo { targetStamps.append("logo") }
                for domain in movedDomains {
                    targetStamps.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "domain"))
                    targetStamps.append(ItemSyncStore.childStampKey("domains", rowID: domain, field: "position"))
                }
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.company, id: into.uuidString, fields: targetStamps, at: date, in: db)
                for personID in movedManualPeople {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: personID, fields: ["companyID", "companyManual"], at: date, in: db)
                }
            }
            let targetReboundToActiveAccount: Bool
            if trackSync {
                let targetNewAccountHash: String = try String.fetchOne(
                    db.cachedStatement(sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?"),
                    arguments: [ItemSyncKind.company, into.uuidString]
                ) ?? ""
                targetReboundToActiveAccount = !targetPreviousAccountHash.isEmpty
                    && !targetNewAccountHash.isEmpty
                    && targetPreviousAccountHash != targetNewAccountHash
            } else {
                targetReboundToActiveAccount = false
            }
            let mergeAffectedDomains = Set(combinedClaimed).union(visibleTargetDomains)
            let mergeChangedClaimDomains = Set(movedDomains)
                .union(source.domains)
                .union((target.auto || targetReboundToActiveAccount) ? mergeAffectedDomains : [])
            let mergeDirectPeople = Set(movedManualPeople).union(movedAutoPeople)
            try Self.linkCompanies(
                in: db,
                at: date,
                syncTracking: trackSync,
                createMissingAutoCompanies: .none,
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: mergeAffectedDomains,
                    domainsWithChangedClaims: mergeChangedClaimDomains,
                    companyIDs: [into.uuidString, from.uuidString],
                    personIDs: mergeDirectPeople,
                    companiesWithDroppedDomains: [from.uuidString]
                ),
                foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                    directCompanyIDs: [into.uuidString, from.uuidString],
                    directPersonIDs: mergeDirectPeople
                )
            )
            return try Self.company(into, in: db)!
        }
    }
    /// Only a company without people; its domains go with it.
    public func deleteCompany(_ id: UUID) throws {
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let old = try Self.company(id, in: db) else { throw CompanyError.notFound }
            let people = try Int.fetchOne(db, sql: "SELECT count(*) FROM people WHERE companyID = ?", arguments: [id.uuidString]) ?? 0
            guard people == 0 else { throw CompanyError.hasPeople(people) }
            let removedClaimed = trackSync
                ? try ItemSyncStore.loadEffectiveClaimedCompanyDomains(for: id.uuidString, activeDomains: old.domains, in: db)
                : old.domains
            try db.execute(sql: "DELETE FROM companyDomains WHERE companyID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM companyLogos WHERE companyID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM companies WHERE id = ?", arguments: [id.uuidString])
            if trackSync {
                let now = syncClock()
                try ItemSyncStore.recordExplicitCompanyDeletion(id: id.uuidString, at: now, in: db)
                let affectedDomains = Set(old.domains).union(removedClaimed)
                if !affectedDomains.isEmpty {
                    try Self.linkCompanies(
                        in: db,
                        at: now,
                        syncTracking: true,
                        createMissingAutoCompanies: .none,
                        scope: ItemSyncStore.CompanyReconcileScope(
                            domains: affectedDomains,
                            domainsWithChangedClaims: affectedDomains,
                            companyIDs: [id.uuidString],
                            companiesWithDroppedDomains: [id.uuidString]
                        ),
                        foreignTargets: ItemSyncStore.LocalActionForeignTargets(
                            directCompanyIDs: [id.uuidString]
                        )
                    )
                }
            }
        }
    }
    /// Sets or removes the company's own image; true when a row changed.
    @discardableResult
    static func writeLogo(_ change: CompanyLogoChange, for id: UUID, stamp: String, in db: Database) throws -> Bool {
        switch change {
        case .set(let data):
            if let existing = try Data.fetchOne(db, sql: "SELECT image FROM companyLogos WHERE companyID = ?", arguments: [id.uuidString]),
               existing == data {
                return false
            }
            try db.execute(sql: """
                INSERT INTO companyLogos(companyID, image, updatedAt) VALUES (?, ?, ?)
                ON CONFLICT(companyID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt
                """, arguments: [id.uuidString, data, stamp])
            return true
        case .remove:
            try db.execute(sql: "DELETE FROM companyLogos WHERE companyID = ?", arguments: [id.uuidString])
            return db.changesCount > 0
        }
    }

    /// Adds a label at the end. Name unique without case.
    @discardableResult
    public func createLabel(name: String, icon: String = "bookmark", color: String = "gray", at date: Date = Date()) throws -> LabelRecord {
        let name = try Self.labelName(name)
        let (icon, color) = try Self.labelLook(icon: icon, color: color)
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard try Self.label(named: name, in: db) == nil else { throw CompanyError.labelTaken(name) }
            let id = UUID(), stamp = Self.timestamp(date)
            let position = (try Int.fetchOne(db, sql: "SELECT max(position) FROM labels") ?? -1) + 1
            try db.execute(sql: "INSERT INTO labels(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?, ?, ?)",
                           arguments: [id.uuidString, name, icon, color, position, stamp, stamp])
            if trackSync {
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.label, id: id.uuidString, fields: ["name", "icon", "color", "position", "createdAt"], at: date, in: db)
            }
            return try Self.allLabels(in: db).first { $0.id == id }!
        }
    }
    /// Rename and/or change the icon and color.
    @discardableResult
    public func updateLabel(_ id: UUID, name: String? = nil, icon: String? = nil, color: String? = nil, at date: Date = Date()) throws -> LabelRecord {
        let name = try name.map(Self.labelName)
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            guard let old = try Self.allLabels(in: db).first(where: { $0.id == id }) else { throw CompanyError.labelNotFound(try Self.allLabels(in: db).map(\.name)) }
            let (icon, color) = try Self.labelLook(icon: icon ?? old.icon, color: color ?? old.color)
            if let name, let other = try Self.label(named: name, in: db), other.id != id { throw CompanyError.labelTaken(other.name) }
            let newName = name ?? old.name
            try db.cachedStatement(sql: "UPDATE labels SET name = ?, icon = ?, color = ?, updatedAt = ? WHERE id = ?")
                .execute(arguments: [newName, icon, color, Self.timestamp(date), id.uuidString])
            if trackSync {
                var stampedFields: [String] = []
                if newName != old.name { stampedFields.append("name") }
                if icon != old.icon { stampedFields.append("icon") }
                if color != old.color { stampedFields.append("color") }
                try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.label, id: id.uuidString, fields: stampedFields, at: date, in: db)
            }
            return try Self.allLabels(in: db).first { $0.id == id }!
        }
    }
    /// Deletes the label and clears it from its people.
    public func deleteLabel(_ id: UUID) throws {
        try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let affectedPeople: [(id: String, email: String, companyID: String?, companyManual: Bool)] = trackSync
                ? try Row.fetchAll(db, sql: "SELECT id, email, companyID, companyManual FROM people WHERE labelID = ?", arguments: [id.uuidString]).map {
                    (id: $0["id"], email: $0["email"], companyID: $0["companyID"], companyManual: ($0["companyManual"] as Int) != 0)
                }
                : []
            try db.execute(sql: "UPDATE people SET labelID = NULL WHERE labelID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM labels WHERE id = ?", arguments: [id.uuidString])
            if trackSync {
                let now = syncClock()
                for person in affectedPeople {
                    try Self.recordSyncItemFieldStamps(kind: ItemSyncKind.person, id: person.id, fields: ["labelID"], at: now, in: db)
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

    // MARK: Linking

    /// Controls which unlinked non-manual people may create a new automatic company
    /// when no existing company owns their work domain.
    enum AutoCompanyCreationMode {
        case none
        case allUnlinked
        case emails(Set<String>)
    }

    /// Links every person without a company and without a manual choice to the
    /// company of their work domain, creating an unnamed company when none has it.
    /// Automatic companies left without people are removed. Called wherever a
    /// person or a domain appears; never touches a manual link or removal.
    static func linkCompanies(
        in db: Database,
        at date: Date = Date(),
        syncTracking: Bool = false,
        userInitiated: Bool = true,
        createMissingAutoCompanies: AutoCompanyCreationMode = .allUnlinked,
        scope: ItemSyncStore.CompanyReconcileScope? = nil,
        foreignTargets: ItemSyncStore.LocalActionForeignTargets = ItemSyncStore.LocalActionForeignTargets()
    ) throws {
        if syncTracking {
            var effectiveScope = scope ?? ItemSyncStore.CompanyReconcileScope()
            effectiveScope.createMissingAutoCompanies = createMissingAutoCompanies
            let mode: ItemSyncStore.ReconcileMode
            if userInitiated {
                mode = .localUserAction(foreignTargets)
            } else {
                let effectiveAccount = try ItemSyncStore.resolveActiveOrLastItemSyncAccount(in: db)
                mode = .backgroundSync(activeAccount: effectiveAccount)
            }
            try ItemSyncStore.reconcileCompaniesAndPeople(
                scope: effectiveScope,
                mode: mode,
                in: db,
                at: date
            )
            return
        }
        let unlinkedStmt = try db.cachedStatement(sql: "SELECT id, email FROM people WHERE companyID IS NULL AND companyManual = 0")
        let unlinkedRows = try Row.fetchAll(unlinkedStmt)
        if !unlinkedRows.isEmpty {
            var created: [String: String] = [:]
            let findDomainStmt = try db.cachedStatement(sql: "SELECT companyID FROM companyDomains WHERE domain = ?")
            let insertCompanyStmt = try db.cachedStatement(sql: "INSERT INTO companies(id, auto, createdAt, updatedAt) VALUES (?, 1, ?, ?)")
            let insertDomainStmt = try db.cachedStatement(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)")
            let updatePersonStmt = try db.cachedStatement(sql: "UPDATE people SET companyID = ? WHERE id = ?")
            let stamp = timestamp(date)
            for row in unlinkedRows {
                guard let domain = CompanyDomain.work(email: row["email"]) else { continue }
                var company = created[domain]
                if company == nil { company = try String.fetchOne(findDomainStmt, arguments: [domain]) }
                if company == nil {
                    let id = UUID().uuidString
                    try insertCompanyStmt.execute(arguments: [id, stamp, stamp])
                    try insertDomainStmt.execute(arguments: [domain, id])
                    company = id; created[domain] = id
                }
                try updatePersonStmt.execute(arguments: [company, row["id"] as String])
            }
        }
        // Query orphan IDs first so the common empty case skips DELETE statements.
        let orphanStmt = try db.cachedStatement(sql: """
            SELECT c.id FROM companies c
            WHERE c.auto = 1
              AND NOT EXISTS (SELECT 1 FROM people p WHERE p.companyID = c.id)
            """)
        let orphanIDs = try String.fetchAll(orphanStmt)
        guard !orphanIDs.isEmpty else { return }
        let deleteDomainsStmt = try db.cachedStatement(sql: "DELETE FROM companyDomains WHERE companyID = ?")
        let deleteLogosStmt = try db.cachedStatement(sql: "DELETE FROM companyLogos WHERE companyID = ?")
        let deleteCompanyStmt = try db.cachedStatement(sql: "DELETE FROM companies WHERE id = ?")
        for orphanID in orphanIDs {
            try deleteDomainsStmt.execute(arguments: [orphanID])
            try deleteLogosStmt.execute(arguments: [orphanID])
            try deleteCompanyStmt.execute(arguments: [orphanID])
        }
    }

    // MARK: Person fields (called from the People write layer)

    /// The company a change gives the person: (companyID or nil, manual = 1).
    static func resolveCompany(_ change: PersonCompanyChange, at date: Date, recordStamps: Bool, in db: Database) throws -> String? {
        switch change {
        case .none: return nil
        case .id(let id):
            guard try company(id, in: db) != nil else { throw CompanyError.notFound }
            return id.uuidString
        case .named(let raw), .create(let raw):
            let name = try text(raw, "company", limit: CompanyFieldLimit.name)
            guard !name.isEmpty else { return nil }
            if case .named = change {
                // The shown name: an unnamed company answers to its domain («trellis.example»).
                let all = try allCompanies(in: db)
                let matches = all.filter { $0.displayName.compare(name, options: .caseInsensitive) == .orderedSame }
                if matches.count == 1 { return matches[0].id.uuidString }
                if matches.count > 1 { throw CompanyError.ambiguous(matches) }
                if let domain = CompanyDomain.normalize(name), let company = all.first(where: { $0.domains.contains(domain) }) {
                    return company.id.uuidString
                }
            }
            let id = UUID().uuidString, stamp = timestamp(date)
            try db.execute(sql: "INSERT INTO companies(id, name, auto, createdAt, updatedAt) VALUES (?, ?, 0, ?, ?)", arguments: [id, name, stamp, stamp])
            if recordStamps {
                try recordSyncItemFieldStamps(kind: ItemSyncKind.company, id: id, fields: ["name", "auto", "createdAt"], at: date, in: db)
            }
            return id
        }
    }
    static func resolveLabel(_ change: PersonLabelChange, in db: Database) throws -> String? {
        switch change {
        case .none: return nil
        case .id(let id):
            let all = try allLabels(in: db)
            guard all.contains(where: { $0.id == id }) else { throw CompanyError.labelNotFound(all.map(\.name)) }
            return id.uuidString
        case .named(let name):
            guard let label = try label(named: name, in: db) else { throw CompanyError.labelNotFound(try allLabels(in: db).map(\.name)) }
            return label.id.uuidString
        }
    }

    // MARK: Helpers

    static func company(_ id: UUID, in db: Database) throws -> CompanyRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM companies WHERE id = ?", arguments: [id.uuidString]) else { return nil }
        let domains = try String.fetchAll(db, sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid", arguments: [id.uuidString])
        let logo = try Data.fetchOne(db, sql: "SELECT image FROM companyLogos WHERE companyID = ?", arguments: [id.uuidString])
        return companyRecord(row, domains: domains, logo: logo)
    }
    static func allCompanies(in db: Database) throws -> [CompanyRecord] {
        var domains: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT domain, companyID FROM companyDomains ORDER BY rowid") {
            domains[row["companyID"], default: []].append(row["domain"])
        }
        var logos: [String: Data] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT companyID, image FROM companyLogos") { logos[row["companyID"]] = row["image"] }
        return try Row.fetchAll(db, sql: "SELECT * FROM companies").compactMap { companyRecord($0, domains: domains[$0["id"]] ?? [], logo: logos[$0["id"]]) }
            .sorted { $0.displayName.lowercased() == $1.displayName.lowercased() ? $0.id.uuidString < $1.id.uuidString
                : $0.displayName.lowercased() < $1.displayName.lowercased() }
    }
    private static func companyRecord(_ row: Row, domains: [String], logo: Data?) -> CompanyRecord? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return CompanyRecord(id: id, name: row["name"], description: row["description"], auto: row["auto"], domains: domains,
                             createdAt: row["createdAt"], updatedAt: row["updatedAt"], logo: logo)
    }
    static func allLabels(in db: Database) throws -> [LabelRecord] {
        try Row.fetchAll(db, sql: "SELECT * FROM labels ORDER BY position, name COLLATE NOCASE").compactMap { row in
            guard let id = UUID(uuidString: row["id"]) else { return nil }
            return LabelRecord(id: id, name: row["name"], icon: row["icon"], color: row["color"], position: row["position"])
        }
    }
    private static func label(named name: String, in db: Database) throws -> LabelRecord? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try allLabels(in: db).first { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }
    }
    /// Work domains of the owner's addresses: a company holding one of them is the owner's own.
    static func ownDomains(in db: Database) throws -> Set<String> {
        Set(try ownerEmails(in: db).compactMap { CompanyDomain.work(email: $0) })
    }
    static func companyPeopleIDs(_ id: UUID, in db: Database) throws -> [UUID] {
        try String.fetchAll(db, sql: "SELECT id FROM people WHERE companyID = ?", arguments: [id.uuidString]).compactMap(UUID.init(uuidString:))
    }
    static func companySummaries(in db: Database, now: Date, disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                                 timeZone: TimeZone = .current) throws -> [CompanySummary] {
        let companies = try allCompanies(in: db)
        guard !companies.isEmpty else { return [] }
        let counting = try PeopleCounting(in: db, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        let own = try ownDomains(in: db)
        var members: [UUID: [PersonSummary]] = [:]
        for summary in counting.summaries { if let company = summary.person.companyID { members[company, default: []].append(summary) } }
        return companies.map { company in
            let people = (members[company.id] ?? []).sorted(by: PeopleCounting.byMeetings)
            let cards = counting.cards(for: Set(people.map(\.id)))
            return CompanySummary(company: company, own: !own.isDisjoint(with: company.domains), people: people,
                                  meetingsCount: cards.count, lastMeetingAt: cards.max { $0.date < $1.date }?.start)
        }
    }
    static func companyPage(_ id: UUID, in db: Database, now: Date, disabledIDs: Set<String> = [], firstLaunch: Date? = nil,
                            timeZone: TimeZone = .current) throws -> CompanyPageData? {
        guard let company = try company(id, in: db) else { return nil }
        let counting = try PeopleCounting(in: db, now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone,
                                          people: Set(try companyPeopleIDs(id, in: db)))
        let people = counting.summaries.sorted(by: PeopleCounting.byMeetings)
        let cards = counting.cards(for: Set(people.map(\.id)))
        let own = try ownDomains(in: db)
        return CompanyPageData(summary: CompanySummary(company: company, own: !own.isDisjoint(with: company.domains), people: people,
                                                       meetingsCount: cards.count, lastMeetingAt: cards.max { $0.date < $1.date }?.start),
                               cards: cards)
    }
    static func text(_ value: String, _ field: String, limit: Int) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.rangeOfCharacter(from: .newlines) == nil, trimmed.count <= limit else {
            throw CompanyError.invalid("\(field) must be one line of at most \(limit) characters.")
        }
        try AgentInput.check(trimmed, field: field, multiline: false)
        return trimmed
    }
    private static func validatedDomains(_ raw: [String]) throws -> [String] {
        var result: [String] = []
        for value in raw {
            guard let domain = CompanyDomain.normalize(value) else {
                throw CompanyError.invalid("“\(value)” is not a domain. Pass an email domain, like acme.com.")
            }
            guard !CompanyDomain.isPersonal(domain) else {
                throw CompanyError.invalid("\(domain) is a personal mailbox domain and doesn't identify a company. Link people by hand instead.")
            }
            if !result.contains(domain) { result.append(domain) }
        }
        guard result.count <= CompanyFieldLimit.domains else { throw CompanyError.invalid("A company has at most \(CompanyFieldLimit.domains) domains.") }
        return result
    }
    /// Names are unique without case: a repeated create or a rename onto
    /// another company's name is refused with that company's id.
    private static func ensureNameFree(_ name: String, for id: UUID, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT id, name FROM companies WHERE id <> ? AND name <> ''", arguments: [id.uuidString])
        for row in rows {
            let other: String = row["name"]
            if other.compare(name, options: .caseInsensitive) == .orderedSame, let owner = UUID(uuidString: row["id"]) {
                throw CompanyError.nameTaken(other, owner)
            }
        }
    }
    private static func ensureFree(_ domain: String, for id: UUID, in db: Database) throws {
        if let owner = try String.fetchOne(db, sql: "SELECT companyID FROM companyDomains WHERE domain = ?", arguments: [domain]),
           owner != id.uuidString, let other = UUID(uuidString: owner) {
            throw CompanyError.domainTaken(domain: domain, company: other)
        }
    }
    private static func labelName(_ raw: String) throws -> String {
        let name = try text(raw, "name", limit: 60)
        guard !name.isEmpty else { throw CompanyError.invalid("Pass the label name.") }
        return name
    }
    private static func labelLook(icon: String, color: String) throws -> (String, String) {
        guard IconCatalog.shared.containsIcon(icon) else { throw CompanyError.invalid("Pass icon: a Lucide name from the update_meeting catalog.") }
        guard let color = NoteIconColor(rawValue: color) else { throw CompanyError.invalid("Pass color: gray, slate, indigo, blue, teal, green, yellow, purple, red or #rrggbb.") }
        return (icon, color.rawValue)
    }
}

/// The company page: the company's summary and its counted cards, newest first.
public struct CompanyPageData: Equatable, Sendable {
    public let summary: CompanySummary
    public let cards: [MeetingCard]
}

/// One read of the counting inputs: who attended which meeting and the
/// counted feed cards. People and companies count through it, so a meeting with
/// three people of one company counts once for the company.
struct PeopleCounting {
    let summaries: [PersonSummary]
    private let attended: [UUID: Set<UUID>]
    private let byMeeting: [UUID: [MeetingCard]]

    init(in db: Database, now: Date, disabledIDs: Set<String>, firstLaunch: Date?, timeZone: TimeZone, people only: Set<UUID>? = nil) throws {
        var people = try AppDatabase.allPeople(in: db)
        if let only { people = people.filter { only.contains($0.id) } }
        var attended = try AppDatabase.attendedMeetings(in: db)
        if let only { attended = attended.filter { only.contains($0.key) } }
        let all = Set(attended.values.flatMap { $0 })
        let cards = all.isEmpty ? [] : PersonMeetings.cards(meetingIDs: all, in: MeetingCardResolver(snapshot: try AppDatabase.fetchMeetingSnapshot(db)).cards,
                                                           now: now, disabledIDs: disabledIDs, firstLaunch: firstLaunch, timeZone: timeZone)
        var byMeeting: [UUID: [MeetingCard]] = [:]
        for card in cards { if let meeting = card.meeting { byMeeting[meeting.id, default: []].append(card) } }
        self.attended = attended; self.byMeeting = byMeeting
        summaries = people.map { person in
            let counted = (attended[person.id] ?? []).flatMap { byMeeting[$0] ?? [] }
            let dates = counted.map { ($0.date, $0.start) }.sorted { $0.0 < $1.0 }
            return PersonSummary(person: person, meetingsCount: counted.count, firstMeetingAt: dates.first?.1, lastMeetingAt: dates.last?.1)
        }
    }
    /// Distinct counted cards where any of these people did not decline, newest first.
    func cards(for people: Set<UUID>) -> [MeetingCard] {
        var meetings = Set<UUID>()
        for person in people { meetings.formUnion(attended[person] ?? []) }
        var seen = Set<UUID>()
        return meetings.flatMap { byMeeting[$0] ?? [] }.filter { seen.insert($0.id).inserted }
            .sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
    }
    static func byMeetings(_ a: PersonSummary, _ b: PersonSummary) -> Bool {
        if a.meetingsCount != b.meetingsCount { return a.meetingsCount > b.meetingsCount }
        let x = AppDatabase.sortKey(a.person), y = AppDatabase.sortKey(b.person)
        return x == y ? a.person.id.uuidString < b.person.id.uuidString : x < y
    }
}

/// Labels, companies and the owner's domains in one value: card JSON, meeting
/// company blocks and the app's pickers read names through it.
public struct PeopleDirectory: Equatable, Sendable {
    public var labels: [LabelRecord] = []
    public var companies: [UUID: CompanyRecord] = [:]
    /// domain -> company id
    public var domainCompany: [String: UUID] = [:]
    public var ownDomains: Set<String> = []
    public init() {}
    static func load(in db: Database) throws -> PeopleDirectory {
        var directory = PeopleDirectory()
        directory.labels = try AppDatabase.allLabels(in: db)
        for company in try AppDatabase.allCompanies(in: db) {
            directory.companies[company.id] = company
            for domain in company.domains { directory.domainCompany[domain] = company.id }
        }
        directory.ownDomains = try AppDatabase.ownDomains(in: db)
        return directory
    }
    public func label(_ id: UUID?) -> LabelRecord? { id.flatMap { id in labels.first { $0.id == id } } }
    public func company(_ id: UUID?) -> CompanyRecord? { id.flatMap { companies[$0] } }
    public func isOwn(_ company: CompanyRecord) -> Bool { !ownDomains.isDisjoint(with: company.domains) }
    /// A participant's company: the person's link; an email without a card only
    /// when its work domain already belongs to a company (reads never create one).
    func companyID(for participant: MeetingParticipant) -> UUID? {
        if let person = participant.person { return person.companyID }
        return CompanyDomain.work(email: participant.email).flatMap { domainCompany[$0] }
    }
}
