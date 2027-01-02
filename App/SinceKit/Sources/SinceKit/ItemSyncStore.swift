import Foundation
import GRDB

/// Syncable item kinds implemented in `syncItems` (U1, U2, U4, U12).
public enum ItemSyncKind {
    public static let person = "person"
    public static let company = "company"
    public static let label = "label"
    public static let space = "space"
    public static let ownerEmails = "ownerEmails"
    public static let promiseStatus = "promiseStatus"
    public static let promise = "promise"

    /// Canonical singleton ID for the per-account `ownerEmails` union item (U12).
    public static let ownerEmailsID = "owner"

    /// Kinds this store can assemble from and apply to local domain tables.
    public static let supportedKinds: Set<String> = [
        person, company, label, space, ownerEmails, promiseStatus, promise
    ]

    /// Deterministic ordering when processing dirty batches so referenced items
    /// (`ownerEmails`, `label`, `company`, `space`, `person`, `promiseStatus`) travel ahead of dependents.
    static func sortRank(_ kind: String) -> Int {
        switch kind {
        case ownerEmails: return 0
        case label: return 1
        case company: return 2
        case space: return 3
        case person: return 4
        case promiseStatus: return 5
        case promise: return 6
        default: return 100
        }
    }
}

/// Primary key of a row in `syncItems` (U4).
public struct ItemSyncKey: Codable, Equatable, Hashable, Sendable, Comparable {
    public var kind: String
    public var id: String

    public init(kind: String, id: String) {
        self.kind = kind
        self.id = id
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let lRank = ItemSyncKind.sortRank(lhs.kind)
        let rRank = ItemSyncKind.sortRank(rhs.kind)
        if lRank != rRank { return lRank < rRank }
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        return lhs.id < rhs.id
    }
}

/// Local sync metadata stored per `(kind, id)` in `syncItems` (U4, U13).
public struct SyncItemState: Equatable, Sendable {
    public var kind: String
    public var id: String
    public var accountHash: String
    public var serverRevision: Int64
    public var serverWriter: String
    public var baseline: ItemSyncBaseline?
    public var pendingDelete: Bool
    public var dirty: Bool
    public var dirtyAt: String
    public var fieldStamps: [String: ItemFieldStamp]
    public var updatedAt: String
}

/// Result of applying a remote `ItemRecord` to local storage (U1, U4, U5, U15).
public struct ItemApplyResult: Equatable, Sendable {
    /// `false` when `ItemSyncStore.enabled` is `false` (U15).
    public var applied: Bool
    /// `true` when merged local state differs from the received server snapshot and must be uploaded.
    public var needsUpload: Bool
    /// `true` when the remote snapshot recognized this Mac's unconfirmed `pendingUpload` (U6).
    public var recognizedPendingUpload: Bool
}

// MARK: - Database Migration & Trigger Wiring (U4)

extension AppDatabase {
    static let syncItemsApplyingKey = "sync_items_applying"
    public static let syncItemsAccountKey = "sync_items_account"
    static let syncItemsLastAccountKey = "sync_items_last_account"

    /// Records the active iCloud account hash for `syncItems` dirty tracking (U13).
    /// Pass `nil` on sign-out. Preserves `sync_items_last_account` across sign-out so local user
    /// actions still treat the last active account's local cards as own while signed out, and
    /// invalidates the company-reconcile marker whenever the account changes or signs out.
    /// Never deletes or modifies local data or existing `syncItems` baselines.
    public func setActiveItemSyncAccount(_ accountHash: String?) throws {
        let normalized = (accountHash?.isEmpty == false) ? accountHash! : nil
        let invalidated = try writer.write { db -> Bool in
            let existingData = try Data.fetchOne(
                db,
                sql: "SELECT value FROM syncState WHERE key = ?",
                arguments: [Self.syncItemsAccountKey]
            )
            let existing = existingData
                .flatMap { String(data: $0, encoding: .utf8) }
                .flatMap { $0.isEmpty ? nil : $0 }
            let changed = existing != normalized
            if let normalized {
                let data = Data(normalized.utf8)
                try db.execute(
                    sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                    arguments: [Self.syncItemsAccountKey, data]
                )
                try db.execute(
                    sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                    arguments: [Self.syncItemsLastAccountKey, data]
                )
            } else {
                if let existing {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                        arguments: [Self.syncItemsLastAccountKey, Data(existing.utf8)]
                    )
                }
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsAccountKey]
                )
            }
            if changed || normalized == nil {
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsCompaniesReconciledKey]
                )
                return true
            }
            return false
        }
        if invalidated {
            clearItemSyncReconciledFlagInMemory()
        }
    }

    /// Shared rule for whether an owner-email person row carries no manual content (U12, AC3).
    /// Used identically by calendar reconcile and item sync so owner cards never loop.
    static func isEmptyOwnerPerson(
        labelID: String?,
        role: String,
        companyManual: Bool,
        about: String,
        hasPhoto: Bool,
        hasExplicitSpace: Bool
    ) -> Bool {
        labelID == nil && role.isEmpty && !companyManual
            && about.isEmpty && !hasPhoto && !hasExplicitSpace
    }

    static func isEmptyOwnerPerson(_ person: PersonRecord, hasExplicitSpace: Bool) -> Bool {
        isEmptyOwnerPerson(
            labelID: person.labelID?.uuidString,
            role: person.role,
            companyManual: person.companyManual,
            about: person.about,
            hasPhoto: person.hasPhoto,
            hasExplicitSpace: hasExplicitSpace
        )
    }

    static func registerSyncItemsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v34-sync-items") { db in
            try db.execute(sql: """
                CREATE TABLE syncItems (
                    kind TEXT NOT NULL,
                    id TEXT NOT NULL,
                    accountHash TEXT NOT NULL DEFAULT '',
                    serverRevision INTEGER NOT NULL DEFAULT 0 CHECK(serverRevision >= 0),
                    serverWriter TEXT NOT NULL DEFAULT '',
                    acceptedSnapshot TEXT,
                    lastLiveContent TEXT,
                    pendingUpload TEXT,
                    pendingDelete INTEGER NOT NULL DEFAULT 0 CHECK(pendingDelete IN (0, 1)),
                    dirty INTEGER NOT NULL DEFAULT 0 CHECK(dirty IN (0, 1)),
                    dirtyAt TEXT NOT NULL DEFAULT '',
                    fieldStamps TEXT NOT NULL DEFAULT '{}',
                    updatedAt TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY(kind, id)
                ) STRICT;
                CREATE INDEX syncItems_dirty ON syncItems(dirty, accountHash, kind, id);
                """)
        }
    }

    static let syncItemsTriggerNames: Set<String> = {
        var names: Set<String> = [
            "syncItems_ownerEmails_insert",
            "syncItems_ownerEmails_update",
            "syncItems_ownerEmails_delete",
            "syncItems_promiseQuoteSources_insert",
            "syncItems_promiseQuoteSources_update",
            "syncItems_promiseQuoteSources_delete"
        ]
        for table in ["people", "companies", "labels", "spaces", "promises", "promiseStatuses"] {
            names.insert("syncItems_\(table)_insert")
            names.insert("syncItems_\(table)_update")
        }
        for table in [
            "personPhotos", "personSpaces", "companyDomains", "companyLogos", "spaceResources",
            "promiseLinks", "promiseComments", "promiseEvents"
        ] {
            names.insert("syncItems_\(table)_insert")
            names.insert("syncItems_\(table)_update")
            names.insert("syncItems_\(table)_delete")
        }
        return names
    }()

    static func hasSyncItemsTriggers(in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%')"
        ) ?? false
    }

    /// Configures `syncItems_*` triggers and per-field edit tracking for this database connection:
    /// - If item sync has never been enabled on this database (no `syncItems_*` triggers exist)
    ///   and `enabled` is `false`, performs no writes and leaves tracking disabled.
    /// - If `enabled` is `true` or any `syncItems_*` trigger already exists in the database,
    ///   tracking stays active (disabling sync never drops triggers) and any incomplete or extra
    ///   `syncItems_*` trigger set is recreated cleanly in a single transaction.
    private static let syncItemsUnlinkedDomainIndexName = "syncItems_people_unlinked_domain"
    private static let syncCompanyDomainClaimsTableName = "syncCompanyDomainClaims"
    static let syncItemsCompaniesReconciledKey = "sync_items_companies_reconciled"
    static func syncItemsReconciledMarkerValue(for activeAccount: String) -> Data {
        Data(("acct:" + activeAccount).utf8)
    }

    func clearItemSyncReconciledMarkerIfPresent() throws {
        guard isItemSyncTrackingEnabled else { return }
        try writer.writeWithoutTransaction { db in
            var hasMarker = false
            try db.inTransaction(.deferred) {
                hasMarker = (try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)",
                    arguments: [Self.syncItemsCompaniesReconciledKey]
                )) == true
                return .commit
            }
            guard hasMarker else { return }
            try db.inTransaction {
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsCompaniesReconciledKey]
                )
                return .commit
            }
        }
        clearItemSyncReconciledFlagInMemory()
    }

    /// Atomically activates `accountHash`, ensures sync triggers/indexes/claims exist, runs a
    /// one-time full reconcile for `accountHash` if the stored marker on disk does not match
    /// `accountHash`, and writes the account-keyed reconcile marker — all in a single SQLite
    /// transaction. Always verifies `sync_items_account` and `sync_items_companies_reconciled`
    /// on disk rather than trusting in-memory state.
    func activateItemSyncAccountAndReconcile(_ accountHash: String) throws {
        guard !accountHash.isEmpty else { return }
        let expectedMarker = Self.syncItemsReconciledMarkerValue(for: accountHash)
        let (reconciledAccount, schemaVersion): (String?, Int64?) = try writer.writeWithoutTransaction { db in
            var initialVersion: Int64?
            var needsSetup = false
            try db.inTransaction(.deferred) {
                let current = try String.fetchAll(
                    db,
                    sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
                )
                initialVersion = try Int64.fetchOne(db, sql: "PRAGMA schema_version")
                let hasIndex = (try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?)",
                    arguments: [Self.syncItemsUnlinkedDomainIndexName]
                )) == true
                let hasClaimsTable = (try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
                    arguments: [Self.syncCompanyDomainClaimsTableName]
                )) == true
                let activeAccountData = try Data.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsAccountKey]
                )
                let currentAccount = activeAccountData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let markerData = try Data.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsCompaniesReconciledKey]
                )
                needsSetup = Set(current) != Self.syncItemsTriggerNames
                    || !hasIndex
                    || !hasClaimsTable
                    || currentAccount != accountHash
                    || markerData != expectedMarker
                return .commit
            }
            guard needsSetup else {
                return (accountHash, initialVersion)
            }
            var versionAfter: Int64?
            try db.inTransaction {
                let latest = try String.fetchAll(
                    db,
                    sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
                )
                if Set(latest) != Self.syncItemsTriggerNames {
                    for name in latest {
                        let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                        try db.execute(sql: "DROP TRIGGER IF EXISTS \"\(escaped)\"")
                    }
                    try Self.createSyncItemsTriggers(in: db)
                }
                try db.execute(sql: """
                    CREATE INDEX IF NOT EXISTS \(Self.syncItemsUnlinkedDomainIndexName)
                    ON people(substr(email, instr(email, '@') + 1))
                    WHERE companyID IS NULL AND companyManual = 0
                    """)
                let hadClaimsTable = (try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
                    arguments: [Self.syncCompanyDomainClaimsTableName]
                )) == true
                if !hadClaimsTable {
                    try ItemSyncStore.createAndBackfillCompanyDomainClaimsTable(in: db)
                }
                let accountNowData = try Data.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsAccountKey]
                )
                let accountNow = accountNowData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let markerNow = try Data.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.syncItemsCompaniesReconciledKey]
                )
                if accountNow != accountHash {
                    let acctData = Data(accountHash.utf8)
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                        arguments: [Self.syncItemsAccountKey, acctData]
                    )
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                        arguments: [Self.syncItemsLastAccountKey, acctData]
                    )
                } else {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                        arguments: [Self.syncItemsLastAccountKey, Data(accountHash.utf8)]
                    )
                }
                if accountNow != accountHash || markerNow != expectedMarker {
                    try ItemSyncStore.reconcileAllCompaniesAndPeopleForEnablement(
                        activeAccount: accountHash,
                        in: db,
                        at: self.syncClock()
                    )
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                        arguments: [Self.syncItemsCompaniesReconciledKey, expectedMarker]
                    )
                }
                versionAfter = try Int64.fetchOne(db, sql: "PRAGMA schema_version")
                return .commit
            }
            return (accountHash, versionAfter)
        }
        setItemSyncTrackingFlag(true, reconciledAccount: reconciledAccount, schemaVersion: schemaVersion)
    }

    func configureItemSyncTracking(enabled: Bool, reconcileWhenAccountUnset: Bool = true) throws {
        // Read sqlite_master triggers, reconcile marker, active account, and PRAGMA schema_version
        // inside one transaction on the writer connection so an inactive handle can never cache
        // "tracking off" paired with a newer schema_version, and without spawning reader connections.
        let (active, reconciledAccount, schemaVersion): (Bool, String?, Int64?) = try writer.writeWithoutTransaction { db in
            var initialActive = false
            var initialReconciledAccount: String?
            var initialVersion: Int64?
            var needsSetup = false
            var needsClearReconciled = false
            try db.inTransaction(.deferred) {
                let current = try String.fetchAll(
                    db,
                    sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
                )
                initialVersion = try Int64.fetchOne(db, sql: "PRAGMA schema_version")
                let shouldTrack = enabled || !current.isEmpty
                initialActive = shouldTrack
                if shouldTrack {
                    let hasIndex = (try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?)",
                        arguments: [Self.syncItemsUnlinkedDomainIndexName]
                    )) == true
                    let hasClaimsTable = (try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
                        arguments: [Self.syncCompanyDomainClaimsTableName]
                    )) == true
                    let markerData = try Data.fetchOne(
                        db,
                        sql: "SELECT value FROM syncState WHERE key = ?",
                        arguments: [Self.syncItemsCompaniesReconciledKey]
                    )
                    let activeAccountData = try Data.fetchOne(
                        db,
                        sql: "SELECT value FROM syncState WHERE key = ?",
                        arguments: [Self.syncItemsAccountKey]
                    )
                    let activeAccount = activeAccountData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    if enabled {
                        let expectedMarker = Self.syncItemsReconciledMarkerValue(for: activeAccount)
                        let matchesAccount = markerData == expectedMarker
                        let shouldReconcileHere = !activeAccount.isEmpty || reconcileWhenAccountUnset
                        initialReconciledAccount = matchesAccount ? activeAccount : nil
                        needsSetup = Set(current) != Self.syncItemsTriggerNames
                            || !hasIndex
                            || !hasClaimsTable
                            || (shouldReconcileHere && !matchesAccount)
                    } else {
                        initialReconciledAccount = nil
                        needsClearReconciled = markerData != nil
                        needsSetup = Set(current) != Self.syncItemsTriggerNames
                            || !hasIndex
                            || !hasClaimsTable
                            || needsClearReconciled
                    }
                }
                return .commit
            }
            guard initialActive else {
                return (false, nil, initialVersion)
            }
            guard needsSetup else {
                return (true, initialReconciledAccount, initialVersion)
            }
            var versionAfter: Int64?
            var reconciledAfter: String?
            try db.inTransaction {
                let latest = try String.fetchAll(
                    db,
                    sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
                )
                if Set(latest) != Self.syncItemsTriggerNames {
                    for name in latest {
                        let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                        try db.execute(sql: "DROP TRIGGER IF EXISTS \"\(escaped)\"")
                    }
                    try Self.createSyncItemsTriggers(in: db)
                }
                try db.execute(sql: """
                    CREATE INDEX IF NOT EXISTS \(Self.syncItemsUnlinkedDomainIndexName)
                    ON people(substr(email, instr(email, '@') + 1))
                    WHERE companyID IS NULL AND companyManual = 0
                    """)
                let hadClaimsTable = (try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
                    arguments: [Self.syncCompanyDomainClaimsTableName]
                )) == true
                if !hadClaimsTable {
                    try ItemSyncStore.createAndBackfillCompanyDomainClaimsTable(in: db)
                }
                if enabled {
                    let markerNow = try Data.fetchOne(
                        db,
                        sql: "SELECT value FROM syncState WHERE key = ?",
                        arguments: [Self.syncItemsCompaniesReconciledKey]
                    )
                    let activeAccountData = try Data.fetchOne(
                        db,
                        sql: "SELECT value FROM syncState WHERE key = ?",
                        arguments: [Self.syncItemsAccountKey]
                    )
                    let activeAccount = activeAccountData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let expectedMarker = Self.syncItemsReconciledMarkerValue(for: activeAccount)
                    let shouldReconcileHere = !activeAccount.isEmpty || reconcileWhenAccountUnset
                    if shouldReconcileHere {
                        if markerNow != expectedMarker {
                            try ItemSyncStore.reconcileAllCompaniesAndPeopleForEnablement(
                                activeAccount: activeAccount,
                                in: db,
                                at: self.syncClock()
                            )
                            try db.execute(
                                sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                                arguments: [Self.syncItemsCompaniesReconciledKey, expectedMarker]
                            )
                        }
                        reconciledAfter = activeAccount
                    } else {
                        reconciledAfter = (markerNow == expectedMarker) ? activeAccount : nil
                    }
                } else if needsClearReconciled {
                    try db.execute(
                        sql: "DELETE FROM syncState WHERE key = ?",
                        arguments: [Self.syncItemsCompaniesReconciledKey]
                    )
                    reconciledAfter = nil
                }
                versionAfter = try Int64.fetchOne(db, sql: "PRAGMA schema_version")
                return .commit
            }
            return (true, reconciledAfter, versionAfter)
        }
        setItemSyncTrackingFlag(active, reconciledAccount: reconciledAccount, schemaVersion: schemaVersion)
    }

    private static func createSyncItemsTriggers(in db: Database) throws {
        let guardClause = "WHEN NOT EXISTS (SELECT 1 FROM syncState WHERE key = '\(syncItemsApplyingKey)')"
        let nowSQL = "strftime('%Y-%m-%dT%H:%M:%fZ', 'now')"
        let activeAccountSQL = "COALESCE((SELECT CAST(value AS TEXT) FROM syncState WHERE key = '\(syncItemsAccountKey)'), '')"
        let accountChangedExpr = "excluded.accountHash <> '' AND syncItems.accountHash <> '' AND syncItems.accountHash <> excluded.accountHash"

        let conflictUpdateSQL = """
            ON CONFLICT(kind, id) DO UPDATE SET
                accountHash = CASE WHEN excluded.accountHash <> '' THEN excluded.accountHash ELSE syncItems.accountHash END,
                serverRevision = CASE WHEN \(accountChangedExpr) THEN 0 ELSE syncItems.serverRevision END,
                serverWriter = CASE WHEN \(accountChangedExpr) THEN '' ELSE syncItems.serverWriter END,
                acceptedSnapshot = CASE WHEN \(accountChangedExpr) THEN NULL ELSE syncItems.acceptedSnapshot END,
                lastLiveContent = CASE WHEN \(accountChangedExpr) THEN NULL ELSE syncItems.lastLiveContent END,
                pendingUpload = CASE WHEN \(accountChangedExpr) THEN NULL ELSE syncItems.pendingUpload END,
                dirty = 1,
                dirtyAt = CASE WHEN syncItems.dirty = 0 OR syncItems.dirtyAt = '' OR (\(accountChangedExpr)) THEN excluded.dirtyAt ELSE syncItems.dirtyAt END,
                updatedAt = excluded.updatedAt;
            """

        func markSQL(kind: String, idExpr: String, timeExpr: String) -> String {
            """
            INSERT INTO syncItems(kind, id, accountHash, dirty, dirtyAt, updatedAt)
            VALUES ('\(kind)', \(idExpr), \(activeAccountSQL), 1, \(timeExpr), \(timeExpr))
            \(conflictUpdateSQL)
            """
        }

        // Parent tables: INSERT and UPDATE mark touched items dirty.
        // DELETE is intentionally omitted because absence without an explicit tombstone
        // is never a deletion (U8); explicit deletions arrive later.
        let parents: [(table: String, kind: String, hasUpdatedAt: Bool)] = [
            ("people", ItemSyncKind.person, true),
            ("companies", ItemSyncKind.company, true),
            ("labels", ItemSyncKind.label, true),
            ("spaces", ItemSyncKind.space, true),
            ("promises", ItemSyncKind.promise, true),
            ("promiseStatuses", ItemSyncKind.promiseStatus, false)
        ]
        for (table, kind, hasUpdatedAt) in parents {
            let timeExpr = hasUpdatedAt ? "new.updatedAt" : nowSQL
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_insert AFTER INSERT ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.id", timeExpr: timeExpr))
                END;
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_update AFTER UPDATE ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.id", timeExpr: timeExpr))
                END;
                """)
        }

        // Owned child tables: INSERT, UPDATE, and DELETE mark the parent item dirty.
        let children: [(table: String, kind: String, ownerCol: String, hasUpdatedAt: Bool)] = [
            ("personPhotos", ItemSyncKind.person, "personID", true),
            ("personSpaces", ItemSyncKind.person, "personID", false),
            ("companyDomains", ItemSyncKind.company, "companyID", false),
            ("companyLogos", ItemSyncKind.company, "companyID", true),
            ("spaceResources", ItemSyncKind.space, "spaceID", false),
            ("promiseLinks", ItemSyncKind.promise, "promiseID", false),
            ("promiseComments", ItemSyncKind.promise, "promiseID", true),
            ("promiseEvents", ItemSyncKind.promise, "promiseID", false)
        ]
        for (table, kind, ownerCol, hasUpdatedAt) in children {
            let newTime = hasUpdatedAt ? "new.updatedAt" : nowSQL
            let oldMoveSQL = """
                INSERT INTO syncItems(kind, id, accountHash, dirty, dirtyAt, updatedAt)
                SELECT '\(kind)', old.\(ownerCol), \(activeAccountSQL), 1, \(nowSQL), \(nowSQL)
                WHERE old.\(ownerCol) <> new.\(ownerCol)
                \(conflictUpdateSQL)
                """
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_insert AFTER INSERT ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.\(ownerCol)", timeExpr: newTime))
                END;
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_update AFTER UPDATE ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.\(ownerCol)", timeExpr: newTime))
                    \(oldMoveSQL)
                END;
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_delete AFTER DELETE ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "old.\(ownerCol)", timeExpr: nowSQL))
                END;
                """)
        }

        // Owned child table `promiseQuoteSources`: owner may be a promise directly or an event of a promise.
        func quoteSourceOwnerExpr(_ prefix: String) -> String {
            """
            CASE WHEN \(prefix).ownerKind = 'promise' THEN \(prefix).ownerID
                 WHEN \(prefix).ownerKind = 'event' THEN (SELECT promiseID FROM promiseEvents WHERE id = CAST(\(prefix).ownerID AS INTEGER))
                 ELSE NULL END
            """
        }
        func markQuoteSourceSQL(_ prefix: String) -> String {
            """
            INSERT INTO syncItems(kind, id, accountHash, dirty, dirtyAt, updatedAt)
            SELECT '\(ItemSyncKind.promise)', resolvedID, \(activeAccountSQL), 1, \(nowSQL), \(nowSQL)
            FROM (SELECT \(quoteSourceOwnerExpr(prefix)) AS resolvedID)
            WHERE resolvedID IS NOT NULL
            \(conflictUpdateSQL)
            """
        }
        try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS syncItems_promiseQuoteSources_insert AFTER INSERT ON promiseQuoteSources
            \(guardClause)
            BEGIN
                \(markQuoteSourceSQL("new"))
            END;
            CREATE TRIGGER IF NOT EXISTS syncItems_promiseQuoteSources_update AFTER UPDATE ON promiseQuoteSources
            \(guardClause)
            BEGIN
                \(markQuoteSourceSQL("new"))
                \(markQuoteSourceSQL("old"))
            END;
            CREATE TRIGGER IF NOT EXISTS syncItems_promiseQuoteSources_delete AFTER DELETE ON promiseQuoteSources
            \(guardClause)
            BEGIN
                \(markQuoteSourceSQL("old"))
            END;
            """)

        // Owner email union item (U12).
        let ownerID = "'\(ItemSyncKind.ownerEmailsID)'"
        try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS syncItems_ownerEmails_insert AFTER INSERT ON ownerEmails
            \(guardClause)
            BEGIN
                \(markSQL(kind: ItemSyncKind.ownerEmails, idExpr: ownerID, timeExpr: nowSQL))
            END;
            CREATE TRIGGER IF NOT EXISTS syncItems_ownerEmails_update AFTER UPDATE ON ownerEmails
            \(guardClause)
            BEGIN
                \(markSQL(kind: ItemSyncKind.ownerEmails, idExpr: ownerID, timeExpr: nowSQL))
            END;
            CREATE TRIGGER IF NOT EXISTS syncItems_ownerEmails_delete AFTER DELETE ON ownerEmails
            \(guardClause)
            BEGIN
                \(markSQL(kind: ItemSyncKind.ownerEmails, idExpr: ownerID, timeExpr: nowSQL))
            END;
            """)
    }

    // MARK: - Per-Field Edit Stamp Recording

    static func syncMicroseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000_000.0).rounded())
    }

    static func syncMicroseconds(timestamp raw: String) -> Int64? {
        PlaudTime.parseUTC(raw).map(syncMicroseconds)
    }

    static func syncTimestamp(microseconds: Int64) -> String {
        timestamp(Date(timeIntervalSince1970: Double(microseconds) / 1_000_000.0))
    }

    /// Records per-field edit timestamps inside the active write transaction so multi-field
    /// offline edits preserve each field's true modification time (U5, AC1).
    /// Writer is stored as `""` and resolved to the active Mac's writer when preparing uploads.
    static func recordSyncItemFieldStamps(
        kind: String,
        id: String,
        fields: [String],
        at date: Date,
        in db: Database
    ) throws {
        guard !fields.isEmpty else { return }
        // Fetch apply guard and active account hash in a single cached query.
        let stateStmt = try db.cachedStatement(
            sql: "SELECT key, value FROM syncState WHERE key IN (?, ?)"
        )
        var activeAccount = ""
        for row in try Row.fetchAll(stateStmt, arguments: [syncItemsApplyingKey, syncItemsAccountKey]) {
            let key: String = row["key"]
            if key == syncItemsApplyingKey {
                // Never record stamps during remote apply.
                return
            }
            if key == syncItemsAccountKey, let data: Data = row["value"] {
                activeAccount = String(data: data, encoding: .utf8) ?? ""
            }
        }

        let micros = syncMicroseconds(date)
        let iso = timestamp(date)
        let stamp = ItemFieldStamp.edited(updatedAt: micros, writer: "")
        var existing: [String: ItemFieldStamp] = [:]
        let existingStmt = try db.cachedStatement(
            sql: "SELECT accountHash, fieldStamps FROM syncItems WHERE kind = ? AND id = ?"
        )
        if let row = try Row.fetchOne(existingStmt, arguments: [kind, id]) {
            let rowAccount: String = row["accountHash"]
            let switchedAccount = !activeAccount.isEmpty && !rowAccount.isEmpty && rowAccount != activeAccount
            if !switchedAccount,
               let raw: String = row["fieldStamps"],
               raw != "{}",
               let data = raw.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([String: ItemFieldStamp].self, from: data) {
                existing = decoded
            }
        }
        for field in fields {
            existing[field] = stamp
        }
        existing.removeValue(forKey: ItemSyncStore.deletedAtStampKey)
        let encoded = try encodeSyncJSON(existing)
        let acctChanged = "excluded.accountHash <> '' AND syncItems.accountHash <> '' AND syncItems.accountHash <> excluded.accountHash"
        try db.cachedStatement(sql: """
            INSERT INTO syncItems(kind, id, accountHash, pendingDelete, dirty, dirtyAt, fieldStamps, updatedAt)
            VALUES (?, ?, ?, 0, 1, ?, ?, ?)
            ON CONFLICT(kind, id) DO UPDATE SET
                accountHash = CASE WHEN excluded.accountHash <> '' THEN excluded.accountHash ELSE syncItems.accountHash END,
                serverRevision = CASE WHEN \(acctChanged) THEN 0 ELSE syncItems.serverRevision END,
                serverWriter = CASE WHEN \(acctChanged) THEN '' ELSE syncItems.serverWriter END,
                acceptedSnapshot = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.acceptedSnapshot END,
                lastLiveContent = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.lastLiveContent END,
                pendingUpload = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.pendingUpload END,
                pendingDelete = 0,
                dirty = 1,
                dirtyAt = CASE WHEN syncItems.dirty = 0 OR syncItems.dirtyAt = '' OR (\(acctChanged)) THEN excluded.dirtyAt ELSE syncItems.dirtyAt END,
                fieldStamps = excluded.fieldStamps,
                updatedAt = excluded.updatedAt
            """).execute(arguments: [kind, id, activeAccount, iso, encoded, iso])
    }

    /// Batched version of `recordSyncItemFieldStamps` for bulk updates such as `deleteLabel`,
    /// `deleteSpace`, `deleteSpaceRestorably`, and Undo restore. Avoids per-row `syncState`
    /// lookups and JSON re-encoding when existing `fieldStamps` is empty.
    static func recordSyncItemFieldStamps(
        kind: String,
        ids: [String],
        fields: [String],
        at date: Date,
        in db: Database
    ) throws {
        guard !ids.isEmpty, !fields.isEmpty else { return }
        if ids.count == 1 {
            try recordSyncItemFieldStamps(kind: kind, id: ids[0], fields: fields, at: date, in: db)
            return
        }
        let stateStmt = try db.cachedStatement(
            sql: "SELECT key, value FROM syncState WHERE key IN (?, ?)"
        )
        var activeAccount = ""
        for row in try Row.fetchAll(stateStmt, arguments: [syncItemsApplyingKey, syncItemsAccountKey]) {
            let key: String = row["key"]
            if key == syncItemsApplyingKey {
                return
            }
            if key == syncItemsAccountKey, let data: Data = row["value"] {
                activeAccount = String(data: data, encoding: .utf8) ?? ""
            }
        }

        let micros = syncMicroseconds(date)
        let iso = timestamp(date)
        let stamp = ItemFieldStamp.edited(updatedAt: micros, writer: "")
        var freshMap: [String: ItemFieldStamp] = [:]
        for field in fields {
            freshMap[field] = stamp
        }
        let freshEncoded = try encodeSyncJSON(freshMap)

        let idsJSON = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        var existingByID: [String: (accountHash: String, rawStamps: String)] = [:]
        let fetchStmt = try db.cachedStatement(sql: """
            SELECT id, accountHash, fieldStamps FROM syncItems
            WHERE kind = ? AND id IN (SELECT value FROM json_each(?)) AND fieldStamps <> '{}'
            """)
        for row in try Row.fetchAll(fetchStmt, arguments: [kind, idsJSON]) {
            let itemID: String = row["id"]
            existingByID[itemID] = (row["accountHash"], row["fieldStamps"])
        }

        let acctChanged = "excluded.accountHash <> '' AND syncItems.accountHash <> '' AND syncItems.accountHash <> excluded.accountHash"
        let upsertStmt = try db.cachedStatement(sql: """
            INSERT INTO syncItems(kind, id, accountHash, pendingDelete, dirty, dirtyAt, fieldStamps, updatedAt)
            VALUES (?, ?, ?, 0, 1, ?, ?, ?)
            ON CONFLICT(kind, id) DO UPDATE SET
                accountHash = CASE WHEN excluded.accountHash <> '' THEN excluded.accountHash ELSE syncItems.accountHash END,
                serverRevision = CASE WHEN \(acctChanged) THEN 0 ELSE syncItems.serverRevision END,
                serverWriter = CASE WHEN \(acctChanged) THEN '' ELSE syncItems.serverWriter END,
                acceptedSnapshot = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.acceptedSnapshot END,
                lastLiveContent = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.lastLiveContent END,
                pendingUpload = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.pendingUpload END,
                pendingDelete = 0,
                dirty = 1,
                dirtyAt = CASE WHEN syncItems.dirty = 0 OR syncItems.dirtyAt = '' OR (\(acctChanged)) THEN excluded.dirtyAt ELSE syncItems.dirtyAt END,
                fieldStamps = excluded.fieldStamps,
                updatedAt = excluded.updatedAt
            """)
        let decoder = JSONDecoder()
        for id in ids {
            let encoded: String
            if let existing = existingByID[id] {
                let switchedAccount = !activeAccount.isEmpty && !existing.accountHash.isEmpty && existing.accountHash != activeAccount
                if !switchedAccount,
                   let data = existing.rawStamps.data(using: .utf8),
                   var decoded = try? decoder.decode([String: ItemFieldStamp].self, from: data) {
                    for field in fields {
                        decoded[field] = stamp
                    }
                    decoded.removeValue(forKey: ItemSyncStore.deletedAtStampKey)
                    encoded = try encodeSyncJSON(decoded)
                } else {
                    encoded = freshEncoded
                }
            } else {
                encoded = freshEncoded
            }
            try upsertStmt.execute(arguments: [kind, id, activeAccount, iso, encoded, iso])
        }
    }

    /// Removes per-field edit stamps belonging to deleted child rows (e.g. removed space resources
    /// or company domains) so `fieldStamps` never grows without bound (AC3).
    static func pruneSyncItemFieldStamps(
        kind: String,
        id: String,
        prefixes: [String],
        in db: Database
    ) throws {
        guard !prefixes.isEmpty else { return }
        let applyingStmt = try db.cachedStatement(
            sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)"
        )
        if (try Bool.fetchOne(applyingStmt, arguments: [syncItemsApplyingKey])) == true {
            return
        }
        let selectStmt = try db.cachedStatement(
            sql: "SELECT fieldStamps FROM syncItems WHERE kind = ? AND id = ?"
        )
        guard let raw = try String.fetchOne(selectStmt, arguments: [kind, id]),
              raw != "{}",
              let data = raw.data(using: .utf8),
              var decoded = try? JSONDecoder().decode([String: ItemFieldStamp].self, from: data) else {
            return
        }
        let beforeCount = decoded.count
        for key in Array(decoded.keys) where prefixes.contains(where: { key.hasPrefix($0) }) {
            decoded.removeValue(forKey: key)
        }
        guard decoded.count != beforeCount else { return }
        let encoded = decoded.isEmpty ? "{}" : try encodeSyncJSON(decoded)
        try db.cachedStatement(
            sql: "UPDATE syncItems SET fieldStamps = ? WHERE kind = ? AND id = ?"
        ).execute(arguments: [encoded, kind, id])
    }

    static func encodeSyncJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Reads the `syncItems` row for `(kind, id)` directly (useful for diagnostics and tests).
    public func syncItemState(kind: String, id: String) throws -> SyncItemState? {
        try writer.read { try ItemSyncStore.fetchState(kind: kind, id: id, in: $0) }
    }
}

// MARK: - Unified Transaction-End Person-Company Reconciliation

extension AppDatabaseWriter {
    /// Single reconciliation flush point invoked before commit (or right before reading back a
    /// saved `PersonRecord`) for every person dirtied in `syncItems` during the active transaction.
    /// Uses batched domain proof queries so already-consistent bulk edits (e.g. `deleteLabel` /
    /// `deleteSpace` / `deleteSpaceRestorably` over 4,000 people) skip full reconciliation in O(domains).
    func flushPendingItemSyncReconciliation(in db: Database, at date: Date) throws {
        let drained = personDirtyTracker.drainPending()
        guard !drained.isEmpty else { return }

        try personDirtyTracker.withSuppression {
            var currentAccount = ""
            var lastAccount = ""
            let stateStmt = try db.cachedStatement(
                sql: "SELECT key, value FROM syncState WHERE key IN (?, ?, ?)"
            )
            for row in try Row.fetchAll(
                stateStmt,
                arguments: [
                    AppDatabase.syncItemsApplyingKey,
                    AppDatabase.syncItemsAccountKey,
                    AppDatabase.syncItemsLastAccountKey
                ]
            ) {
                let key: String = row["key"]
                if key == AppDatabase.syncItemsApplyingKey {
                    return
                }
                guard let data: Data = row["value"], let str = String(data: data, encoding: .utf8) else { continue }
                if key == AppDatabase.syncItemsAccountKey {
                    currentAccount = str
                } else if key == AppDatabase.syncItemsLastAccountKey {
                    lastAccount = str
                }
            }
            let scopeAccount = drained.isBackgroundSync
                ? currentAccount
                : (!currentAccount.isEmpty ? currentAccount : lastAccount)

            struct CandidatePerson {
                let id: String
                let email: String
                let companyID: String?
                let companyManual: Bool
            }

            var candidatesByID: [String: CandidatePerson] = [:]
            if !drained.syncItemRowIDs.isEmpty {
                var seenRowIDs: Set<Int64> = []
                seenRowIDs.reserveCapacity(drained.syncItemRowIDs.count)
                var uniqueRowIDs: [Int64] = []
                uniqueRowIDs.reserveCapacity(drained.syncItemRowIDs.count)
                for rowID in drained.syncItemRowIDs where seenRowIDs.insert(rowID).inserted {
                    uniqueRowIDs.append(rowID)
                }
                if uniqueRowIDs.count == 1 {
                    let singleStmt = try db.cachedStatement(sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual
                        FROM syncItems s
                        JOIN people p ON p.id = s.id
                        WHERE s.rowid = ? AND s.kind = 'person' AND s.dirty = 1
                        """)
                    if let row = try Row.fetchOne(singleStmt, arguments: [uniqueRowIDs[0]]) {
                        let pid: String = row["id"]
                        if !drained.skippedPersonIDs.contains(pid) {
                            candidatesByID[pid] = CandidatePerson(
                                id: pid,
                                email: row["email"],
                                companyID: row["companyID"],
                                companyManual: (row["companyManual"] as Int) != 0
                            )
                        }
                    }
                } else {
                    var json = "["
                    json.reserveCapacity(uniqueRowIDs.count * 6)
                    for (idx, rowID) in uniqueRowIDs.enumerated() {
                        if idx > 0 { json.append(",") }
                        json.append(String(rowID))
                    }
                    json.append("]")
                    let batchStmt = try db.cachedStatement(sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual
                        FROM syncItems s
                        JOIN people p ON p.id = s.id
                        WHERE s.rowid IN (SELECT value FROM json_each(?))
                          AND s.kind = 'person'
                          AND s.dirty = 1
                        """)
                    for row in try Row.fetchAll(batchStmt, arguments: [json]) {
                        let pid: String = row["id"]
                        if !drained.skippedPersonIDs.contains(pid) {
                            candidatesByID[pid] = CandidatePerson(
                                id: pid,
                                email: row["email"],
                                companyID: row["companyID"],
                                companyManual: (row["companyManual"] as Int) != 0
                            )
                        }
                    }
                }
            }

            let missingExplicit = drained.explicitPersonIDs.filter {
                !drained.skippedPersonIDs.contains($0) && candidatesByID[$0] == nil
            }
            if !missingExplicit.isEmpty {
                if missingExplicit.count == 1, let pid = missingExplicit.first {
                    let singlePersonStmt = try db.cachedStatement(sql: """
                        SELECT id, email, companyID, companyManual FROM people WHERE id = ?
                        """)
                    if let row = try Row.fetchOne(singlePersonStmt, arguments: [pid]) {
                        candidatesByID[pid] = CandidatePerson(
                            id: pid,
                            email: row["email"],
                            companyID: row["companyID"],
                            companyManual: (row["companyManual"] as Int) != 0
                        )
                    }
                } else {
                    let idsJSON = String(decoding: try JSONEncoder().encode(Array(missingExplicit)), as: UTF8.self)
                    let batchPersonStmt = try db.cachedStatement(sql: """
                        SELECT id, email, companyID, companyManual FROM people
                        WHERE id IN (SELECT value FROM json_each(?))
                        """)
                    for row in try Row.fetchAll(batchPersonStmt, arguments: [idsJSON]) {
                        let pid: String = row["id"]
                        candidatesByID[pid] = CandidatePerson(
                            id: pid,
                            email: row["email"],
                            companyID: row["companyID"],
                            companyManual: (row["companyManual"] as Int) != 0
                        )
                    }
                }
            }

            guard !candidatesByID.isEmpty || !drained.orphanCleanupCompanyIDs.isEmpty else { return }

            // Batched mathematical proof: skip every candidate whose `companyID` is already
            // proven equal to `reconcileCompaniesAndPeople`'s output (so bulk same-account
            // actions like `deleteLabel` / `deleteSpace` / `deleteSpaceRestorably` over thousands
            // of people stay O(unique domains)).
            var neededPeople: [CandidatePerson] = []
            if drained.isBackgroundSync && currentAccount.isEmpty {
                neededPeople = Array(candidatesByID.values)
            } else {
                var manualCandidates: [CandidatePerson] = []
                var autoCandidates: [(person: CandidatePerson, domain: String?)] = []
                var uniqueManualCompanyIDs: Set<String> = []
                var uniqueAutoDomains: Set<String> = []

                for candidate in candidatesByID.values {
                    if candidate.companyManual {
                        manualCandidates.append(candidate)
                        if let cid = candidate.companyID {
                            uniqueManualCompanyIDs.insert(cid)
                        }
                    } else {
                        let domain = ItemSyncStore.syncWorkDomain(email: candidate.email)
                        autoCandidates.append((candidate, domain))
                        if let domain {
                            uniqueAutoDomains.insert(domain)
                        }
                    }
                }

                if !manualCandidates.isEmpty {
                    var liveOwnCompanyIDs: Set<String> = []
                    if !uniqueManualCompanyIDs.isEmpty {
                        let cidsJSON = String(decoding: try JSONEncoder().encode(Array(uniqueManualCompanyIDs)), as: UTF8.self)
                        let liveCompaniesStmt = try db.cachedStatement(sql: """
                            SELECT c.id FROM companies c
                            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                            WHERE c.id IN (SELECT value FROM json_each(?))
                              AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                            """)
                        for cid in try String.fetchAll(liveCompaniesStmt, arguments: [cidsJSON, scopeAccount, scopeAccount]) {
                            liveOwnCompanyIDs.insert(cid)
                        }
                    }
                    for candidate in manualCandidates {
                        if let cid = candidate.companyID, !liveOwnCompanyIDs.contains(cid) {
                            neededPeople.append(candidate)
                        }
                    }
                }

                if !autoCandidates.isEmpty {
                    var exactOwnerByDomain: [String: String] = [:]
                    var hasWWWOwnerDomains: Set<String> = []
                    var claimInfoByDomain: [String: (count: Int, soleID: String)] = [:]

                    if !uniqueAutoDomains.isEmpty {
                        var activeQueryDomains: [String] = []
                        activeQueryDomains.reserveCapacity(uniqueAutoDomains.count * 2)
                        for domain in uniqueAutoDomains {
                            activeQueryDomains.append(domain)
                            activeQueryDomains.append("www." + domain)
                        }
                        let activeDomainsJSON = String(decoding: try JSONEncoder().encode(activeQueryDomains), as: UTF8.self)
                        let activeOwnersStmt = try db.cachedStatement(sql: """
                            SELECT cd.domain, cd.companyID
                            FROM companyDomains cd
                            JOIN companies c ON c.id = cd.companyID
                            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                            WHERE cd.domain IN (SELECT value FROM json_each(?))
                              AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                            """)
                        for row in try Row.fetchAll(activeOwnersStmt, arguments: [activeDomainsJSON, scopeAccount, scopeAccount]) {
                            let rawDom: String = row["domain"]
                            let cid: String = row["companyID"]
                            if rawDom.hasPrefix("www.") {
                                hasWWWOwnerDomains.insert(String(rawDom.dropFirst(4)))
                            } else {
                                exactOwnerByDomain[rawDom] = cid
                            }
                        }

                        let normalizedDomainsJSON = String(decoding: try JSONEncoder().encode(Array(uniqueAutoDomains)), as: UTF8.self)
                        let claimsStmt = try db.cachedStatement(sql: """
                            SELECT cl.domain, COUNT(*) AS cnt, MIN(cl.companyID) AS soleID
                            FROM syncCompanyDomainClaims cl
                            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cl.companyID
                            WHERE cl.domain IN (SELECT value FROM json_each(?))
                              AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                            GROUP BY cl.domain
                            """)
                        for row in try Row.fetchAll(claimsStmt, arguments: [normalizedDomainsJSON, scopeAccount, scopeAccount]) {
                            let dom: String = row["domain"]
                            let cnt: Int = row["cnt"]
                            let soleID: String = row["soleID"]
                            claimInfoByDomain[dom] = (cnt, soleID)
                        }
                    }

                    for (candidate, domain) in autoCandidates {
                        let provenMatch: Bool
                        if let domain {
                            if hasWWWOwnerDomains.contains(domain) {
                                provenMatch = false
                            } else if let exactOwner = exactOwnerByDomain[domain],
                                      let claim = claimInfoByDomain[domain],
                                      claim.count == 1,
                                      claim.soleID == exactOwner {
                                provenMatch = (candidate.companyID == exactOwner)
                            } else if exactOwnerByDomain[domain] == nil,
                                      claimInfoByDomain[domain] == nil {
                                provenMatch = (candidate.companyID == nil)
                            } else {
                                provenMatch = false
                            }
                        } else {
                            provenMatch = (candidate.companyID == nil)
                        }
                        if !provenMatch {
                            neededPeople.append(candidate)
                        }
                    }
                }
            }

            guard !neededPeople.isEmpty || !drained.orphanCleanupCompanyIDs.isEmpty else { return }

            let personIDs = Set(neededPeople.map(\.id))
            let domains = Set(neededPeople.filter { !$0.companyManual }.compactMap { ItemSyncStore.syncWorkDomain(email: $0.email) })
            let companyIDs = Set(neededPeople.compactMap(\.companyID)).union(drained.orphanCleanupCompanyIDs)
            let mode: ItemSyncStore.ReconcileMode = drained.isBackgroundSync
                ? .backgroundSync(activeAccount: currentAccount)
                : .localUserAction(
                    ItemSyncStore.LocalActionForeignTargets(
                        directPersonIDs: personIDs,
                        orphanCleanupCompanyIDs: drained.orphanCleanupCompanyIDs
                    )
                )
            try ItemSyncStore.reconcileCompaniesAndPeople(
                scope: ItemSyncStore.CompanyReconcileScope(
                    domains: domains,
                    companyIDs: companyIDs,
                    personIDs: personIDs,
                    createMissingAutoCompanies: .none
                ),
                mode: mode,
                in: db,
                at: date
            )
        }
    }
}

// MARK: - ItemSyncStore

/// Bridges `AppDatabase` tables (`people`, `companies`, `labels`, `spaces`, `ownerEmails`)
/// with `ItemSyncMerge` through `syncItems` (U1, U2, U4, U5, U12, U13, U15).
/// When `enabled` is `false` (default: `ItemSync.enabled`), no exchange runs and the database
/// is never modified by sync operations.
public struct ItemSyncStore: Sendable {
    public let database: AppDatabase
    public let writer: String
    public let accountHash: String
    public let enabled: Bool
    let skipFastPaths: Bool

    public init(
        database: AppDatabase,
        writer: String,
        accountHash: String,
        enabled: Bool = ItemSync.enabled
    ) {
        self.init(
            database: database,
            writer: writer,
            accountHash: accountHash,
            enabled: enabled,
            skipFastPaths: false
        )
    }

    init(
        database: AppDatabase,
        writer: String,
        accountHash: String,
        enabled: Bool,
        skipFastPaths: Bool
    ) {
        self.database = database
        self.writer = writer
        self.accountHash = accountHash
        self.enabled = enabled
        self.skipFastPaths = skipFastPaths
        if enabled {
            if !database.isItemSyncTrackingEnabled || database.reconciledItemSyncAccount == nil {
                try? database.configureItemSyncTracking(enabled: true, reconcileWhenAccountUnset: accountHash.isEmpty)
            }
        } else if database.isItemSyncTrackingEnabled {
            try? database.clearItemSyncReconciledMarkerIfPresent()
        }
    }

    // MARK: - Public Exchange Surface

    /// Marks `accountHash` as the active account for subsequent local edits (U13) and runs a
    /// one-time full reconcile for `accountHash` in the same transaction as recording the marker
    /// whenever the database has not yet been reconciled for `accountHash`.
    /// Does not modify or delete any local data or prior account baselines.
    public func activateAccount() throws {
        guard enabled, !accountHash.isEmpty else { return }
        try database.activateItemSyncAccountAndReconcile(accountHash)
    }

    /// Dirty items eligible for upload under `accountHash` (including unbound local edits,
    /// unconfirmed in-flight uploads belonging to `accountHash`, and any never-synced
    /// company/label/space dependencies referenced by queued people).
    /// Returns `[]` while `enabled` is `false` (U13, U15, AC2).
    public func dirtyItemKeys() throws -> [ItemSyncKey] {
        guard enabled, !accountHash.isEmpty else { return [] }
        if !database.isItemSyncTrackingEnabled || database.reconciledItemSyncAccount == nil {
            try database.configureItemSyncTracking(enabled: true)
        }
        return try database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT kind, id FROM syncItems
                WHERE (accountHash = ? AND (dirty = 1 OR pendingUpload IS NOT NULL))
                   OR (accountHash = '' AND dirty = 1)
                """, arguments: [accountHash])
            var keys = Set(rows.map { ItemSyncKey(kind: $0["kind"], id: $0["id"]) })

            // Ensure a migrated or edited promise brings its never-synced custom/edited status
            // (both current and historical statuses referenced in `promiseEvents`) and referenced
            // person along so receiving Macs resolve history labels and Reopen identically.
            let promiseIDs = keys.filter { $0.kind == ItemSyncKind.promise }.map(\.id)
            for promiseID in promiseIDs {
                var referencedStatuses = Set<String>()
                if let row = try Row.fetchOne(
                    db,
                    sql: "SELECT status, personID FROM promises WHERE id = ?",
                    arguments: [promiseID]
                ) {
                    let statusID: String = row["status"]
                    referencedStatuses.insert(statusID)
                    if let personID: String = row["personID"],
                       try Self.needsDependencyUpload(kind: ItemSyncKind.person, id: personID, table: "people", accountHash: accountHash, in: db) {
                        keys.insert(ItemSyncKey(kind: ItemSyncKind.person, id: personID))
                    }
                }
                let historyStatuses = try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT statusID FROM (
                            SELECT newValue AS statusID FROM promiseEvents
                            WHERE promiseID = ? AND kind IN ('created', 'status') AND newValue <> ''
                            UNION
                            SELECT oldValue AS statusID FROM promiseEvents
                            WHERE promiseID = ? AND kind = 'status' AND oldValue <> ''
                        )
                        """,
                    arguments: [promiseID, promiseID]
                )
                referencedStatuses.formUnion(historyStatuses)
                for statusID in referencedStatuses {
                    if try Self.needsPromiseStatusDependencyUpload(id: statusID, accountHash: accountHash, in: db) {
                        keys.insert(ItemSyncKey(kind: ItemSyncKind.promiseStatus, id: statusID))
                    }
                }
            }

            // Ensure a migrated or newly edited person always brings its never-synced company,
            // label, and explicit space along so receiving Macs resolve every reference (AC2).
            let personIDs = keys.filter { $0.kind == ItemSyncKind.person }.map(\.id)
            for personID in personIDs {
                if let row = try Row.fetchOne(
                    db,
                    sql: "SELECT companyID, labelID FROM people WHERE id = ?",
                    arguments: [personID]
                ) {
                    if let companyID: String = row["companyID"],
                       try Self.needsDependencyUpload(kind: ItemSyncKind.company, id: companyID, table: "companies", accountHash: accountHash, in: db) {
                        keys.insert(ItemSyncKey(kind: ItemSyncKind.company, id: companyID))
                    }
                    if let labelID: String = row["labelID"],
                       try Self.needsDependencyUpload(kind: ItemSyncKind.label, id: labelID, table: "labels", accountHash: accountHash, in: db) {
                        keys.insert(ItemSyncKey(kind: ItemSyncKind.label, id: labelID))
                    }
                }
                if let spaceID = try String.fetchOne(
                    db,
                    sql: "SELECT spaceID FROM personSpaces WHERE personID = ?",
                    arguments: [personID]
                ), try Self.needsDependencyUpload(kind: ItemSyncKind.space, id: spaceID, table: "spaces", accountHash: accountHash, in: db) {
                    keys.insert(ItemSyncKey(kind: ItemSyncKind.space, id: spaceID))
                }
            }
            return keys.sorted()
        }
    }

    private static let factoryPromiseStatusesByID: [String: PromiseStatus] = Dictionary(
        uniqueKeysWithValues: PromiseStatus.defaults.map { ($0.id, $0) }
    )

    private static func needsPromiseStatusDependencyUpload(
        id: String,
        accountHash: String,
        in db: Database
    ) throws -> Bool {
        guard try needsDependencyUpload(
            kind: ItemSyncKind.promiseStatus,
            id: id,
            table: "promiseStatuses",
            accountHash: accountHash,
            in: db
        ) else { return false }
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM promiseStatuses WHERE id = ?", arguments: [id]) else {
            return false
        }
        return !Self.isUntouchedFactoryPromiseStatus(row)
    }

    private static func isUntouchedFactoryPromiseStatus(_ row: Row) -> Bool {
        let id: String = row["id"]
        guard let factory = Self.factoryPromiseStatusesByID[id] else { return false }
        return (row["name"] as String) == factory.name
            && (row["stage"] as String) == factory.stage.rawValue
            && (row["color"] as String) == factory.hex
            && (row["description"] as String) == factory.description
            && (row["position"] as Int) == factory.position
            && (row["isDefault"] as Bool) == factory.isDefault
            && (row["deletedAt"] as String?) == nil
    }

    private static func needsDependencyUpload(
        kind: String,
        id: String,
        table: String,
        accountHash: String,
        in db: Database
    ) throws -> Bool {
        let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) ?? false
        guard exists else { return false }
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT accountHash, acceptedSnapshot FROM syncItems WHERE kind = ? AND id = ?",
            arguments: [kind, id]
        ) else {
            // Pre-migration / never-synced dependency: include it with the person upload.
            return true
        }
        let rowAccount: String = row["accountHash"]
        let accepted: String? = row["acceptedSnapshot"]
        // Never leak an untouched item that belongs to another account (U13).
        if !rowAccount.isEmpty && rowAccount != accountHash {
            return false
        }
        return accepted == nil
    }

    /// Builds and records the next outgoing `ItemRecord` for `(kind, id)`.
    /// Returns `nil` when `enabled` is `false`, the item belongs to another account (U13),
    /// or there is no difference from the accepted baseline.
    public func prepareUpload(kind: String, id: String) throws -> ItemRecord? {
        guard enabled, !accountHash.isEmpty, !writer.isEmpty else { return nil }
        if !database.isItemSyncTrackingEnabled || database.reconciledItemSyncAccount == nil {
            try database.configureItemSyncTracking(enabled: true)
        }
        return try database.writer.writeWithoutAutoPersonReconcile { db in
            let state = try Self.fetchState(kind: kind, id: id, in: db)
            if let state, !state.accountHash.isEmpty, state.accountHash != accountHash {
                // Items bound to another account are never uploaded until edited after switching (U13).
                return nil
            }
            let effectiveBaseline: ItemSyncBaseline? = state?.baseline

            // Preserve an unconfirmed in-flight upload attempt unchanged.
            if let pending = effectiveBaseline?.pendingUpload {
                return pending.snapshot
            }

            guard ItemSyncKind.supportedKinds.contains(kind) else {
                if var state, state.dirty {
                    state.dirty = false
                    try Self.saveState(state, in: db)
                }
                return nil
            }

            let fieldStamps = state?.fieldStamps ?? [:]
            guard let local = try buildLocalRecord(
                kind: kind,
                id: id,
                baseline: effectiveBaseline,
                fieldStamps: fieldStamps,
                pendingDelete: state?.pendingDelete ?? false,
                dirty: state?.dirty ?? false,
                stateUpdatedAt: state?.updatedAt ?? "",
                in: db
            ) else {
                // Row vanished locally without an explicit tombstone (U8) or is an empty owner card (U12).
                if var state {
                    state.dirty = false
                    state.dirtyAt = ""
                    state.fieldStamps = [:]
                    try Self.saveState(state, in: db)
                }
                return nil
            }

            guard let prepared = ItemSyncMerge.prepareUpload(
                baseline: effectiveBaseline,
                local: local,
                writer: writer
            ) else {
                // Local state already equals accepted snapshot: clear dirty flag without uploading.
                if var state {
                    state.accountHash = accountHash
                    state.pendingDelete = false
                    state.dirty = false
                    state.dirtyAt = ""
                    state.fieldStamps = [:]
                    try Self.saveState(state, in: db)
                }
                return nil
            }

            let nowStamp = AppDatabase.timestamp(database.syncClock())
            var nextBaseline = effectiveBaseline ?? ItemSyncBaseline(accepted: nil)
            nextBaseline.pendingUpload = prepared.pending
            let activeStamps: [String: ItemFieldStamp]
            if local.isDeleted {
                if let deletedStamp = fieldStamps[Self.deletedAtStampKey] {
                    activeStamps = [Self.deletedAtStampKey: deletedStamp]
                } else {
                    activeStamps = [:]
                }
            } else {
                activeStamps = Self.prunedFieldStamps(
                    fieldStamps,
                    local: local.content,
                    accepted: effectiveBaseline?.accepted?.content
                )
            }
            let nextState = SyncItemState(
                kind: kind,
                id: id,
                accountHash: accountHash,
                serverRevision: effectiveBaseline?.accepted?.version?.revision ?? 0,
                serverWriter: effectiveBaseline?.accepted?.version?.writer ?? "",
                baseline: nextBaseline,
                pendingDelete: state?.pendingDelete ?? false,
                // Clear dirty while this exact snapshot is in flight under `accountHash`;
                // `pendingUpload` keeps it queued for `accountHash` without leaking to another account (U13),
                // and any subsequent local edit sets `dirty = 1` again.
                dirty: false,
                dirtyAt: "",
                fieldStamps: activeStamps,
                updatedAt: nowStamp
            )
            try Self.saveState(nextState, in: db)
            return prepared.outgoing
        }
    }

    /// Prepares outgoing `ItemRecord`s for all dirty items in canonical dependency order.
    /// Returns `[]` while `enabled` is `false` (U15).
    public func preparePendingUploads() throws -> [ItemRecord] {
        guard enabled, !accountHash.isEmpty, !writer.isEmpty else { return [] }
        var result: [ItemRecord] = []
        for key in try dirtyItemKeys() {
            if let outgoing = try prepareUpload(kind: key.kind, id: key.id) {
                result.append(outgoing)
            }
        }
        return result
    }

    /// Confirms that `uploaded` was accepted by the server (U4, U6).
    /// Keeps `dirty = true` if concurrent local edits happened after `prepareUpload`.
    public func confirmUpload(_ uploaded: ItemRecord) throws {
        guard enabled, !accountHash.isEmpty else { return }
        if !database.isItemSyncTrackingEnabled || database.reconciledItemSyncAccount == nil {
            try database.configureItemSyncTracking(enabled: true)
        }
        try database.writer.writeWithoutAutoPersonReconcile { db in
            let state = try Self.fetchState(kind: uploaded.kind, id: uploaded.id, in: db)
            if let state, !state.accountHash.isEmpty, state.accountHash != accountHash {
                return
            }
            let effectiveBaseline: ItemSyncBaseline? = state?.baseline
            let confirmedBaseline = ItemSyncMerge.confirmUpload(baseline: effectiveBaseline, uploaded: uploaded)

            let existingStamps = state?.fieldStamps ?? [:]
            var stillDirty = false
            var remainingStamps: [String: ItemFieldStamp] = [:]
            var nextPendingDelete = false

            let checkPendingDelete = uploaded.isDeleted ? false : (state?.pendingDelete ?? false)
            if ItemSyncKind.supportedKinds.contains(uploaded.kind),
               let currentLocal = try buildLocalRecord(
                   kind: uploaded.kind,
                   id: uploaded.id,
                   baseline: confirmedBaseline,
                   fieldStamps: existingStamps,
                   pendingDelete: checkPendingDelete,
                   dirty: state?.dirty ?? false,
                   stateUpdatedAt: state?.updatedAt ?? "",
                   in: db
               ) {
                // If local DB still differs from confirmed `uploaded` (edit or delete made while in flight),
                // retain dirty=1 and the stamps for those newer fields so the next upload sends them.
                if ItemSyncMerge.prepareUpload(
                    baseline: confirmedBaseline,
                    local: currentLocal,
                    writer: writer
                ) != nil {
                    stillDirty = true
                    if currentLocal.isDeleted {
                        nextPendingDelete = true
                        if let deletedStamp = existingStamps[Self.deletedAtStampKey] {
                            remainingStamps = [Self.deletedAtStampKey: deletedStamp]
                        }
                    } else {
                        remainingStamps = Self.prunedFieldStamps(
                            existingStamps,
                            local: currentLocal.content,
                            accepted: confirmedBaseline.accepted?.content
                        )
                    }
                }
            }

            let nowStamp = AppDatabase.timestamp(database.syncClock())
            let nextState = SyncItemState(
                kind: uploaded.kind,
                id: uploaded.id,
                accountHash: accountHash,
                serverRevision: uploaded.version?.revision ?? 0,
                serverWriter: uploaded.version?.writer ?? "",
                baseline: confirmedBaseline,
                pendingDelete: nextPendingDelete,
                dirty: stillDirty,
                dirtyAt: stillDirty ? ((state?.dirtyAt.isEmpty == false) ? state!.dirtyAt : nowStamp) : "",
                fieldStamps: remainingStamps,
                updatedAt: nowStamp
            )
            try Self.saveState(nextState, in: db)
        }
    }

    /// Merges a remote `ItemRecord` with local state and applies the result in a single
    /// SQLite transaction with dirty triggers suppressed (U1, U2, U4, U5, U12, U15).
    @discardableResult
    public func applyRemote(_ server: ItemRecord) throws -> ItemApplyResult {
        try applyRemoteBatch([server]).first ?? ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
    }

    /// Merges a batch of remote `ItemRecord`s in a single SQLite transaction with dirty triggers
    /// suppressed, reconciling `preservedPeopleNames` once for the entire batch.
    @discardableResult
    public func applyRemoteBatch(_ servers: [ItemRecord]) throws -> [ItemApplyResult] {
        guard !servers.isEmpty else { return [] }
        guard enabled, !accountHash.isEmpty else {
            return Array(repeating: ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false), count: servers.count)
        }
        if !database.isItemSyncTrackingEnabled || database.reconciledItemSyncAccount == nil {
            try database.configureItemSyncTracking(enabled: true)
        }
        return try database.writer.writeWithoutAutoPersonReconcile { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                arguments: [AppDatabase.syncItemsApplyingKey, Data([1])]
            )
            defer {
                try? db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [AppDatabase.syncItemsApplyingKey]
                )
            }

            var results: [ItemApplyResult] = []
            results.reserveCapacity(servers.count)
            var personNameChanges: [(personID: String, source: AppDatabase.PersonNameChangeSource)] = []
            var remoteDomainProofCache: [String: RemoteDomainOwnerProof] = [:]
            for server in servers {
                results.append(
                    try applyRemoteInTransaction(
                        server,
                        personNameChanges: &personNameChanges,
                        remoteDomainProofCache: &remoteDomainProofCache,
                        in: db
                    )
                )
            }
            if !personNameChanges.isEmpty {
                try AppDatabase.reconcilePreservedPeopleNames(personNameChanges, in: db)
            }
            return results
        }
    }

    private struct RemoteDomainOwnerProof {
        let activeOwner: String?
        let hasWWWOwner: Bool
        let claimCount: Int
        let soleClaimant: String?
    }

    private func applyRemoteInTransaction(
        _ server: ItemRecord,
        personNameChanges: inout [(personID: String, source: AppDatabase.PersonNameChangeSource)],
        remoteDomainProofCache: inout [String: RemoteDomainOwnerProof],
        in db: Database
    ) throws -> ItemApplyResult {
            let state = try Self.fetchState(kind: server.kind, id: server.id, in: db)
            if let state, !state.accountHash.isEmpty, state.accountHash != accountHash {
                // Local item belongs to a prior account and was not edited after switching:
                // never overwrite local data and never merge prior-account data into the new account (R8, U13).
                return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
            }
            let effectiveBaseline: ItemSyncBaseline? = state?.baseline
            let existingStamps = state?.fieldStamps ?? [:]
            let nowStamp = AppDatabase.timestamp(database.syncClock())

            // Unknown item kinds are stored verbatim in `syncItems` and never applied (U1).
            guard ItemSyncKind.supportedKinds.contains(server.kind) else {
                let outcome = ItemSyncMerge.merge(
                    baseline: effectiveBaseline,
                    local: effectiveBaseline?.accepted,
                    server: server
                )
                let nextState = SyncItemState(
                    kind: server.kind,
                    id: server.id,
                    accountHash: accountHash,
                    serverRevision: outcome.baseline?.accepted?.version?.revision ?? server.version?.revision ?? 0,
                    serverWriter: outcome.baseline?.accepted?.version?.writer ?? server.version?.writer ?? "",
                    baseline: outcome.baseline,
                    pendingDelete: false,
                    dirty: false,
                    dirtyAt: "",
                    fieldStamps: [:],
                    updatedAt: nowStamp
                )
                try Self.saveState(nextState, in: db)
                return ItemApplyResult(
                    applied: true,
                    needsUpload: false,
                    recognizedPendingUpload: outcome.recognizedPendingUpload
                )
            }

            // Clean stale or exact-duplicate server delivery requires no re-apply or upload (AC2).
            if let state, !state.dirty, !state.pendingDelete, state.baseline?.pendingUpload == nil,
               let acceptedRecord = state.baseline?.accepted,
               let acceptedVersion = acceptedRecord.version,
               let serverVersion = server.version {
                let isStale = serverVersion.revision < acceptedVersion.revision
                let isExactDuplicate = serverVersion == acceptedVersion
                    && server.tombstone == acceptedRecord.tombstone
                    && (server.isDeleted || server.content == acceptedRecord.content)
                if isStale || isExactDuplicate {
                    return ItemApplyResult(
                        applied: true,
                        needsUpload: false,
                        recognizedPendingUpload: false
                    )
                }
            }

            // Capture pre-apply company/person state for O(1) incremental reconciliation.
            var preApplyCompanyDomains: [String] = []
            var preApplyCompanyClaimed: [String] = []
            var preApplyCompanyAuto: Int?
            let preApplyCompanyWasDeleted = server.kind == ItemSyncKind.company
                && ((state?.pendingDelete == true) || (state?.baseline?.accepted?.isDeleted == true))
            var preApplyPersonEmail: String?
            var preApplyPersonCompanyID: String?
            var preApplyPersonCompanyManual = false
            if server.kind == ItemSyncKind.company {
                preApplyCompanyAuto = try Int.fetchOne(
                    db.cachedStatement(sql: "SELECT auto FROM companies WHERE id = ?"),
                    arguments: [server.id]
                )
                if preApplyCompanyAuto != nil || state != nil {
                    preApplyCompanyDomains = try String.fetchAll(
                        db.cachedStatement(sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid"),
                        arguments: [server.id]
                    )
                    preApplyCompanyClaimed = try Self.loadEffectiveClaimedCompanyDomains(
                        for: server.id,
                        activeDomains: preApplyCompanyDomains,
                        in: db
                    )
                }
            } else if server.kind == ItemSyncKind.person {
                if let row = try Row.fetchOne(
                    db.cachedStatement(sql: "SELECT email, companyID, companyManual FROM people WHERE id = ?"),
                    arguments: [server.id]
                ) {
                    preApplyPersonEmail = row["email"]
                    preApplyPersonCompanyID = row["companyID"]
                    preApplyPersonCompanyManual = (row["companyManual"] as Int) != 0
                }
            }

            let local = try buildLocalRecord(
                kind: server.kind,
                id: server.id,
                baseline: effectiveBaseline,
                fieldStamps: existingStamps,
                pendingDelete: state?.pendingDelete ?? false,
                dirty: state?.dirty ?? false,
                stateUpdatedAt: state?.updatedAt ?? "",
                in: db
            )
            let outcome = ItemSyncMerge.merge(
                baseline: effectiveBaseline,
                local: local,
                server: server
            )

            var needsUpload = outcome.needsUpload
            var effectiveMerged = outcome.merged
            var effectiveBaselineToSave = outcome.baseline

            if !effectiveMerged.isDeleted {
                let nowMicros = AppDatabase.syncMicroseconds(database.syncClock())
                var adjustedMerged = false
                if effectiveMerged.kind == ItemSyncKind.promise {
                    if Self.promoteOrphanedCommentReplies(
                        in: &effectiveMerged,
                        writer: writer,
                        nowMicros: nowMicros
                    ) {
                        adjustedMerged = true
                    }
                    if Self.enforceCutOrDeletedQuotes(
                        in: &effectiveMerged,
                        local: local,
                        server: server,
                        writer: writer,
                        nowMicros: nowMicros
                    ) {
                        adjustedMerged = true
                    }
                } else if effectiveMerged.kind == ItemSyncKind.promiseStatus {
                    if Self.enforceValidPromiseStatusDefault(
                        in: &effectiveMerged,
                        writer: writer,
                        nowMicros: nowMicros
                    ) {
                        adjustedMerged = true
                    }
                }
                if adjustedMerged {
                    needsUpload = effectiveMerged.content != server.content
                }
            }

            var reconcileScope = CompanyReconcileScope()
            var overrideClaimedDomains: [String: [String]] = [:]
            var appliedNewCompanyAuto = false
            var appliedNewCompanyClaimed: [String] = []
            var appliedPersonEmail: String?
            var appliedPersonCompanyID: String?
            var appliedPersonCompanyManual = false
            var appliedPersonSuppressed = false

            if effectiveMerged.isDeleted {
                if effectiveMerged.kind == ItemSyncKind.company {
                    try applyCompanyDeletion(id: effectiveMerged.id, in: db)
                    let affectedDomains = Set(preApplyCompanyDomains.compactMap(CompanyDomain.normalize))
                        .union(preApplyCompanyClaimed)
                    reconcileScope = CompanyReconcileScope(
                        domains: affectedDomains,
                        domainsWithChangedClaims: affectedDomains,
                        companyIDs: [server.id],
                        companiesWithDroppedDomains: [server.id]
                    )
                }
            } else {
                let applyDetails = try applyMergedRecord(
                    effectiveMerged,
                    clearDeferredManualCompany: preApplyPersonCompanyManual && preApplyPersonCompanyID == nil,
                    personNameChanges: &personNameChanges,
                    in: db
                )
                if applyDetails.suppressedOwnerPerson {
                    // Empty person row matching an owner email is dropped cleanly without re-upload (U12).
                    needsUpload = false
                    effectiveMerged = server
                    appliedPersonSuppressed = true
                }
                switch effectiveMerged.kind {
                case ItemSyncKind.company:
                    let newClaimed = applyDetails.companyClaimedDomains ?? []
                    appliedNewCompanyClaimed = newClaimed
                    if newClaimed != preApplyCompanyClaimed {
                        try Self.replaceCompanyDomainClaims(newClaimed, for: server.id, in: db)
                    }
                    let normalizedPreActive = Set(preApplyCompanyDomains.compactMap(CompanyDomain.normalize))
                    let preEffectiveClaimed = Set(preApplyCompanyClaimed).union(normalizedPreActive)
                    let affectedDomains = preEffectiveClaimed.union(newClaimed)
                    let newAuto = Self.boolValue(effectiveMerged.content.fields["auto"]) ?? false
                    appliedNewCompanyAuto = newAuto
                    let droppedOrDowngraded = !preEffectiveClaimed.isSubset(of: Set(newClaimed))
                        || (preApplyCompanyAuto == 0 && newAuto)
                    let autoChanged = preApplyCompanyAuto == nil || ((preApplyCompanyAuto != 0) != newAuto)
                    let changedClaims = autoChanged
                        ? affectedDomains
                        : preEffectiveClaimed.symmetricDifference(newClaimed)
                    reconcileScope = CompanyReconcileScope(
                        domains: affectedDomains,
                        domainsWithChangedClaims: changedClaims,
                        companyIDs: [server.id],
                        companiesWithDroppedDomains: droppedOrDowngraded ? [server.id] : []
                    )
                    overrideClaimedDomains[server.id] = newClaimed
                case ItemSyncKind.person:
                    appliedPersonEmail = applyDetails.appliedPersonEmail
                    appliedPersonCompanyID = applyDetails.appliedPersonCompanyID
                    appliedPersonCompanyManual = applyDetails.appliedPersonCompanyManual
                    let domains = Set([preApplyPersonEmail, appliedPersonEmail].compactMap { $0.flatMap(Self.syncWorkDomain(email:)) })
                    let companyIDs = Set([preApplyPersonCompanyID, appliedPersonCompanyID].compactMap { $0 })
                    let personIDs: Set<String> = appliedPersonSuppressed ? [] : [server.id]
                    reconcileScope = CompanyReconcileScope(
                        domains: domains,
                        companyIDs: companyIDs,
                        personIDs: personIDs
                    )
                case ItemSyncKind.ownerEmails:
                    reconcileScope = CompanyReconcileScope(
                        domains: applyDetails.erasedOwnerDomains,
                        companyIDs: applyDetails.erasedOwnerCompanyIDs
                    )
                default:
                    break
                }
            }

            // Never re-introduce permanently erased quote text into `syncItems` (`acceptedSnapshot`
            // or `lastLiveContent`) when pulling a stale peer revision that still carries it.
            if effectiveMerged.kind == ItemSyncKind.promise, var baseline = effectiveBaselineToSave {
                let deletedTargets = Self.deletedQuoteTargets(in: effectiveMerged)
                if deletedTargets.scrubPromise || !deletedTargets.eventIDs.isEmpty {
                    let scrubPromiseSet: Set<String> = deletedTargets.scrubPromise ? [effectiveMerged.id] : []
                    let scrubEventsMap: [String: Set<String>] = deletedTargets.eventIDs.isEmpty ? [:] : [effectiveMerged.id: deletedTargets.eventIDs]
                    if var acceptedRecord = baseline.accepted {
                        _ = Self.scrubPromiseContent(
                            &acceptedRecord.content,
                            promiseID: effectiveMerged.id,
                            scrubPromiseQuoteFor: scrubPromiseSet,
                            scrubEventsByPromise: scrubEventsMap
                        )
                        baseline.accepted = acceptedRecord
                    }
                    if var liveContent = baseline.lastLiveContent {
                        _ = Self.scrubPromiseContent(
                            &liveContent,
                            promiseID: effectiveMerged.id,
                            scrubPromiseQuoteFor: scrubPromiseSet,
                            scrubEventsByPromise: scrubEventsMap
                        )
                        baseline.lastLiveContent = liveContent
                    }
                    effectiveBaselineToSave = baseline
                }
            }

            let nextPendingDelete = effectiveMerged.isDeleted && needsUpload
            let nextFieldStamps: [String: ItemFieldStamp]
            if needsUpload {
                if let tombstone = effectiveMerged.tombstone {
                    nextFieldStamps = [Self.deletedAtStampKey: .edited(updatedAt: tombstone.deletedAt, writer: tombstone.writer)]
                } else {
                    nextFieldStamps = Self.differingFieldStamps(
                        local: effectiveMerged.content,
                        accepted: effectiveBaselineToSave?.accepted?.content
                    )
                }
            } else {
                nextFieldStamps = [:]
            }

            let accepted = effectiveBaselineToSave?.accepted
            let nextState = SyncItemState(
                kind: server.kind,
                id: server.id,
                accountHash: accountHash,
                serverRevision: accepted?.version?.revision ?? server.version?.revision ?? 0,
                serverWriter: accepted?.version?.writer ?? server.version?.writer ?? "",
                baseline: effectiveBaselineToSave,
                pendingDelete: nextPendingDelete,
                dirty: needsUpload,
                dirtyAt: needsUpload ? nowStamp : "",
                fieldStamps: nextFieldStamps,
                updatedAt: nowStamp
            )
            try Self.saveState(nextState, in: db)

            // Enforce single live open default promise status after `syncItems` reflects `nextState` (AC9).
            if !effectiveMerged.isDeleted, effectiveMerged.kind == ItemSyncKind.promiseStatus {
                try enforceSingleDefaultPromiseStatus(in: db)
            }

            // If a previously non-live company just came into `companies` (e.g. concurrent live edit
            // revived a deleted company), restore any deferred manual person links (unsent or synced)
            // that reconciliation had cleared while the company was deleted, BEFORE domain ownership runs.
            var restoredManualPeopleForCompany: Set<String> = []
            if !effectiveMerged.isDeleted,
               effectiveMerged.kind == ItemSyncKind.company,
               preApplyCompanyAuto == nil {
                restoredManualPeopleForCompany = try Self.restoreManualPersonLinksForRevivedCompany(
                    id: effectiveMerged.id,
                    activeAccount: accountHash,
                    writer: writer,
                    includeLegacySyncItemsScan: preApplyCompanyWasDeleted,
                    in: db
                )
                reconcileScope.personIDs.formUnion(restoredManualPeopleForCompany)
            }

            if effectiveMerged.kind == ItemSyncKind.company || effectiveMerged.kind == ItemSyncKind.ownerEmails {
                remoteDomainProofCache.removeAll(keepingCapacity: true)
            }

            // O(1) fast paths for common remote applies before invoking full scoped reconciliation.
            // A non-manual person never skips reconciliation solely because pre-apply and incoming
            // `companyID` are equal: skipping is allowed only when the deterministic domain owner
            // (or absence of any claimant) is proven to yield the exact same `companyID`.
            var handledByFastPath = false
            if !skipFastPaths && !effectiveMerged.isDeleted {
                if effectiveMerged.kind == ItemSyncKind.person && !appliedPersonSuppressed {
                    let companyExistsForAccountStmt = try db.cachedStatement(sql: """
                        SELECT EXISTS(
                            SELECT 1 FROM companies c
                            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                            WHERE c.id = ?
                              AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                        )
                        """)
                    if appliedPersonCompanyManual {
                        if let oldEmail = preApplyPersonEmail,
                           oldEmail == appliedPersonEmail,
                           preApplyPersonCompanyID == appliedPersonCompanyID,
                           preApplyPersonCompanyManual == true {
                            if try appliedPersonCompanyID == nil
                                || (Bool.fetchOne(companyExistsForAccountStmt, arguments: [appliedPersonCompanyID!, accountHash]) == true) {
                                handledByFastPath = true
                            }
                        }
                    } else if !preApplyPersonCompanyManual,
                              let email = appliedPersonEmail {
                        let provenTarget: String??
                        if let domain = Self.syncWorkDomain(email: email) {
                            let proof: RemoteDomainOwnerProof
                            if let cached = remoteDomainProofCache[domain] {
                                proof = cached
                            } else {
                                let row = try Row.fetchOne(
                                    db.cachedStatement(sql: """
                                        SELECT
                                            (SELECT cd.companyID FROM companyDomains cd
                                             JOIN companies c ON c.id = cd.companyID
                                             LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                                             WHERE cd.domain = ?
                                               AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                                             LIMIT 1) AS activeOwner,
                                            (SELECT cd.companyID FROM companyDomains cd
                                             LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                                             WHERE cd.domain = ?
                                               AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                                             LIMIT 1) AS wwwOwner,
                                            COUNT(cl.companyID) AS claimCount,
                                            MIN(cl.companyID) AS soleClaimant
                                        FROM syncCompanyDomainClaims cl
                                        LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cl.companyID
                                        WHERE cl.domain = ?
                                          AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                                        """),
                                    arguments: [domain, accountHash, "www." + domain, accountHash, domain, accountHash]
                                )
                                proof = RemoteDomainOwnerProof(
                                    activeOwner: row?["activeOwner"],
                                    hasWWWOwner: (row?["wwwOwner"] as String?) != nil,
                                    claimCount: row?["claimCount"] ?? 0,
                                    soleClaimant: row?["soleClaimant"]
                                )
                                remoteDomainProofCache[domain] = proof
                            }
                            if let activeOwner = proof.activeOwner,
                               !proof.hasWWWOwner,
                               proof.claimCount == 1,
                               proof.soleClaimant == activeOwner {
                                provenTarget = .some(activeOwner)
                            } else if proof.activeOwner == nil && !proof.hasWWWOwner && proof.claimCount == 0 {
                                provenTarget = .some(nil)
                            } else {
                                provenTarget = nil
                            }
                        } else {
                            provenTarget = .some(nil)
                        }

                        if let target = provenTarget,
                           preApplyPersonCompanyID == nil || preApplyPersonCompanyID == target {
                            if appliedPersonCompanyID == target {
                                handledByFastPath = true
                            } else if try appliedPersonCompanyID == nil
                                || (Bool.fetchOne(companyExistsForAccountStmt, arguments: [appliedPersonCompanyID!, accountHash]) != true) {
                                try db.cachedStatement(sql: "UPDATE people SET companyID = ? WHERE id = ?")
                                    .execute(arguments: [target, server.id])
                                handledByFastPath = true
                            }
                        }
                    }
                } else if effectiveMerged.kind == ItemSyncKind.company,
                          preApplyCompanyAuto == nil,
                          !appliedNewCompanyAuto,
                          restoredManualPeopleForCompany.isEmpty {
                    if appliedNewCompanyClaimed.isEmpty {
                        handledByFastPath = true
                    } else {
                        let countClaimsStmt = try db.cachedStatement(sql: """
                            SELECT count(*) FROM syncCompanyDomainClaims cl
                            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cl.companyID
                            WHERE cl.domain = ?
                              AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                            """)
                        // Check ALL rows in `companyDomains` (including foreign accounts) so we
                        // never attempt a blind INSERT over a foreign company's domain row.
                        let existingActiveStmt = try db.cachedStatement(
                            sql: "SELECT companyID FROM companyDomains WHERE domain = ? OR domain = ? LIMIT 1"
                        )
                        var allUncontested = true
                        for dom in appliedNewCompanyClaimed {
                            let claimCount = try Int.fetchOne(countClaimsStmt, arguments: [dom, accountHash]) ?? 0
                            if claimCount > 1 {
                                allUncontested = false
                                break
                            }
                            if try String.fetchOne(existingActiveStmt, arguments: [dom, "www." + dom]) != nil {
                                allUncontested = false
                                break
                            }
                        }
                        if allUncontested {
                            let insertDomainStmt = try db.cachedStatement(
                                sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)"
                            )
                            let unlinkedCandidatesStmt = try db.cachedStatement(sql: """
                                SELECT p.id, p.email FROM people p
                                LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                                WHERE p.companyID IS NULL AND p.companyManual = 0
                                  AND substr(p.email, instr(p.email, '@') + 1) IN (?, ?)
                                  AND (COALESCE(s.accountHash, '') = '' OR s.accountHash = ?)
                                """)
                            let linkPersonStmt = try db.cachedStatement(
                                sql: "UPDATE people SET companyID = ? WHERE id = ?"
                            )
                            let now = database.syncClock()
                            for dom in appliedNewCompanyClaimed {
                                try insertDomainStmt.execute(arguments: [dom, server.id])
                                for row in try Row.fetchAll(unlinkedCandidatesStmt, arguments: [dom, "www." + dom, accountHash]) {
                                    let pid: String = row["id"]
                                    let email: String = row["email"]
                                    guard Self.syncWorkDomain(email: email) == dom else { continue }
                                    try linkPersonStmt.execute(arguments: [server.id, pid])
                                    try Self.queueUnsyncedItemForUpload(kind: ItemSyncKind.person, id: pid, activeAccount: accountHash, at: now, in: db)
                                }
                            }
                            handledByFastPath = true
                        }
                    }
                }
            }

            // Reconcile ONLY affected company domains, companies, and people deterministically
            // after `syncItems` reflects `nextState` (AC1, AC6, AC12).
            if !handledByFastPath && !reconcileScope.isEmpty {
                try Self.reconcileCompaniesAndPeople(
                    scope: reconcileScope,
                    mode: .backgroundSync(activeAccount: accountHash),
                    overrideClaimedDomains: overrideClaimedDomains,
                    alreadyInApplyGuard: true,
                    in: db,
                    at: database.syncClock()
                )
                remoteDomainProofCache.removeAll(keepingCapacity: true)
            }

            return ItemApplyResult(
                applied: true,
                needsUpload: needsUpload,
                recognizedPendingUpload: outcome.recognizedPendingUpload
            )
    }

    // MARK: - SyncItems Persistence

    static func fetchState(kind: String, id: String, in db: Database) throws -> SyncItemState? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT * FROM syncItems WHERE kind = ? AND id = ?",
            arguments: [kind, id]
        ) else { return nil }

        let decoder = JSONDecoder()
        let accepted: ItemRecord? = (row["acceptedSnapshot"] as String?).flatMap {
            try? decoder.decode(ItemRecord.self, from: Data($0.utf8))
        }
        let lastLive: ItemContent? = (row["lastLiveContent"] as String?).flatMap {
            try? decoder.decode(ItemContent.self, from: Data($0.utf8))
        }
        let pending: ItemPendingUpload? = (row["pendingUpload"] as String?).flatMap {
            try? decoder.decode(ItemPendingUpload.self, from: Data($0.utf8))
        }
        let baseline: ItemSyncBaseline?
        if accepted != nil || lastLive != nil || pending != nil {
            baseline = ItemSyncBaseline(accepted: accepted, lastLiveContent: lastLive, pendingUpload: pending)
        } else {
            baseline = nil
        }

        let stampsRaw: String = row["fieldStamps"] ?? "{}"
        let fieldStamps = (try? decoder.decode([String: ItemFieldStamp].self, from: Data(stampsRaw.utf8))) ?? [:]

        return SyncItemState(
            kind: row["kind"],
            id: row["id"],
            accountHash: row["accountHash"],
            serverRevision: row["serverRevision"],
            serverWriter: row["serverWriter"],
            baseline: baseline,
            pendingDelete: (row["pendingDelete"] as Int) != 0,
            dirty: (row["dirty"] as Int) != 0,
            dirtyAt: row["dirtyAt"],
            fieldStamps: fieldStamps,
            updatedAt: row["updatedAt"]
        )
    }

    private static func saveState(_ state: SyncItemState, in db: Database) throws {
        let acceptedJSON = try state.baseline?.accepted.map(AppDatabase.encodeSyncJSON)
        let lastLiveJSON = try state.baseline?.lastLiveContent.map(AppDatabase.encodeSyncJSON)
        let pendingJSON = try state.baseline?.pendingUpload.map(AppDatabase.encodeSyncJSON)
        let stampsJSON = try AppDatabase.encodeSyncJSON(state.fieldStamps)

        try db.execute(sql: """
            INSERT INTO syncItems(
                kind, id, accountHash, serverRevision, serverWriter,
                acceptedSnapshot, lastLiveContent, pendingUpload,
                pendingDelete, dirty, dirtyAt, fieldStamps, updatedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(kind, id) DO UPDATE SET
                accountHash = excluded.accountHash,
                serverRevision = excluded.serverRevision,
                serverWriter = excluded.serverWriter,
                acceptedSnapshot = excluded.acceptedSnapshot,
                lastLiveContent = excluded.lastLiveContent,
                pendingUpload = excluded.pendingUpload,
                pendingDelete = excluded.pendingDelete,
                dirty = excluded.dirty,
                dirtyAt = excluded.dirtyAt,
                fieldStamps = excluded.fieldStamps,
                updatedAt = excluded.updatedAt
            """, arguments: [
                state.kind,
                state.id,
                state.accountHash,
                state.serverRevision,
                state.serverWriter,
                acceptedJSON,
                lastLiveJSON,
                pendingJSON,
                state.pendingDelete ? 1 : 0,
                state.dirty ? 1 : 0,
                state.dirtyAt,
                stampsJSON,
                state.updatedAt
            ])
    }

    // MARK: - Local Item Assembly (SQLite -> ItemRecord)

    private func buildLocalRecord(
        kind: String,
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        pendingDelete: Bool = false,
        dirty: Bool = false,
        stateUpdatedAt: String = "",
        in db: Database
    ) throws -> ItemRecord? {
        try Self.buildLocalRecord(
            kind: kind,
            id: id,
            baseline: baseline,
            fieldStamps: fieldStamps,
            writer: writer,
            pendingDelete: pendingDelete,
            dirty: dirty,
            stateUpdatedAt: stateUpdatedAt,
            in: db
        )
    }

    static func buildLocalRecord(
        kind: String,
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        pendingDelete: Bool = false,
        dirty: Bool = false,
        stateUpdatedAt: String = "",
        in db: Database
    ) throws -> ItemRecord? {
        switch kind {
        case ItemSyncKind.person:
            return try buildPersonRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.company:
            return try buildCompanyRecord(
                id: id,
                baseline: baseline,
                fieldStamps: fieldStamps,
                writer: writer,
                pendingDelete: pendingDelete,
                dirty: dirty,
                stateUpdatedAt: stateUpdatedAt,
                in: db
            )
        case ItemSyncKind.label:
            return try buildLabelRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.space:
            return try buildSpaceRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.ownerEmails:
            return try buildOwnerEmailsRecord(id: id, baseline: baseline, in: db)
        case ItemSyncKind.promiseStatus:
            return try buildPromiseStatusRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.promise:
            return try buildPromiseRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        default:
            return nil
        }
    }

    private static let personKnownFields: Set<String> = [
        "email", "name", "role", "about", "labelID", "companyID", "companyManual", "photo", "spaceID", "createdAt"
    ]

    private static func buildPersonRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM people WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let email: String = row["email"]
        let name: String = row["name"]
        let role: String = row["role"]
        let about: String = row["about"]
        let labelID: String? = row["labelID"]
        let companyID: String? = row["companyID"]
        let companyManual: Bool = row["companyManual"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let photoRow = try Row.fetchOne(
            db,
            sql: "SELECT image, updatedAt FROM personPhotos WHERE personID = ?",
            arguments: [id]
        )
        let photoData: Data? = photoRow?["image"]
        let photoUpdatedAt: String? = photoRow?["updatedAt"]
        let spaceID = try String.fetchOne(
            db,
            sql: "SELECT spaceID FROM personSpaces WHERE personID = ?",
            arguments: [id]
        )

        // Never export an empty person card whose email belongs to the owner (U12).
        let owners = try AppDatabase.ownerEmails(in: db)
        if owners.contains(email),
           Self.isEmptyOwnerPerson(
               role: role,
               about: about,
               labelID: labelID,
               companyManual: companyManual,
               hasPhoto: photoData != nil,
               spaceID: spaceID
           ) {
            return nil
        }

        let accepted = baseline?.accepted
        let editedAfterCreate = updatedAt != createdAt
        let rowMicros = editedAfterCreate ? AppDatabase.syncMicroseconds(timestamp: updatedAt) : nil
        let photoMicros = photoUpdatedAt.flatMap(AppDatabase.syncMicroseconds(timestamp:)) ?? rowMicros

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.personKnownFields,
            knownTexts: [],
            knownChildren: []
        )

        func set(
            _ key: String,
            _ value: ItemSyncValue,
            matchesAccepted: ((ItemSyncValue, ItemSyncValue) -> Bool)? = nil,
            fallback: () -> ItemFieldStamp
        ) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                matchesAccepted: matchesAccepted,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        let ownerFallback: () -> ItemFieldStamp = {
            .preSync(source: .owner, updatedAt: rowMicros, writer: writer)
        }
        let autoFallback: () -> ItemFieldStamp = {
            .preSync(source: .automaticOrFactory, updatedAt: rowMicros, writer: writer)
        }
        let emptyOrOwnerFallback: (ItemSyncValue) -> () -> ItemFieldStamp = { value in
            {
                if !value.isFilled {
                    return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
                }
                return .preSync(source: .owner, updatedAt: rowMicros, writer: writer)
            }
        }

        set("email", .string(email), matchesAccepted: Self.normalizedEmailMatches, fallback: ownerFallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
        })
        set("name", .string(name), fallback: name.isEmpty ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : autoFallback)
        set("role", .string(role), fallback: emptyOrOwnerFallback(.string(role)))
        set("about", .string(about), fallback: emptyOrOwnerFallback(.string(about)))
        set("labelID", labelID.map(ItemSyncValue.string) ?? .null, matchesAccepted: Self.normalizedUUIDMatches, fallback: emptyOrOwnerFallback(labelID.map(ItemSyncValue.string) ?? .null))
        let syncedCompanyID = baseline?.pendingUpload?.snapshot.content.fields["companyID"]
            ?? accepted?.content.fields["companyID"]
        let boundCompanyStamp = fieldStamps["companyID"].map { Self.bindWriter($0, writer: writer) }
        let deferredManualCompanyID = (companyManual && companyID == nil)
            ? try Self.loadDeferredManualCompanyID(for: id, in: db)
            : nil
        if !companyManual, fieldStamps["companyID"] == nil {
            if let syncedCompanyID {
                content.fields["companyID"] = syncedCompanyID
            } else if accepted != nil {
                // Keep omitted `companyID` for an accepted non-manual person so derived
                // domain-based linking never triggers echo uploads (AC2, AC12).
            } else {
                set("companyID", companyID.map(ItemSyncValue.string) ?? .null, matchesAccepted: Self.normalizedUUIDMatches, fallback: autoFallback)
            }
        } else if companyManual, companyID == nil, let deferredManualCompanyID {
            // Preserve the user's manual company selection while that company is tombstoned,
            // both for already-synced links (no echo uploads) and for unsent local edits.
            if let syncedCompanyID,
               Self.uuidStringValue(syncedCompanyID) == deferredManualCompanyID,
               boundCompanyStamp == nil || boundCompanyStamp == syncedCompanyID.stamp {
                content.fields["companyID"] = syncedCompanyID
            } else {
                set("companyID", .string(deferredManualCompanyID), matchesAccepted: Self.normalizedUUIDMatches, fallback: ownerFallback)
            }
        } else if companyManual, companyID == nil,
                  let syncedCompanyID,
                  boundCompanyStamp == nil || boundCompanyStamp == syncedCompanyID.stamp,
                  let syncedCID = Self.uuidStringValue(syncedCompanyID),
                  try Self.isCompanyExplicitlyDeleted(id: syncedCID, in: db) {
            // Legacy fallback when a synced dangling pointer was cleared before deferred storage existed.
            content.fields["companyID"] = syncedCompanyID
        } else {
            set("companyID", companyID.map(ItemSyncValue.string) ?? .null, matchesAccepted: Self.normalizedUUIDMatches, fallback: companyManual ? ownerFallback : autoFallback)
        }
        set("companyManual", .bool(companyManual), fallback: companyManual ? ownerFallback : autoFallback)
        set("photo", photoData.map(ItemSyncValue.blob) ?? .null, fallback: {
            if photoData == nil {
                return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
            }
            return .preSync(source: .owner, updatedAt: photoMicros, writer: writer)
        })
        set("spaceID", spaceID.map(ItemSyncValue.string) ?? .null, matchesAccepted: Self.normalizedUUIDMatches, fallback: emptyOrOwnerFallback(spaceID.map(ItemSyncValue.string) ?? .null))

        return ItemRecord(
            kind: ItemSyncKind.person,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static let companyKnownFields: Set<String> = ["name", "description", "auto", "logo", "createdAt"]
    private static let companyDomainKnownFields: Set<String> = ["domain", "position"]

    private static func buildCompanyRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        pendingDelete: Bool,
        dirty: Bool,
        stateUpdatedAt: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM companies WHERE id = ?", arguments: [id]) else {
            guard pendingDelete else { return nil }
            let deletedAt: Int64
            let deletedWriter: String
            if let stamp = fieldStamps[Self.deletedAtStampKey] {
                switch Self.bindWriter(stamp, writer: writer) {
                case .edited(let updatedAt, let stampWriter):
                    deletedAt = updatedAt
                    deletedWriter = stampWriter
                case .preSync(_, let updatedAt, let stampWriter):
                    deletedAt = updatedAt ?? AppDatabase.syncMicroseconds(timestamp: stateUpdatedAt) ?? 0
                    deletedWriter = stampWriter.isEmpty ? writer : stampWriter
                }
            } else {
                deletedAt = AppDatabase.syncMicroseconds(timestamp: stateUpdatedAt) ?? 0
                deletedWriter = writer
            }
            return ItemRecord(
                kind: ItemSyncKind.company,
                id: id,
                version: baseline?.accepted?.version,
                incorporatedVersions: baseline?.accepted?.incorporatedVersions ?? [:],
                content: .empty,
                tombstone: ItemTombstone(deletedAt: deletedAt, writer: deletedWriter)
            )
        }
        let name: String = row["name"]
        let description: String = row["description"]
        let auto: Bool = row["auto"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let indexedClaims = try Self.loadIndexedCompanyDomainClaims(for: id, in: db)
        let domains: [String]
        if !indexedClaims.isEmpty {
            domains = indexedClaims
        } else {
            let active = try String.fetchAll(
                db,
                sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid",
                arguments: [id]
            )
            domains = Self.deduplicatedNormalizedDomains(active)
        }
        let logoRow = try Row.fetchOne(
            db,
            sql: "SELECT image, updatedAt FROM companyLogos WHERE companyID = ?",
            arguments: [id]
        )
        let logoData: Data? = logoRow?["image"]
        let logoUpdatedAt: String? = logoRow?["updatedAt"]

        let accepted = baseline?.accepted
        let editedAfterCreate = updatedAt != createdAt
        let rowMicros = editedAfterCreate ? AppDatabase.syncMicroseconds(timestamp: updatedAt) : nil
        let logoMicros = logoUpdatedAt.flatMap(AppDatabase.syncMicroseconds(timestamp:)) ?? rowMicros
        let baseSource: ItemFieldSource = auto ? .automaticOrFactory : .owner

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.companyKnownFields,
            knownTexts: [],
            knownChildren: ["domains"]
        )

        func set(_ key: String, _ value: ItemSyncValue, fallback: () -> ItemFieldStamp) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        let defaultFallback: () -> ItemFieldStamp = {
            .preSync(source: baseSource, updatedAt: rowMicros, writer: writer)
        }
        set("name", .string(name), fallback: name.isEmpty ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : defaultFallback)
        set("description", .string(description), fallback: description.isEmpty ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : defaultFallback)
        set("auto", .bool(auto), fallback: defaultFallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
        })
        set("logo", logoData.map(ItemSyncValue.blob) ?? .null, fallback: {
            if logoData == nil {
                return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
            }
            return .preSync(source: .owner, updatedAt: logoMicros, writer: writer)
        })

        var domainRows: [String: ItemChildRow] = [:]
        let acceptedDomains = accepted?.content.children["domains"]?.rows ?? [:]
        var acceptedDomainKeyByNormalized: [String: String] = [:]
        for key in acceptedDomains.keys.sorted() {
            if let norm = CompanyDomain.normalize(key), acceptedDomainKeyByNormalized[norm] == nil {
                acceptedDomainKeyByNormalized[norm] = key
            }
        }
        for (index, domain) in domains.enumerated() {
            let rowID = acceptedDomainKeyByNormalized[domain] ?? domain
            let acceptedRow = acceptedDomains[rowID]
            var rowFields = (acceptedRow?.fields ?? [:]).filter { !Self.companyDomainKnownFields.contains($0.key) }
            let rowTexts = acceptedRow?.texts ?? [:]

            let domainStampKey = Self.childStampKey("domains", rowID: domain, field: "domain")
            if let domainField = resolvedOptionalChildField(
                stampKey: domainStampKey,
                fieldName: "domain",
                value: .string(domain),
                acceptedRow: acceptedRow,
                fieldStamps: fieldStamps,
                writer: writer,
                matchesAccepted: Self.normalizedDomainMatches,
                isOmittedDefault: { value in
                    if case .string(let s) = value { return CompanyDomain.normalize(rowID) == s }
                    return false
                },
                fallback: defaultFallback
            ) {
                rowFields["domain"] = domainField
            }
            let posStampKey = Self.childStampKey("domains", rowID: domain, field: "position")
            if let posField = resolvedOptionalChildField(
                stampKey: posStampKey,
                fieldName: "position",
                value: .int(Int64(index)),
                acceptedRow: acceptedRow,
                fieldStamps: fieldStamps,
                writer: writer,
                isOmittedDefault: { _ in true },
                fallback: defaultFallback
            ) {
                rowFields["position"] = posField
            }
            domainRows[rowID] = ItemChildRow(id: rowID, fields: rowFields, texts: rowTexts)
        }
        if !domainRows.isEmpty {
            content.children["domains"] = ItemChildCollection(strategy: .byID, rows: domainRows)
        }

        return ItemRecord(
            kind: ItemSyncKind.company,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static let labelKnownFields: Set<String> = ["name", "icon", "color", "position", "createdAt"]
    private static let defaultLabelIDs: Set<String> = Set(
        AppDatabase.defaultLabels.map {
            AppDatabase.uuidV5(namespace: AppDatabase.labelNamespace, name: $0.type).uuidString
        }
    )

    private static func buildLabelRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM labels WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let name: String = row["name"]
        let icon: String = row["icon"]
        let color: String = row["color"]
        let position: Int = row["position"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let accepted = baseline?.accepted
        let isFactoryUntouched = Self.defaultLabelIDs.contains(id) && updatedAt == createdAt
        let rowMicros = updatedAt == createdAt ? nil : AppDatabase.syncMicroseconds(timestamp: updatedAt)
        let source: ItemFieldSource = isFactoryUntouched ? .automaticOrFactory : .owner

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.labelKnownFields,
            knownTexts: [],
            knownChildren: []
        )

        func set(
            _ key: String,
            _ value: ItemSyncValue,
            isOmittedDefault: ((ItemSyncValue) -> Bool)? = nil,
            fallback: () -> ItemFieldStamp
        ) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                isOmittedDefault: isOmittedDefault,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        let fallback: () -> ItemFieldStamp = {
            .preSync(source: source, updatedAt: rowMicros, writer: isFactoryUntouched ? "" : writer)
        }
        set("name", .string(name), fallback: fallback)
        set("icon", .string(icon), isOmittedDefault: { $0 == .string("bookmark") || $0 == .string("") }, fallback: fallback)
        set("color", .string(color), isOmittedDefault: { $0 == .string("gray") || $0 == .string("") }, fallback: fallback)
        set("position", .int(Int64(position)), isOmittedDefault: { $0 == .int(0) }, fallback: fallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: isFactoryUntouched ? nil : AppDatabase.syncMicroseconds(timestamp: createdAt), writer: isFactoryUntouched ? "" : writer)
        })

        return ItemRecord(
            kind: ItemSyncKind.label,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static let spaceKnownFields: Set<String> = [
        "name", "description", "icon", "color", "context", "position", "createdAt"
    ]
    private static let spaceResourceKnownFields: Set<String> = ["url", "urlKey", "title", "position"]

    private static func buildSpaceRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM spaces WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let name: String = row["name"]
        let description: String = row["description"]
        let icon: String = row["icon"]
        let color: String = row["color"]
        let context: String = row["context"]
        let position: Int = row["position"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let resourceRows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM spaceResources WHERE spaceID = ? ORDER BY position, rowid",
            arguments: [id]
        )

        let accepted = baseline?.accepted
        let isFactoryPersonal = id == AppDatabase.personalSpaceID.uuidString && updatedAt == createdAt
        let rowMicros = updatedAt == createdAt ? nil : AppDatabase.syncMicroseconds(timestamp: updatedAt)
        let source: ItemFieldSource = isFactoryPersonal ? .automaticOrFactory : .owner

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.spaceKnownFields,
            knownTexts: [],
            knownChildren: ["resources"]
        )

        func set(_ key: String, _ value: ItemSyncValue, fallback: () -> ItemFieldStamp) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        let fallback: () -> ItemFieldStamp = {
            .preSync(source: source, updatedAt: rowMicros, writer: isFactoryPersonal ? "" : writer)
        }
        let emptyAwareFallback: (String) -> () -> ItemFieldStamp = { text in
            {
                if text.isEmpty {
                    return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: "")
                }
                return .preSync(source: source, updatedAt: rowMicros, writer: isFactoryPersonal ? "" : writer)
            }
        }

        set("name", .string(name), fallback: fallback)
        set("description", .string(description), fallback: emptyAwareFallback(description))
        set("icon", .string(icon), fallback: emptyAwareFallback(icon))
        set("color", .string(color), fallback: emptyAwareFallback(color))
        set("context", .string(context), fallback: emptyAwareFallback(context))
        set("position", .int(Int64(position)), fallback: fallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: isFactoryPersonal ? nil : AppDatabase.syncMicroseconds(timestamp: createdAt), writer: isFactoryPersonal ? "" : writer)
        })

        var children: [String: ItemChildRow] = [:]
        let acceptedResources = accepted?.content.children["resources"]?.rows ?? [:]
        let acceptedResourceKeys = acceptedResources.keys.sorted()
        for resRow in resourceRows {
            let resID: String = resRow["id"]
            let url: String = resRow["url"]
            let urlKey: String = resRow["urlKey"]
            let title: String = resRow["title"]
            let resPos: Int = resRow["position"]

            let acceptedByID = acceptedResources[resID]
            var fields: [String: ItemField] = [:]
            var texts: [String: String] = [:]
            var unknownSources: [ItemChildRow] = []
            if let byID = acceptedByID { unknownSources.append(byID) }
            for key in acceptedResourceKeys where key != resID {
                guard let row = acceptedResources[key] else { continue }
                let storedKey = Self.nonEmptyStringValue(row.fields["urlKey"])
                let normalizedKey = Self.nonEmptyStringValue(row.fields["url"]).flatMap {
                    try? NormalizedNoteLink.normalize($0, title: "").urlKey
                }
                if storedKey == urlKey || normalizedKey == urlKey {
                    unknownSources.append(row)
                }
            }
            for source in unknownSources {
                for (k, v) in source.fields where !Self.spaceResourceKnownFields.contains(k) {
                    fields[k] = fields[k].flatMap { ItemSyncMerge.mergeField(accepted: nil, local: $0, server: v) } ?? v
                }
                for (k, v) in source.texts {
                    texts[k] = texts[k].flatMap { ItemSyncMerge.mergeLongText(accepted: nil, local: $0, server: v) } ?? v
                }
            }

            let urlField = resolvedOptionalChildField(
                stampKey: Self.childStampKey("resources", rowID: resID, field: "url"),
                fieldName: "url",
                value: .string(url),
                acceptedRow: acceptedByID,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: fallback
            )
            if let urlField {
                fields["url"] = urlField
            }
            let urlKeyStampKey = Self.childStampKey("resources", rowID: resID, field: "urlKey")
            let urlStampKey = Self.childStampKey("resources", rowID: resID, field: "url")
            if let urlField,
               fieldStamps[urlStampKey] != nil || fieldStamps[urlKeyStampKey] != nil {
                // Keep `url` and `urlKey` on the exact same stamp after any URL edit (AC7).
                fields["urlKey"] = ItemField(value: .string(urlKey), stamp: urlField.stamp)
            } else if let urlKeyField = resolvedOptionalChildField(
                stampKey: urlKeyStampKey,
                fieldName: "urlKey",
                value: .string(urlKey),
                acceptedRow: acceptedByID,
                fieldStamps: fieldStamps,
                writer: writer,
                isOmittedDefault: { value in
                    if case .string(let s) = value {
                        return (try? NormalizedNoteLink.normalize(url, title: title).urlKey) == s
                    }
                    return false
                },
                fallback: { urlField?.stamp ?? fallback() }
            ) {
                fields["urlKey"] = urlKeyField
            }
            for (fieldName, value) in [
                ("title", ItemSyncValue.string(title)),
                ("position", ItemSyncValue.int(Int64(resPos)))
            ] {
                let stampKey = Self.childStampKey("resources", rowID: resID, field: fieldName)
                if let resolved = resolvedOptionalChildField(
                    stampKey: stampKey,
                    fieldName: fieldName,
                    value: value,
                    acceptedRow: acceptedByID,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    fallback: fallback
                ) {
                    fields[fieldName] = resolved
                }
            }
            children[resID] = ItemChildRow(id: resID, fields: fields, texts: texts)
        }
        if !children.isEmpty {
            content.children["resources"] = ItemChildCollection(
                strategy: .byIDAndSecondaryKey("urlKey"),
                rows: children
            )
        }

        return ItemRecord(
            kind: ItemSyncKind.space,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static func buildOwnerEmailsRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        in db: Database
    ) throws -> ItemRecord? {
        let emails = try String.fetchAll(db, sql: "SELECT email FROM ownerEmails ORDER BY email")
        let accepted = baseline?.accepted
        if emails.isEmpty && accepted == nil {
            return nil
        }

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: [],
            knownTexts: [],
            knownChildren: ["emails"]
        )
        let acceptedRows = accepted?.content.children["emails"]?.rows ?? [:]
        var acceptedKeyByNormalized: [String: String] = [:]
        for key in acceptedRows.keys.sorted() {
            let norm = PersonEmail.normalize(key)
            if PersonEmail.isValid(norm), acceptedKeyByNormalized[norm] == nil {
                acceptedKeyByNormalized[norm] = key
            }
        }
        var rows: [String: ItemChildRow] = [:]
        for email in emails {
            let normalized = PersonEmail.normalize(email)
            guard PersonEmail.isValid(normalized) else { continue }
            if let acceptedKey = acceptedKeyByNormalized[normalized], let existing = acceptedRows[acceptedKey] {
                rows[acceptedKey] = existing
            } else {
                rows[normalized] = ItemChildRow(id: normalized)
            }
        }
        if !rows.isEmpty {
            content.children["emails"] = ItemChildCollection(strategy: .appendOnly, rows: rows)
        }

        return ItemRecord(
            kind: ItemSyncKind.ownerEmails,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static let promiseStatusKnownFields: Set<String> = [
        "name", "stage", "color", "description", "position", "isDefault", "deletedAt"
    ]

    private static func buildPromiseStatusRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM promiseStatuses WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let name: String = row["name"]
        let stage: String = row["stage"]
        let color: String = row["color"]
        let description: String = row["description"]
        let position: Int = row["position"]
        let isDefault: Bool = row["isDefault"]
        let deletedAt: String? = row["deletedAt"]

        let accepted = baseline?.accepted
        let factory = Self.factoryPromiseStatusesByID[id]

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.promiseStatusKnownFields,
            knownTexts: [],
            knownChildren: []
        )

        func set(_ key: String, _ value: ItemSyncValue, fallback: () -> ItemFieldStamp) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        func preSyncStamp(matchesFactory: Bool, value: ItemSyncValue) -> ItemFieldStamp {
            if matchesFactory || !value.isFilled {
                return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: "")
            }
            return .preSync(source: .owner, updatedAt: nil, writer: writer)
        }

        set("name", .string(name), fallback: { preSyncStamp(matchesFactory: factory?.name == name, value: .string(name)) })
        set("stage", .string(stage), fallback: { preSyncStamp(matchesFactory: factory?.stage.rawValue == stage, value: .string(stage)) })
        set("color", .string(color), fallback: { preSyncStamp(matchesFactory: factory?.hex == color, value: .string(color)) })
        set("description", .string(description), fallback: { preSyncStamp(matchesFactory: factory?.description == description, value: .string(description)) })
        set("position", .int(Int64(position)), fallback: { preSyncStamp(matchesFactory: factory?.position == position, value: .int(Int64(position))) })
        let syncedIsDefault = baseline?.pendingUpload?.snapshot.content.fields["isDefault"]
            ?? accepted?.content.fields["isDefault"]
        if fieldStamps["isDefault"] == nil,
           let syncedIsDefault,
           syncedIsDefault.value != .bool(isDefault) {
            // Local default-status fallback/demotion adjusts SQLite without an explicit owner edit;
            // keep the synced `isDefault` field until the owner explicitly changes the default (AC9).
            content.fields["isDefault"] = syncedIsDefault
        } else {
            set("isDefault", .bool(isDefault), fallback: { preSyncStamp(matchesFactory: factory?.isDefault == isDefault, value: .bool(isDefault)) })
        }
        let deletedVal: ItemSyncValue = deletedAt.map(ItemSyncValue.string) ?? .null
        set("deletedAt", deletedVal, fallback: {
            if let deletedAt {
                return .preSync(source: .owner, updatedAt: AppDatabase.syncMicroseconds(timestamp: deletedAt), writer: writer)
            }
            return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: "")
        })

        return ItemRecord(
            kind: ItemSyncKind.promiseStatus,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    private static let promiseKnownFields: Set<String> = [
        "title", "description", "status", "direction", "personID", "personName",
        "dueDate", "dueText", "cardID", "quote", "quoteAt", "quoteSpeaker",
        "closedAt", "createdAt"
    ]
    private static let promiseLinkKnownFields: Set<String> = ["url", "urlKey", "title", "createdAt"]
    private static let promiseCommentKnownFields: Set<String> = [
        "parentID", "author", "agentName", "body", "createdAt", "updatedAt"
    ]
    private static let promiseEventKnownFields: Set<String> = [
        "kind", "agent", "field", "oldValue", "newValue", "cardID",
        "quote", "quoteAt", "quoteSpeaker", "url", "note", "seq", "createdAt"
    ]
    private static let promiseQuoteSourceKnownFields: Set<String> = [
        "ownerKind", "ownerID", "recordingID", "channel", "startUS", "wordCount", "ambiguous", "atWord",
        "cutState", "cutPiece", "cutRecordingID", "cutOriginStartUS", "cutSourceTitle", "cutRestoreUntil", "cutDeletedAt"
    ]
    static func quoteSourceRowKey(ownerKind: String, stableOwnerID: String) -> String {
        "\(ownerKind):\(stableOwnerID)"
    }

    private static func fallbackPromiseEventID(promiseID: String, row: Row) -> String {
        AppDatabase.legacyPromiseEventID(
            promiseID: promiseID,
            localID: row["id"],
            kind: row["kind"],
            agent: row["agent"],
            field: row["field"],
            oldValue: row["oldValue"],
            newValue: row["newValue"],
            createdAt: row["createdAt"]
        )
    }

    private static func buildPromiseRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM promises WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let title: String = row["title"]
        let description: String = row["description"]
        let status: String = row["status"]
        let direction: String = row["direction"]
        let personID: String? = row["personID"]
        let personName: String = row["personName"]
        let dueDate: String = row["dueDate"]
        let dueText: String = row["dueText"]
        let cardID: String? = row["cardID"]
        let quote: String = row["quote"]
        let quoteAt: Int? = row["quoteAt"]
        let quoteSpeaker: String = row["quoteSpeaker"]
        let closedAt: String? = row["closedAt"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let accepted = baseline?.accepted
        let editedAfterCreate = updatedAt != createdAt
        let rowMicros = editedAfterCreate ? AppDatabase.syncMicroseconds(timestamp: updatedAt) : AppDatabase.syncMicroseconds(timestamp: createdAt)

        var content = Self.preservedUnknownContent(
            from: accepted?.content,
            knownFields: Self.promiseKnownFields,
            knownTexts: [],
            knownChildren: ["links", "comments", "events", "quoteSources"]
        )

        func set(_ key: String, _ value: ItemSyncValue, fallback: () -> ItemFieldStamp) {
            if let field = resolvedField(
                key: key,
                value: value,
                accepted: accepted,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: fallback
            ) {
                content.fields[key] = field
            }
        }

        let ownerFallback: () -> ItemFieldStamp = {
            .preSync(source: .owner, updatedAt: rowMicros, writer: writer)
        }
        let emptyAwareFallback: (ItemSyncValue) -> () -> ItemFieldStamp = { value in
            {
                if !value.isFilled {
                    return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
                }
                return .preSync(source: .owner, updatedAt: rowMicros, writer: writer)
            }
        }

        set("title", .string(title), fallback: ownerFallback)
        set("description", .string(description), fallback: emptyAwareFallback(.string(description)))
        set("status", .string(status), fallback: ownerFallback)
        set("direction", .string(direction), fallback: ownerFallback)
        let personIDVal: ItemSyncValue = personID.map(ItemSyncValue.string) ?? .null
        set("personID", personIDVal, fallback: emptyAwareFallback(personIDVal))
        set("personName", .string(personName), fallback: ownerFallback)
        set("dueDate", .string(dueDate), fallback: emptyAwareFallback(.string(dueDate)))
        set("dueText", .string(dueText), fallback: emptyAwareFallback(.string(dueText)))
        let cardIDVal: ItemSyncValue = cardID.map(ItemSyncValue.string) ?? .null
        set("cardID", cardIDVal, fallback: emptyAwareFallback(cardIDVal))
        set("quote", .string(quote), fallback: emptyAwareFallback(.string(quote)))
        let quoteAtVal: ItemSyncValue = quoteAt.map { .int(Int64($0)) } ?? .null
        set("quoteAt", quoteAtVal, fallback: emptyAwareFallback(quoteAtVal))
        set("quoteSpeaker", .string(quoteSpeaker), fallback: emptyAwareFallback(.string(quoteSpeaker)))
        let closedAtVal: ItemSyncValue = closedAt.map(ItemSyncValue.string) ?? .null
        set("closedAt", closedAtVal, fallback: {
            if let closedAt {
                return .preSync(source: .owner, updatedAt: AppDatabase.syncMicroseconds(timestamp: closedAt) ?? rowMicros, writer: writer)
            }
            return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
        })
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
        })

        // 1. Owned child collection `links` (deduplicated by `urlKey`, AC3).
        let linkRows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM promiseLinks WHERE promiseID = ? ORDER BY createdAt, id",
            arguments: [id]
        )
        let acceptedLinks = accepted?.content.children["links"]?.rows ?? [:]
        let acceptedLinkKeys = acceptedLinks.keys.sorted()
        var links: [String: ItemChildRow] = [:]
        for linkRow in linkRows {
            let linkID: String = linkRow["id"]
            let url: String = linkRow["url"]
            let urlKey: String = linkRow["urlKey"]
            let linkTitle: String = linkRow["title"]
            let linkCreatedAt: String = linkRow["createdAt"]

            let acceptedByID = acceptedLinks[linkID]
            var fields: [String: ItemField] = [:]
            var texts: [String: String] = [:]
            var unknownSources: [ItemChildRow] = []
            if let byID = acceptedByID { unknownSources.append(byID) }
            for key in acceptedLinkKeys where key != linkID {
                guard let candidate = acceptedLinks[key] else { continue }
                let storedKey = Self.nonEmptyStringValue(candidate.fields["urlKey"])
                let normalizedKey = Self.nonEmptyStringValue(candidate.fields["url"]).flatMap {
                    try? NormalizedNoteLink.normalize($0, title: "").urlKey
                }
                if storedKey == urlKey || normalizedKey == urlKey {
                    unknownSources.append(candidate)
                }
            }
            for source in unknownSources {
                for (k, v) in source.fields where !Self.promiseLinkKnownFields.contains(k) {
                    fields[k] = fields[k].flatMap { ItemSyncMerge.mergeField(accepted: nil, local: $0, server: v) } ?? v
                }
                for (k, v) in source.texts {
                    texts[k] = texts[k].flatMap { ItemSyncMerge.mergeLongText(accepted: nil, local: $0, server: v) } ?? v
                }
            }

            let linkMicros = AppDatabase.syncMicroseconds(timestamp: linkCreatedAt)
            let linkFallback: () -> ItemFieldStamp = {
                .preSync(source: .owner, updatedAt: linkMicros, writer: writer)
            }
            let linkURLField = resolvedOptionalChildField(
                stampKey: Self.childStampKey("links", rowID: linkID, field: "url"),
                fieldName: "url",
                value: .string(url),
                acceptedRow: acceptedByID,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: linkFallback
            )
            if let linkURLField {
                fields["url"] = linkURLField
            }
            let linkURLStampKey = Self.childStampKey("links", rowID: linkID, field: "url")
            let linkURLKeyStampKey = Self.childStampKey("links", rowID: linkID, field: "urlKey")
            if let linkURLField,
               fieldStamps[linkURLStampKey] != nil || fieldStamps[linkURLKeyStampKey] != nil {
                fields["urlKey"] = ItemField(value: .string(urlKey), stamp: linkURLField.stamp)
            } else if let linkURLKeyField = resolvedOptionalChildField(
                stampKey: linkURLKeyStampKey,
                fieldName: "urlKey",
                value: .string(urlKey),
                acceptedRow: acceptedByID,
                fieldStamps: fieldStamps,
                writer: writer,
                isOmittedDefault: { value in
                    if case .string(let s) = value {
                        return (try? NormalizedNoteLink.normalize(url, title: linkTitle).urlKey) == s
                    }
                    return false
                },
                fallback: { linkURLField?.stamp ?? linkFallback() }
            ) {
                fields["urlKey"] = linkURLKeyField
            }
            for (fieldName, value, fallback) in [
                ("title", ItemSyncValue.string(linkTitle), {
                    linkTitle.isEmpty
                        ? ItemFieldStamp.preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
                        : ItemFieldStamp.preSync(source: .owner, updatedAt: linkMicros, writer: writer)
                }),
                ("createdAt", ItemSyncValue.string(linkCreatedAt), {
                    ItemFieldStamp.preSync(source: .automaticOrFactory, updatedAt: linkMicros, writer: writer)
                })
            ] {
                if let field = resolvedOptionalChildField(
                    stampKey: Self.childStampKey("links", rowID: linkID, field: fieldName),
                    fieldName: fieldName,
                    value: value,
                    acceptedRow: acceptedByID,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    fallback: fallback
                ) {
                    fields[fieldName] = field
                }
            }
            links[linkID] = ItemChildRow(id: linkID, fields: fields, texts: texts)
        }
        if !links.isEmpty {
            content.children["links"] = ItemChildCollection(
                strategy: .byIDAndSecondaryKey("urlKey"),
                rows: links
            )
        }

        // 2. Owned child collection `comments` (keyed by comment UUID).
        let commentRows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM promiseComments WHERE promiseID = ? ORDER BY createdAt, id",
            arguments: [id]
        )
        let acceptedComments = accepted?.content.children["comments"]?.rows ?? [:]
        var comments: [String: ItemChildRow] = [:]
        for commentRow in commentRows {
            let commentID: String = commentRow["id"]
            let parentID: String? = commentRow["parentID"]
            let author: String = commentRow["author"]
            let agentName: String = commentRow["agentName"]
            let body: String = commentRow["body"]
            let cCreatedAt: String = commentRow["createdAt"]
            let cUpdatedAt: String = commentRow["updatedAt"]

            let acceptedRow = acceptedComments[commentID]
            var fields = (acceptedRow?.fields ?? [:]).filter { !Self.promiseCommentKnownFields.contains($0.key) }
            let texts = acceptedRow?.texts ?? [:]

            let createdMicros = AppDatabase.syncMicroseconds(timestamp: cCreatedAt)
            let updatedMicros = AppDatabase.syncMicroseconds(timestamp: cUpdatedAt) ?? createdMicros
            let createFallback: () -> ItemFieldStamp = {
                .preSync(source: .owner, updatedAt: createdMicros, writer: writer)
            }
            let editFallback: () -> ItemFieldStamp = {
                .preSync(source: .owner, updatedAt: updatedMicros, writer: writer)
            }
            let commentPairs: [(String, ItemSyncValue, () -> ItemFieldStamp)] = [
                ("parentID", parentID.map(ItemSyncValue.string) ?? .null, parentID == nil ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : createFallback),
                ("author", .string(author), createFallback),
                ("agentName", .string(agentName), agentName.isEmpty ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : createFallback),
                ("body", .string(body), editFallback),
                ("createdAt", .string(cCreatedAt), { .preSync(source: .automaticOrFactory, updatedAt: createdMicros, writer: writer) }),
                ("updatedAt", .string(cUpdatedAt), editFallback)
            ]
            for (fieldName, value, fallback) in commentPairs {
                let isOmitted: ((ItemSyncValue) -> Bool)? = fieldName == "updatedAt"
                    ? { $0 == .string(cCreatedAt) }
                    : nil
                if let field = resolvedOptionalChildField(
                    stampKey: Self.childStampKey("comments", rowID: commentID, field: fieldName),
                    fieldName: fieldName,
                    value: value,
                    acceptedRow: acceptedRow,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    isOmittedDefault: isOmitted,
                    fallback: fallback
                ) {
                    fields[fieldName] = field
                }
            }
            comments[commentID] = ItemChildRow(id: commentID, fields: fields, texts: texts)
        }
        // Preserve future-version comments that could not be stored in SQLite (e.g. unknown author kind, U1, AC10).
        for (commentID, acceptedRow) in acceptedComments where comments[commentID] == nil {
            if !Self.canStorePromiseCommentLocally(acceptedRow) {
                comments[commentID] = acceptedRow
            }
        }
        if !comments.isEmpty {
            content.children["comments"] = ItemChildCollection(strategy: .byID, rows: comments)
        }

        // 3. Owned child collection `events` (append-only, keyed by shared `eventID` — random for new events, deterministic for v34 legacy events; U5, AC2).
        let eventRows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM promiseEvents WHERE promiseID = ? ORDER BY id",
            arguments: [id]
        )
        let acceptedEvents = accepted?.content.children["events"]?.rows ?? [:]
        var events: [String: ItemChildRow] = [:]
        var localEventIDToSyncID: [Int64: String] = [:]
        for eventRow in eventRows {
            let localID: Int64 = eventRow["id"]
            let rawEventID: String = eventRow["eventID"] ?? ""
            let syncID = rawEventID.isEmpty ? Self.fallbackPromiseEventID(promiseID: id, row: eventRow) : rawEventID
            localEventIDToSyncID[localID] = syncID

            let kind: String = eventRow["kind"]
            let agent: String = eventRow["agent"]
            let field: String = eventRow["field"]
            let oldValue: String = eventRow["oldValue"]
            let newValue: String = eventRow["newValue"]
            let eCardID: String? = eventRow["cardID"]
            let eQuote: String = eventRow["quote"]
            let eQuoteAt: Int? = eventRow["quoteAt"]
            let eQuoteSpeaker: String = eventRow["quoteSpeaker"]
            let eURL: String = eventRow["url"]
            let eNote: String = eventRow["note"]
            let eSeq: Int = eventRow["seq"]
            let eCreatedAt: String = eventRow["createdAt"]

            let acceptedRow = acceptedEvents[syncID]
            var fields = (acceptedRow?.fields ?? [:]).filter { !Self.promiseEventKnownFields.contains($0.key) }
            let texts = acceptedRow?.texts ?? [:]

            let eventMicros = AppDatabase.syncMicroseconds(timestamp: eCreatedAt)
            let eventFallback: () -> ItemFieldStamp = {
                .preSync(source: .owner, updatedAt: eventMicros, writer: writer)
            }
            let eventEmptyAware: (ItemSyncValue) -> () -> ItemFieldStamp = { value in
                {
                    if !value.isFilled {
                        return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
                    }
                    return .preSync(source: .owner, updatedAt: eventMicros, writer: writer)
                }
            }
            let eCardVal: ItemSyncValue = eCardID.map(ItemSyncValue.string) ?? .null
            let eQuoteAtVal: ItemSyncValue = eQuoteAt.map { .int(Int64($0)) } ?? .null
            let eventPairs: [(String, ItemSyncValue, () -> ItemFieldStamp)] = [
                ("kind", .string(kind), eventFallback),
                ("agent", .string(agent), eventEmptyAware(.string(agent))),
                ("field", .string(field), eventEmptyAware(.string(field))),
                ("oldValue", .string(oldValue), eventEmptyAware(.string(oldValue))),
                ("newValue", .string(newValue), eventEmptyAware(.string(newValue))),
                ("cardID", eCardVal, eventEmptyAware(eCardVal)),
                ("quote", .string(eQuote), eventEmptyAware(.string(eQuote))),
                ("quoteAt", eQuoteAtVal, eventEmptyAware(eQuoteAtVal)),
                ("quoteSpeaker", .string(eQuoteSpeaker), eventEmptyAware(.string(eQuoteSpeaker))),
                ("url", .string(eURL), eventEmptyAware(.string(eURL))),
                ("note", .string(eNote), eventEmptyAware(.string(eNote))),
                ("seq", .int(Int64(eSeq)), {
                    eSeq == 0
                        ? .preSync(source: .automaticOrFactory, updatedAt: nil, writer: "")
                        : .preSync(source: .owner, updatedAt: eventMicros, writer: writer)
                }),
                ("createdAt", .string(eCreatedAt), { .preSync(source: .automaticOrFactory, updatedAt: eventMicros, writer: writer) })
            ]
            for (fieldName, value, fallback) in eventPairs {
                let isOmitted: ((ItemSyncValue) -> Bool)? = fieldName == "seq" ? { $0 == .int(0) } : nil
                if let resolved = resolvedOptionalChildField(
                    stampKey: Self.childStampKey("events", rowID: syncID, field: fieldName),
                    fieldName: fieldName,
                    value: value,
                    acceptedRow: acceptedRow,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    isOmittedDefault: isOmitted,
                    fallback: fallback
                ) {
                    fields[fieldName] = resolved
                }
            }
            events[syncID] = ItemChildRow(id: syncID, fields: fields, texts: texts)
        }
        // Preserve future-version events with unknown kinds that could not be stored in SQLite (U1).
        for (eventID, acceptedRow) in acceptedEvents where events[eventID] == nil {
            if !Self.canStorePromiseEventLocally(acceptedRow) {
                events[eventID] = acceptedRow
            }
        }
        if !events.isEmpty {
            content.children["events"] = ItemChildCollection(strategy: .appendOnly, rows: events)
        }

        // 4. Owned child collection `quoteSources` (for this promise and its events, keyed by stable ID).
        //    Carries text-free cut/deleted state (`cutState`, `cutPiece`, `cutOriginStartUS`, `cutSourceTitle`,
        //    `cutRestoreUntil`, `cutDeletedAt`) without ever exporting hidden cut quote text.
        let acceptedQuoteSources = accepted?.content.children["quoteSources"]?.rows ?? [:]
        var quoteSources: [String: ItemChildRow] = [:]

        func appendQuoteSourceRow(
            _ sourceRow: Row?,
            cutRow: Row?,
            ownerKind: String,
            stableOwnerID: String
        ) {
            let rowKey = Self.quoteSourceRowKey(ownerKind: ownerKind, stableOwnerID: stableOwnerID)
            let cutState: String = cutRow?["state"] ?? ""
            let isCutOrDeleted = !cutState.isEmpty
            let recordingID: String? = sourceRow?["recordingID"]
            let channel: String = sourceRow?["channel"] ?? (cutRow?["channel"] ?? "")
            // Never export an active `startUS` when the quote is currently cut or permanently erased.
            let startUS: Int64? = isCutOrDeleted ? nil : (sourceRow?["startUS"] as Int64?)
            let wordCount: Int = sourceRow?["wordCount"] ?? 0
            let ambiguous: Bool = sourceRow?["ambiguous"] ?? false
            let atWord: Bool = sourceRow?["atWord"] ?? (cutRow?["atWord"] ?? false)

            let cutPiece: String = cutRow?["piece"] ?? ""
            let cutRecordingID: String = cutRow?["recordingID"] ?? ""
            let cutOriginStartUS: Int64? = cutRow?["originStartUS"]
            let cutSourceTitle: String = cutRow?["sourceTitle"] ?? ""
            let cutRestoreUntil: Double? = cutState == "cut" ? (cutRow?["restoreUntil"] as Double?) : nil
            let cutDeletedAt: String? = cutState == "deleted" ? (cutRow?["deletedAt"] as String?) : nil

            let acceptedRow = acceptedQuoteSources[rowKey]
            var fields = (acceptedRow?.fields ?? [:]).filter { !Self.promiseQuoteSourceKnownFields.contains($0.key) }
            let texts = acceptedRow?.texts ?? [:]

            let fallback: () -> ItemFieldStamp = {
                .preSync(source: .owner, updatedAt: rowMicros, writer: writer)
            }
            let pairs: [(String, ItemSyncValue)] = [
                ("ownerKind", .string(ownerKind)),
                ("ownerID", .string(stableOwnerID)),
                ("recordingID", recordingID.map(ItemSyncValue.string) ?? .null),
                ("channel", .string(channel)),
                ("startUS", startUS.map(ItemSyncValue.int) ?? .null),
                ("wordCount", .int(Int64(wordCount))),
                ("ambiguous", .bool(ambiguous)),
                ("atWord", .bool(atWord)),
                ("cutState", .string(cutState)),
                ("cutPiece", .string(cutPiece)),
                ("cutRecordingID", .string(cutRecordingID)),
                ("cutOriginStartUS", cutOriginStartUS.map(ItemSyncValue.int) ?? .null),
                ("cutSourceTitle", .string(cutSourceTitle)),
                ("cutRestoreUntil", cutRestoreUntil.map(ItemSyncValue.double) ?? .null),
                ("cutDeletedAt", cutDeletedAt.map(ItemSyncValue.string) ?? .null)
            ]
            for (fieldName, value) in pairs {
                if let resolved = resolvedOptionalField(
                    stampKey: Self.childStampKey("quoteSources", rowID: rowKey, field: fieldName),
                    fieldName: fieldName,
                    value: value,
                    acceptedFields: acceptedRow?.fields,
                    hasAcceptedContainer: acceptedRow != nil,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    fallback: fallback
                ) {
                    fields[fieldName] = resolved
                }
            }
            quoteSources[rowKey] = ItemChildRow(id: rowKey, fields: fields, texts: texts)
        }

        let promiseSourceRow = try Row.fetchOne(
            db,
            sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind = 'promise' AND ownerID = ?",
            arguments: [id]
        )
        let promiseCutRow = try Row.fetchOne(
            db,
            sql: "SELECT * FROM recordingCutQuotes WHERE ownerKind = 'promise' AND ownerID = ?",
            arguments: [id]
        )
        if promiseSourceRow != nil || promiseCutRow != nil {
            appendQuoteSourceRow(promiseSourceRow, cutRow: promiseCutRow, ownerKind: "promise", stableOwnerID: id)
        }
        let eventSourceRows = try Row.fetchAll(
            db,
            sql: """
                SELECT s.*
                FROM promiseQuoteSources s
                JOIN promiseEvents e ON CAST(e.id AS TEXT) = s.ownerID
                WHERE s.ownerKind = 'event' AND e.promiseID = ?
                ORDER BY e.id
                """,
            arguments: [id]
        )
        let eventCutRows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM recordingCutQuotes WHERE ownerKind = 'event' AND promiseID = ?",
            arguments: [id]
        )
        var eventSourcesByLocalID: [Int64: Row] = [:]
        for row in eventSourceRows {
            if let localID = Int64(row["ownerID"] as String) { eventSourcesByLocalID[localID] = row }
        }
        var eventCutsByLocalID: [Int64: Row] = [:]
        for row in eventCutRows {
            if let localID = Int64(row["ownerID"] as String) { eventCutsByLocalID[localID] = row }
        }
        for localID in Set(eventSourcesByLocalID.keys).union(eventCutsByLocalID.keys).sorted() {
            guard let syncID = localEventIDToSyncID[localID] else { continue }
            appendQuoteSourceRow(
                eventSourcesByLocalID[localID],
                cutRow: eventCutsByLocalID[localID],
                ownerKind: "event",
                stableOwnerID: syncID
            )
        }
        if !quoteSources.isEmpty {
            content.children["quoteSources"] = ItemChildCollection(strategy: .byID, rows: quoteSources)
        }

        return ItemRecord(
            kind: ItemSyncKind.promise,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content
        )
    }

    // MARK: - Remote Item Application (ItemRecord -> SQLite, 1 Transaction)

    private struct AppliedRecordDetails {
        var suppressedOwnerPerson = false
        var appliedPersonEmail: String? = nil
        var appliedPersonCompanyID: String? = nil
        var appliedPersonCompanyManual = false
        var companyClaimedDomains: [String]? = nil
        var erasedOwnerCompanyIDs: Set<String> = []
        var erasedOwnerDomains: Set<String> = []
    }

    /// Applies a merged known-kind `ItemRecord` to local domain tables.
    private func applyMergedRecord(
        _ record: ItemRecord,
        clearDeferredManualCompany: Bool = true,
        personNameChanges: inout [(personID: String, source: AppDatabase.PersonNameChangeSource)],
        in db: Database
    ) throws -> AppliedRecordDetails {
        switch record.kind {
        case ItemSyncKind.person:
            return try applyPersonRecord(
                record,
                clearDeferredManualCompany: clearDeferredManualCompany,
                personNameChanges: &personNameChanges,
                in: db
            )
        case ItemSyncKind.company:
            let claimed = try applyCompanyRecord(record, in: db)
            return AppliedRecordDetails(companyClaimedDomains: claimed)
        case ItemSyncKind.label:
            try applyLabelRecord(record, in: db)
            return AppliedRecordDetails()
        case ItemSyncKind.space:
            try applySpaceRecord(record, in: db)
            return AppliedRecordDetails()
        case ItemSyncKind.ownerEmails:
            let erased = try applyOwnerEmailsRecord(record, personNameChanges: &personNameChanges, in: db)
            return AppliedRecordDetails(erasedOwnerCompanyIDs: erased.companyIDs, erasedOwnerDomains: erased.domains)
        case ItemSyncKind.promiseStatus:
            try applyPromiseStatusRecord(record, in: db)
            return AppliedRecordDetails()
        case ItemSyncKind.promise:
            try applyPromiseRecord(record, in: db)
            return AppliedRecordDetails()
        default:
            return AppliedRecordDetails()
        }
    }

    private func applyPersonRecord(
        _ record: ItemRecord,
        clearDeferredManualCompany: Bool,
        personNameChanges: inout [(personID: String, source: AppDatabase.PersonNameChangeSource)],
        in db: Database
    ) throws -> AppliedRecordDetails {
        guard UUID(uuidString: record.id) != nil else { return AppliedRecordDetails() }
        let fields = record.content.fields
        guard let rawEmail = Self.stringValue(fields["email"]), !rawEmail.isEmpty else { return AppliedRecordDetails() }
        let email = PersonEmail.normalize(rawEmail)
        guard PersonEmail.isValid(email) else { return AppliedRecordDetails() }

        let name = Self.stringValue(fields["name"]) ?? ""
        let role = Self.stringValue(fields["role"]) ?? ""
        let about = Self.stringValue(fields["about"]) ?? ""
        let labelID = Self.uuidStringValue(fields["labelID"])
        let companyID = Self.uuidStringValue(fields["companyID"])
        let companyManual = Self.boolValue(fields["companyManual"]) ?? false
        let photoData = Self.blobValue(fields["photo"])
        let spaceID = Self.uuidStringValue(fields["spaceID"])

        // Never materialize an empty person card for any of the owner's addresses (U12, AC3).
        let owners = try AppDatabase.ownerEmails(in: db)
        if owners.contains(email),
           Self.isEmptyOwnerPerson(
               role: role,
               about: about,
               labelID: labelID,
               companyManual: companyManual,
               hasPhoto: photoData != nil,
               spaceID: spaceID
           ) {
            try Self.eraseEmptyOwnerPersonRow(id: record.id, in: db)
            personNameChanges.append((record.id, .externalDelete))
            return AppliedRecordDetails(suppressedOwnerPerson: true)
        }

        let previousName = try String.fetchOne(db, sql: "SELECT name FROM people WHERE id = ?", arguments: [record.id])
        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        try db.cachedStatement(sql: """
            INSERT INTO people(id, email, name, role, companyID, companyManual, labelID, about, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                email = excluded.email,
                name = excluded.name,
                role = excluded.role,
                companyID = excluded.companyID,
                companyManual = excluded.companyManual,
                labelID = excluded.labelID,
                about = excluded.about,
                createdAt = excluded.createdAt,
                updatedAt = excluded.updatedAt
            """).execute(arguments: [
                record.id, email, name, role, companyID, companyManual ? 1 : 0, labelID, about, createdAt, updatedAt
            ])
        if previousName != name {
            personNameChanges.append((record.id, .external(newName: name)))
        }

        if let photoData {
            let photoUpdatedAt = Self.fieldTimestamp(fields["photo"]) ?? updatedAt
            try db.cachedStatement(sql: """
                INSERT INTO personPhotos(personID, image, updatedAt) VALUES (?, ?, ?)
                ON CONFLICT(personID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt
                """).execute(arguments: [record.id, photoData, photoUpdatedAt])
        } else {
            try db.cachedStatement(sql: "DELETE FROM personPhotos WHERE personID = ?")
                .execute(arguments: [record.id])
        }

        try db.cachedStatement(sql: "DELETE FROM personSpaces WHERE personID = ?")
            .execute(arguments: [record.id])
        if let spaceID {
            try db.cachedStatement(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)")
                .execute(arguments: [record.id, spaceID])
        }
        // Clear any stale deferred manual link; if the newly applied `companyID` points to a
        // tombstoned company, reconciliation immediately re-stores it in the same transaction.
        if clearDeferredManualCompany {
            try Self.saveDeferredManualCompanyID(nil, for: record.id, in: db)
        }
        return AppliedRecordDetails(
            suppressedOwnerPerson: false,
            appliedPersonEmail: email,
            appliedPersonCompanyID: companyID,
            appliedPersonCompanyManual: companyManual
        )
    }

    private func applyCompanyRecord(_ record: ItemRecord, in db: Database) throws -> [String] {
        guard UUID(uuidString: record.id) != nil else { return [] }
        let fields = record.content.fields
        let name = Self.stringValue(fields["name"]) ?? ""
        let description = Self.stringValue(fields["description"]) ?? ""
        let auto = Self.boolValue(fields["auto"]) ?? false
        let logoData = Self.blobValue(fields["logo"])

        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        try db.execute(sql: """
            INSERT INTO companies(id, name, description, auto, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                description = excluded.description,
                auto = excluded.auto,
                createdAt = excluded.createdAt,
                updatedAt = excluded.updatedAt
            """, arguments: [record.id, name, description, auto ? 1 : 0, createdAt, updatedAt])

        if let logoData {
            let logoUpdatedAt = Self.fieldTimestamp(fields["logo"]) ?? updatedAt
            try db.execute(sql: """
                INSERT INTO companyLogos(companyID, image, updatedAt) VALUES (?, ?, ?)
                ON CONFLICT(companyID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt
                """, arguments: [record.id, logoData, logoUpdatedAt])
        } else {
            try db.execute(sql: "DELETE FROM companyLogos WHERE companyID = ?", arguments: [record.id])
        }

        // Return the full normalized claimed domain list; incremental `reconcileCompaniesAndPeople`
        // updates `companyDomains` only for affected domains and stores a `syncState` override
        // only when needed (dirty/unsynced displaced companies).
        return Self.normalizedCompanyDomains(from: record)
    }

    private func applyCompanyDeletion(id: String, in db: Database) throws {
        try db.cachedStatement(sql: "DELETE FROM companyDomains WHERE companyID = ?").execute(arguments: [id])
        try db.cachedStatement(sql: "DELETE FROM companyLogos WHERE companyID = ?").execute(arguments: [id])
        try db.cachedStatement(sql: "DELETE FROM companies WHERE id = ?").execute(arguments: [id])
        try Self.replaceCompanyDomainClaims([], for: id, in: db)
    }

    // MARK: - Indexed Company Domain Claims (O(1) lookup by domain or companyID)

    /// Creates `syncCompanyDomainClaims` when item sync is enabled and backfills it once from
    /// existing live `companyDomains` and clean `syncItems` snapshots.
    static func createAndBackfillCompanyDomainClaimsTable(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS syncCompanyDomainClaims (
                domain TEXT NOT NULL,
                companyID TEXT NOT NULL,
                position INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (domain, companyID)
            ) STRICT;
            CREATE INDEX IF NOT EXISTS syncCompanyDomainClaims_company
            ON syncCompanyDomainClaims(companyID);
            """)

        var claimsByCompany: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT domain, companyID FROM companyDomains ORDER BY rowid") {
            let cid: String = row["companyID"]
            if let norm = CompanyDomain.normalize(row["domain"]) {
                var list = claimsByCompany[cid] ?? []
                if !list.contains(norm) { list.append(norm) }
                claimsByCompany[cid] = list
            }
        }
        let decoder = JSONDecoder()
        let syncRows = try Row.fetchAll(db, sql: """
            SELECT s.id, s.dirty, s.acceptedSnapshot, s.pendingUpload, c.id AS liveID
            FROM syncItems s
            LEFT JOIN companies c ON c.id = s.id
            WHERE s.kind = ? AND s.pendingDelete = 0
              AND (s.acceptedSnapshot IS NOT NULL OR s.pendingUpload IS NOT NULL)
            """, arguments: [ItemSyncKind.company])
        for row in syncRows {
            let cid: String = row["id"]
            let isLive = (row["liveID"] as String?) != nil
            let isDirty = (row["dirty"] as Int) != 0
            let record: ItemRecord?
            if let pendingRaw: String = row["pendingUpload"],
               let pending = try? decoder.decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8)) {
                record = pending.snapshot
            } else if let acceptedRaw: String = row["acceptedSnapshot"],
                      let accepted = try? decoder.decode(ItemRecord.self, from: Data(acceptedRaw.utf8)) {
                record = accepted
            } else {
                record = nil
            }
            guard let record, !record.isDeleted else { continue }
            let claimed = Self.normalizedCompanyDomains(from: record)
            if isLive {
                if !isDirty {
                    claimsByCompany[cid] = claimed
                }
            } else {
                let fields = record.content.fields
                let auto = Self.boolValue(fields["auto"]) ?? false
                let name = Self.stringValue(fields["name"]) ?? ""
                let desc = Self.stringValue(fields["description"]) ?? ""
                let hasLogo = Self.blobValue(fields["logo"]) != nil
                if auto && name.isEmpty && desc.isEmpty && !hasLogo {
                    claimsByCompany[cid] = claimed
                }
            }
        }
        let insertStmt = try db.cachedStatement(
            sql: "INSERT OR REPLACE INTO syncCompanyDomainClaims(domain, companyID, position) VALUES (?, ?, ?)"
        )
        for (cid, domains) in claimsByCompany {
            for (idx, dom) in domains.enumerated() {
                try insertStmt.execute(arguments: [dom, cid, idx])
            }
        }
    }

    static func loadIndexedCompanyDomainClaims(for companyID: String, in db: Database) throws -> [String] {
        try String.fetchAll(
            db.cachedStatement(sql: "SELECT domain FROM syncCompanyDomainClaims WHERE companyID = ? ORDER BY position, domain"),
            arguments: [companyID]
        )
    }

    static func replaceCompanyDomainClaims(_ domains: [String], for companyID: String, in db: Database) throws {
        try db.cachedStatement(sql: "DELETE FROM syncCompanyDomainClaims WHERE companyID = ?")
            .execute(arguments: [companyID])
        let normalized = Self.deduplicatedNormalizedDomains(domains)
        guard !normalized.isEmpty else { return }
        let insertStmt = try db.cachedStatement(
            sql: "INSERT OR REPLACE INTO syncCompanyDomainClaims(domain, companyID, position) VALUES (?, ?, ?)"
        )
        for (idx, dom) in normalized.enumerated() {
            try insertStmt.execute(arguments: [dom, companyID, idx])
        }
    }

    // MARK: - Unified Company & Person Sync Reconciliation (AC1, AC6, AC12)

    static let deletedAtStampKey = "_deletedAt"
    private static let personManualCompanyStatePrefix = "sync_person_manual_company:"

    private static func personManualCompanyStateKey(_ personID: String) -> String {
        personManualCompanyStatePrefix + personID
    }

    static func loadDeferredManualCompanyID(for personID: String, in db: Database) throws -> String? {
        guard let data = try Data.fetchOne(
            db.cachedStatement(sql: "SELECT value FROM syncState WHERE key = ?"),
            arguments: [personManualCompanyStateKey(personID)]
        ), let raw = String(data: data, encoding: .utf8),
              let uuid = UUID(uuidString: raw) else {
            return nil
        }
        return uuid.uuidString
    }

    static func saveDeferredManualCompanyID(_ companyID: String?, for personID: String, in db: Database) throws {
        let key = personManualCompanyStateKey(personID)
        if let companyID, let uuid = UUID(uuidString: companyID) {
            try db.cachedStatement(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)")
                .execute(arguments: [key, Data(uuid.uuidString.utf8)])
        } else {
            try db.cachedStatement(sql: "DELETE FROM syncState WHERE key = ?")
                .execute(arguments: [key])
        }
    }

    /// Work domain of an email normalized through `CompanyDomain.normalize` so `www.` prefixes
    /// and casing match company domains identically under item sync (while leaving sync-OFF
    /// `CompanyDomain.work(email:)` untouched).
    static func syncWorkDomain(email: String) -> String? {
        guard let raw = CompanyDomain.work(email: email),
              let normalized = CompanyDomain.normalize(raw),
              !CompanyDomain.isPersonal(normalized) else { return nil }
        return normalized
    }

    static func deduplicatedNormalizedDomains(_ domains: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(domains.count)
        for raw in domains {
            guard let norm = CompanyDomain.normalize(raw), seen.insert(norm).inserted else { continue }
            result.append(norm)
        }
        return result
    }

    /// Records an explicit user/agent company end (`mergeCompanies` source or `deleteCompany`).
    /// Distinguishes explicit deletion from reconciliation auto-cleanup via `pendingDelete = 1`
    /// and queues a tombstone upload whenever the company was synced or in flight.
    static func recordExplicitCompanyDeletion(
        id: String,
        at date: Date,
        in db: Database
    ) throws {
        try Self.replaceCompanyDomainClaims([], for: id, in: db)
        let stateStmt = try db.cachedStatement(sql: "SELECT key, value FROM syncState WHERE key IN (?, ?)")
        var activeAccount = ""
        for row in try Row.fetchAll(stateStmt, arguments: [AppDatabase.syncItemsApplyingKey, AppDatabase.syncItemsAccountKey]) {
            let key: String = row["key"]
            if key == AppDatabase.syncItemsApplyingKey {
                return
            }
            if key == AppDatabase.syncItemsAccountKey, let data: Data = row["value"] {
                activeAccount = String(data: data, encoding: .utf8) ?? ""
            }
        }
        guard let row = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT accountHash, acceptedSnapshot, pendingUpload FROM syncItems WHERE kind = ? AND id = ?"),
            arguments: [ItemSyncKind.company, id]
        ) else {
            return
        }
        let rowAccount: String = row["accountHash"]
        let acceptedRaw: String? = row["acceptedSnapshot"]
        let pendingRaw: String? = row["pendingUpload"]
        let iso = AppDatabase.timestamp(date)
        let switchedAccount = !activeAccount.isEmpty && !rowAccount.isEmpty && rowAccount != activeAccount
        if switchedAccount {
            try db.cachedStatement(sql: """
                UPDATE syncItems
                SET accountHash = ?, serverRevision = 0, serverWriter = '',
                    acceptedSnapshot = NULL, lastLiveContent = NULL, pendingUpload = NULL,
                    pendingDelete = 1, dirty = 0, dirtyAt = '', fieldStamps = '{}', updatedAt = ?
                WHERE kind = ? AND id = ?
                """).execute(arguments: [activeAccount, iso, ItemSyncKind.company, id])
            return
        }
        if acceptedRaw != nil || pendingRaw != nil {
            if pendingRaw == nil,
               let acceptedRaw,
               let accepted = try? JSONDecoder().decode(ItemRecord.self, from: Data(acceptedRaw.utf8)),
               accepted.isDeleted {
                try db.cachedStatement(sql: """
                    UPDATE syncItems
                    SET pendingDelete = 0, dirty = 0, dirtyAt = '', fieldStamps = '{}', updatedAt = ?
                    WHERE kind = ? AND id = ?
                    """).execute(arguments: [iso, ItemSyncKind.company, id])
                return
            }
            let micros = AppDatabase.syncMicroseconds(date)
            let stampsJSON = try AppDatabase.encodeSyncJSON([
                Self.deletedAtStampKey: ItemFieldStamp.edited(updatedAt: micros, writer: "")
            ])
            let resolvedAccount = activeAccount.isEmpty ? rowAccount : activeAccount
            try db.cachedStatement(sql: """
                UPDATE syncItems
                SET accountHash = ?, pendingDelete = 1, dirty = 1,
                    dirtyAt = CASE WHEN dirty = 0 OR dirtyAt = '' THEN ? ELSE dirtyAt END,
                    fieldStamps = ?, updatedAt = ?
                WHERE kind = ? AND id = ?
                """).execute(arguments: [resolvedAccount, iso, stampsJSON, iso, ItemSyncKind.company, id])
        } else {
            try db.cachedStatement(sql: """
                UPDATE syncItems
                SET pendingDelete = 1, dirty = 0, dirtyAt = '', fieldStamps = '{}', updatedAt = ?
                WHERE kind = ? AND id = ?
                """).execute(arguments: [iso, ItemSyncKind.company, id])
        }
    }

    /// Reads a live company's claimed domains from `syncCompanyDomainClaims`, falling back to
    /// normalized active `companyDomains` rows when the table has no entry for the company.
    static func loadEffectiveClaimedCompanyDomains(
        for companyID: String,
        activeDomains: [String],
        in db: Database
    ) throws -> [String] {
        let indexed = try loadIndexedCompanyDomainClaims(for: companyID, in: db)
        return indexed.isEmpty ? Self.deduplicatedNormalizedDomains(activeDomains) : indexed
    }

    /// Queues an item never seen by the server (`acceptedSnapshot IS NULL AND pendingUpload IS NULL`)
    /// when reconciliation changes its derived link or normalized domains under the apply guard,
    /// without stamping field edits and without touching prior-account rows.
    private static func queueUnsyncedItemForUpload(
        kind: String,
        id itemID: String,
        activeAccount: String,
        at date: Date,
        in db: Database
    ) throws {
        let iso = AppDatabase.timestamp(date)
        if let row = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT accountHash, acceptedSnapshot, pendingUpload, dirty FROM syncItems WHERE kind = ? AND id = ?"),
            arguments: [kind, itemID]
        ) {
            let rowAccount: String = row["accountHash"]
            if !activeAccount.isEmpty && !rowAccount.isEmpty && rowAccount != activeAccount {
                return
            }
            if (row["acceptedSnapshot"] as String?) != nil || (row["pendingUpload"] as String?) != nil {
                return
            }
            if (row["dirty"] as Int) != 0 {
                return
            }
            let targetAccount = rowAccount.isEmpty ? activeAccount : rowAccount
            try db.cachedStatement(sql: """
                UPDATE syncItems
                SET accountHash = ?, dirty = 1,
                    dirtyAt = CASE WHEN dirty = 0 OR dirtyAt = '' THEN ? ELSE dirtyAt END,
                    updatedAt = ?
                WHERE kind = ? AND id = ?
                """).execute(arguments: [targetAccount, iso, iso, kind, itemID])
        } else {
            try db.cachedStatement(sql: """
                INSERT INTO syncItems(kind, id, accountHash, dirty, dirtyAt, fieldStamps, updatedAt)
                VALUES (?, ?, ?, 1, ?, '{}', ?)
                """).execute(arguments: [kind, itemID, activeAccount, iso, iso])
        }
    }

    /// Rebinds a person whose `companyID` was changed by a local user action while signed into
    /// a different account (U13), queuing the person for upload under `activeAccount` without
    /// stamping `companyID` for non-manual links.
    private static func rebindPersonToActiveAccountAfterLocalAction(
        id personID: String,
        activeAccount: String,
        at date: Date,
        in db: Database
    ) throws {
        let iso = AppDatabase.timestamp(date)
        try db.cachedStatement(sql: """
            UPDATE syncItems
            SET accountHash = ?, serverRevision = 0, serverWriter = '',
                acceptedSnapshot = NULL, lastLiveContent = NULL, pendingUpload = NULL,
                pendingDelete = 0, dirty = 1, dirtyAt = ?, fieldStamps = '{}', updatedAt = ?
            WHERE kind = ? AND id = ?
            """).execute(arguments: [activeAccount, iso, iso, ItemSyncKind.person, personID])
    }

    private static func normalizedCompanyDomains(from record: ItemRecord) -> [String] {
        let domainRows: [String: ItemChildRow] = record.content.children["domains"]?.rows ?? [:]
        var domainEntries: [CompanyDomainEntry] = []
        domainEntries.reserveCapacity(domainRows.count)
        for child in domainRows.values {
            let raw = Self.stringValue(child.fields["domain"]) ?? child.id
            guard let normalized = CompanyDomain.normalize(raw) else { continue }
            let pos = Self.intValue(child.fields["position"]) ?? Int64.max
            domainEntries.append(CompanyDomainEntry(domain: normalized, position: pos))
        }
        domainEntries.sort { (lhs: CompanyDomainEntry, rhs: CompanyDomainEntry) -> Bool in
            lhs.position == rhs.position ? lhs.domain < rhs.domain : lhs.position < rhs.position
        }
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(domainEntries.count)
        for entry in domainEntries where seen.insert(entry.domain).inserted {
            result.append(entry.domain)
        }
        return result
    }

    private static func withSyncItemsApplyGuard(in db: Database, _ body: () throws -> Void) throws {
        let alreadyApplying = (try Bool.fetchOne(
            db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)"),
            arguments: [AppDatabase.syncItemsApplyingKey]
        )) == true
        if !alreadyApplying {
            try db.cachedStatement(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)")
                .execute(arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
        }
        defer {
            if !alreadyApplying {
                try? db.cachedStatement(sql: "DELETE FROM syncState WHERE key = ?")
                    .execute(arguments: [AppDatabase.syncItemsApplyingKey])
            }
        }
        try body()
    }

    /// An item participates in reconciliation for `activeAccount` iff it has no account yet
    /// (`rowAccount.isEmpty`) or matches `activeAccount` (when `activeAccount` is known).
    /// When `activeAccount` is still empty, items bound to any specific account are left untouched.
    static func itemBelongsToActiveAccount(_ rowAccount: String, activeAccount: String) -> Bool {
        if rowAccount.isEmpty { return true }
        if activeAccount.isEmpty { return false }
        return rowAccount == activeAccount
    }

    /// Returns `true` when `companyID` has an explicit local `pendingDelete` or accepted
    /// tombstone in `syncItems` (distinguished from reconciliation auto-cleanup).
    static func isCompanyExplicitlyDeleted(id: String, activeAccount: String? = nil, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db.cachedStatement(sql: """
                SELECT accountHash, pendingDelete, acceptedSnapshot, pendingUpload
                FROM syncItems
                WHERE kind = ? AND id = ?
                """),
            arguments: [ItemSyncKind.company, id]
        ) else {
            return false
        }
        let rowAccount: String = row["accountHash"]
        if let activeAccount, !Self.itemBelongsToActiveAccount(rowAccount, activeAccount: activeAccount) {
            return false
        }
        if (row["pendingDelete"] as Int) != 0 {
            return true
        }
        let decoder = JSONDecoder()
        if let pendingRaw: String = row["pendingUpload"],
           let pending = try? decoder.decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8)) {
            return pending.snapshot.isDeleted
        }
        if let acceptedRaw: String = row["acceptedSnapshot"],
           let accepted = try? decoder.decode(ItemRecord.self, from: Data(acceptedRaw.utf8)) {
            return accepted.isDeleted
        }
        return false
    }

    /// Restores `people.companyID` for manually-pinned people whose local link was cleared to
    /// `NULL` while `companyID` was deleted/pendingDelete, when a concurrent live edit revives
    /// `companyID` (persisted across restarts for both unsent and synced choices).
    private static func restoreManualPersonLinksForRevivedCompany(
        id companyID: String,
        activeAccount: String,
        writer: String,
        includeLegacySyncItemsScan: Bool,
        in db: Database
    ) throws -> Set<String> {
        var restored: Set<String> = []
        let updateStmt = try db.cachedStatement(sql: "UPDATE people SET companyID = ? WHERE id = ?")

        // 1. Primary path: restore every deferred manual selection stored in `syncState`
        //    (covers both unsent local edits and synced links, surviving restarts).
        let deferredKeys = try String.fetchAll(
            db.cachedStatement(sql: "SELECT key FROM syncState WHERE key GLOB 'sync_person_manual_company:*' AND value = ?"),
            arguments: [Data(companyID.utf8)]
        )
        if !deferredKeys.isEmpty {
            let checkPersonStmt = try db.cachedStatement(sql: """
                SELECT p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                FROM people p
                LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                WHERE p.id = ?
                """)
            for key in deferredKeys {
                let pid = String(key.dropFirst(personManualCompanyStatePrefix.count))
                guard let row = try Row.fetchOne(checkPersonStmt, arguments: [pid]) else {
                    try Self.saveDeferredManualCompanyID(nil, for: pid, in: db)
                    continue
                }
                let rowAccount: String = row["accountHash"]
                guard Self.itemBelongsToActiveAccount(rowAccount, activeAccount: activeAccount) else {
                    continue
                }
                if (row["companyManual"] as Int) != 0,
                   (row["companyID"] as String?) == nil {
                    try updateStmt.execute(arguments: [companyID, pid])
                    restored.insert(pid)
                }
                try Self.saveDeferredManualCompanyID(nil, for: pid, in: db)
            }
        }

        guard includeLegacySyncItemsScan else { return restored }

        // 2. Fallback for databases upgraded from before `sync_person_manual_company:` existed.
        let rows = try Row.fetchAll(
            db.cachedStatement(sql: """
                SELECT p.id, s.accountHash, s.fieldStamps, s.acceptedSnapshot, s.pendingUpload
                FROM people p
                JOIN syncItems s ON s.kind = ? AND s.id = p.id
                WHERE p.companyID IS NULL
                  AND p.companyManual = 1
                  AND (instr(COALESCE(s.pendingUpload, ''), ?) > 0
                       OR instr(COALESCE(s.acceptedSnapshot, ''), ?) > 0)
                """),
            arguments: [ItemSyncKind.person, companyID, companyID]
        )
        guard !rows.isEmpty else { return restored }
        let decoder = JSONDecoder()
        for row in rows {
            let pid: String = row["id"]
            if restored.contains(pid) { continue }
            let rowAccount: String = row["accountHash"]
            if !Self.itemBelongsToActiveAccount(rowAccount, activeAccount: activeAccount) {
                continue
            }
            let syncedRecord: ItemRecord?
            if let pendingRaw: String = row["pendingUpload"],
               let pending = try? decoder.decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8)) {
                syncedRecord = pending.snapshot
            } else if let acceptedRaw: String = row["acceptedSnapshot"],
                      let accepted = try? decoder.decode(ItemRecord.self, from: Data(acceptedRaw.utf8)) {
                syncedRecord = accepted
            } else {
                syncedRecord = nil
            }
            guard let syncedRecord, !syncedRecord.isDeleted,
                  let syncedField = syncedRecord.content.fields["companyID"],
                  Self.uuidStringValue(syncedField) == companyID else {
                continue
            }
            let stampsRaw: String = row["fieldStamps"] ?? "{}"
            let stamps = (try? decoder.decode([String: ItemFieldStamp].self, from: Data(stampsRaw.utf8))) ?? [:]
            let boundStamp = stamps["companyID"].map { Self.bindWriter($0, writer: writer) }
            guard boundStamp == nil || boundStamp == syncedField.stamp else { continue }
            try updateStmt.execute(arguments: [companyID, pid])
            restored.insert(pid)
        }
        return restored
    }

    /// Narrow scope describing which domains, companies, and people a write touched so
    /// reconciliation runs in O(1) with respect to database size (or over the whole database
    /// once on sync enablement when `allExisting` is `true`).
    struct CompanyReconcileScope {
        var domains: Set<String> = []
        /// Domains whose set of claimants or claimant tiers changed (adds, removals, merges,
        /// deletes, auto/manual transitions) and therefore require a full owner election.
        var domainsWithChangedClaims: Set<String> = []
        var companyIDs: Set<String> = []
        var personIDs: Set<String> = []
        var companiesWithDroppedDomains: Set<String> = []
        var createMissingAutoCompanies: AppDatabase.AutoCompanyCreationMode = .none
        var allExisting: Bool = false

        var isEmpty: Bool {
            !allExisting
                && domains.isEmpty
                && domainsWithChangedClaims.isEmpty
                && companyIDs.isEmpty
                && personIDs.isEmpty
                && companiesWithDroppedDomains.isEmpty
                && {
                    switch createMissingAutoCompanies {
                    case .none: return true
                    case .allUnlinked: return false
                    case .emails(let emails): return emails.isEmpty
                    }
                }()
        }
    }

    /// Runs a single full-database reconciliation using `reconcileCompaniesAndPeople` when item
    /// sync is enabled (or re-enabled after a disabled period), normalizing legacy `www.` domains
    /// and reconciling pre-sync non-manual company links for `activeAccount` + unbound records
    /// without touching manual links or records belonging to another account.
    static func reconcileAllCompaniesAndPeopleForEnablement(
        activeAccount: String,
        in db: Database,
        at date: Date
    ) throws {
        // Ensure any active `companyDomains` row written while sync was disabled (for active or
        // unbound companies only) is indexed in `syncCompanyDomainClaims` under its normalized form.
        var nextPosByCompany: [String: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT companyID, MAX(position) AS maxPos FROM syncCompanyDomainClaims GROUP BY companyID") {
            let cid: String = row["companyID"]
            let maxPos: Int = row["maxPos"] ?? -1
            nextPosByCompany[cid] = maxPos + 1
        }
        let insertClaimStmt = try db.cachedStatement(
            sql: "INSERT OR IGNORE INTO syncCompanyDomainClaims(domain, companyID, position) VALUES (?, ?, ?)"
        )
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT cd.domain, cd.companyID
                FROM companyDomains cd
                LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                ORDER BY cd.rowid
                """,
            arguments: [activeAccount, activeAccount]
        ) {
            let cid: String = row["companyID"]
            guard let norm = CompanyDomain.normalize(row["domain"]) else { continue }
            let pos = nextPosByCompany[cid] ?? 0
            try insertClaimStmt.execute(arguments: [norm, cid, pos])
            nextPosByCompany[cid] = pos + 1
        }
        try Self.reconcileCompaniesAndPeople(
            scope: CompanyReconcileScope(allExisting: true),
            mode: .backgroundSync(activeAccount: activeAccount),
            in: db,
            at: date
        )
    }

    /// Returns the active account hash from `syncState`, falling back to `sync_items_last_account`
    /// when signed out (`""` if no account has ever been active).
    static func resolveActiveOrLastItemSyncAccount(in db: Database) throws -> String {
        var currentAccount = ""
        var lastAccount = ""
        let stateStmt = try db.cachedStatement(
            sql: "SELECT key, value FROM syncState WHERE key IN (?, ?)"
        )
        for row in try Row.fetchAll(stateStmt, arguments: [AppDatabase.syncItemsAccountKey, AppDatabase.syncItemsLastAccountKey]) {
            let key: String = row["key"]
            guard let data: Data = row["value"], let str = String(data: data, encoding: .utf8) else { continue }
            if key == AppDatabase.syncItemsAccountKey {
                currentAccount = str
            } else if key == AppDatabase.syncItemsLastAccountKey {
                lastAccount = str
            }
        }
        return !currentAccount.isEmpty ? currentAccount : lastAccount
    }

    /// Returns `true` only when the local database has an active or last-active account
    /// (`scopeAccount`) AND the item belongs to a *different* non-empty account.
    static func isForeignAccountCard(_ itemAccountHash: String, scopeAccount: String) -> Bool {
        !scopeAccount.isEmpty && !itemAccountHash.isEmpty && itemAccountHash != scopeAccount
    }

    /// Explicit foreign-account cards directly named by a UI/agent action before reconciliation.
    /// Any foreign-account card NOT listed here stays strictly invisible and untouched during
    /// `.localUserAction` reconciliation.
    struct LocalActionForeignTargets {
        /// Foreign-account companies directly named by the action (merge endpoints, deleted or
        /// edited company).
        var directCompanyIDs: Set<String> = []
        /// Foreign-account people directly named by the action (people linked to a merged source
        /// company or to a company that dropped a domain, or the directly edited/created person).
        /// Rebinding to the active account (U13) is permitted ONLY for people in this set.
        var directPersonIDs: Set<String> = []
        /// Allows a newly created contact (`savePerson`) to link read-only to an existing local
        /// company from another account when the active/preferred account has no owner for that
        /// domain, without mutating that foreign company or its other people.
        var allowReadOnlyForeignCompanyFallback: Bool = false
        /// Foreign-account auto companies eligible ONLY for empty-auto-company pruning (Step 6c)
        /// after their last employee was deleted or unpinned.
        var orphanCleanupCompanyIDs: Set<String> = []
    }

    /// Distinguishes background sync/enablement/calendar reconciliation (strictly isolated to
    /// `activeAccount` and unbound records) from explicit UI/agent user actions (strictly scoped
    /// to the active/last account + unbound plus ONLY the foreign cards explicitly named by the action).
    enum ReconcileMode {
        case backgroundSync(activeAccount: String)
        case localUserAction(LocalActionForeignTargets)
    }

    /// Incremental deterministic reconciliation pass for affected company domains, non-manual
    /// person links, and empty auto-company cleanup (AC1, AC6, AC12).
    static func reconcileCompaniesAndPeople(
        scope: CompanyReconcileScope,
        mode: ReconcileMode,
        overrideClaimedDomains: [String: [String]] = [:],
        alreadyInApplyGuard: Bool = false,
        in db: Database,
        at date: Date
    ) throws {
        guard !scope.isEmpty else { return }
        if let tracker = ItemSyncPersonDirtyTracker.current(for: db) {
            try tracker.withSuppression {
                try reconcileCompaniesAndPeopleBody(
                    scope: scope,
                    mode: mode,
                    overrideClaimedDomains: overrideClaimedDomains,
                    alreadyInApplyGuard: alreadyInApplyGuard,
                    in: db,
                    at: date
                )
            }
            return
        }
        try reconcileCompaniesAndPeopleBody(
            scope: scope,
            mode: mode,
            overrideClaimedDomains: overrideClaimedDomains,
            alreadyInApplyGuard: alreadyInApplyGuard,
            in: db,
            at: date
        )
    }

    private static func reconcileCompaniesAndPeopleBody(
        scope: CompanyReconcileScope,
        mode: ReconcileMode,
        overrideClaimedDomains: [String: [String]] = [:],
        alreadyInApplyGuard: Bool = false,
        in db: Database,
        at date: Date
    ) throws {
        guard !scope.isEmpty else { return }

        let activeAccount: String
        let scopeAccount: String
        let isLocalUserAction: Bool
        let foreignTargets: LocalActionForeignTargets
        switch mode {
        case .backgroundSync(let explicitAccount):
            activeAccount = explicitAccount
            scopeAccount = explicitAccount
            isLocalUserAction = false
            foreignTargets = LocalActionForeignTargets()
        case .localUserAction(let targets):
            var currentAccount = ""
            var lastAccount = ""
            let stateStmt = try db.cachedStatement(
                sql: "SELECT key, value FROM syncState WHERE key IN (?, ?)"
            )
            for row in try Row.fetchAll(stateStmt, arguments: [AppDatabase.syncItemsAccountKey, AppDatabase.syncItemsLastAccountKey]) {
                let key: String = row["key"]
                guard let data: Data = row["value"], let str = String(data: data, encoding: .utf8) else { continue }
                if key == AppDatabase.syncItemsAccountKey {
                    currentAccount = str
                } else if key == AppDatabase.syncItemsLastAccountKey {
                    lastAccount = str
                }
            }
            activeAccount = currentAccount
            scopeAccount = !currentAccount.isEmpty ? currentAccount : lastAccount
            isLocalUserAction = true
            foreignTargets = targets
        }

        func companyParticipates(_ cid: String, rowAccount: String) -> Bool {
            Self.itemBelongsToActiveAccount(rowAccount, activeAccount: scopeAccount)
                || foreignTargets.directCompanyIDs.contains(cid)
        }
        func personParticipates(_ pid: String, rowAccount: String) -> Bool {
            Self.itemBelongsToActiveAccount(rowAccount, activeAccount: scopeAccount)
                || foreignTargets.directPersonIDs.contains(pid)
        }

        struct LiveCompanyInfo {
            let id: String
            let name: String
            let description: String
            let auto: Bool
            let hasLogo: Bool
            let accountHash: String
            var hasOwnContent: Bool { !name.isEmpty || !description.isEmpty || hasLogo }
        }
        struct ShadowCompanyInfo {
            let id: String
            let record: ItemRecord
            let claimedDomains: [String]
        }
        struct PersonLinkInfo {
            let id: String
            let email: String
            let companyID: String?
            let companyManual: Bool
            let accountHash: String
        }
        /// Deterministic 3-tier domain ownership precedence (pure function of synced state):
        /// 1. Manual or own-content company (`!auto || hasOwnContent`) — always survives.
        /// 2. Automatic company without own content that has >= 1 manually pinned person — always survives.
        /// 3. Automatic company without own content and with 0 manual people — eligible ONLY if the
        ///    domain has >= 1 non-manual person (otherwise it will be pruned as empty).
        /// Ties within a tier break by smaller `companyID`.
        enum DomainOwnerTier: Int, Comparable {
            case manualOrOwnContent = 0
            case autoWithManualPeople = 1
            case autoEmptyOfManualPeople = 2

            static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
        }
        struct DomainOwnerCandidate {
            let companyID: String
            let tier: DomainOwnerTier
        }
        func beats(_ lhs: DomainOwnerCandidate, _ rhs: DomainOwnerCandidate) -> Bool {
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            return lhs.companyID < rhs.companyID
        }

        let decoder = JSONDecoder()
        var liveCompanies: [String: LiveCompanyInfo] = [:]
        var missingLiveCompanyIDs: Set<String> = []
        var rawActiveDomainsByCompany: [String: [String]] = [:]
        var activeDomainsByCompany: [String: [String]] = [:]
        var claimedDomainsByCompany: [String: [String]] = [:]
        var liveCompanyIDsByClaimedDomain: [String: [String]] = [:]
        var shadowCompanies: [String: ShadowCompanyInfo] = [:]
        var missingShadowCompanyIDs: Set<String> = []
        var manualPeopleExistsCache: [String: Bool] = [:]
        var tombstonedCompanyCache: [String: Bool] = [:]
        var manualPeopleCompanyIDs: Set<String> = []
        var allIndexedClaimantsByDomain: [String: [String]] = [:]
        var foreignActiveDomains: Set<String> = []
        var claimantCompanyIDsByDomain: [String: [String]] = [:]
        let allExistingPreloaded = scope.allExisting

        func indexLiveClaims(_ cid: String, domains: [String]) {
            claimedDomainsByCompany[cid] = domains
            for dom in domains {
                liveCompanyIDsByClaimedDomain[dom, default: []].append(cid)
            }
        }

        let hasManualPeopleStmt = try db.cachedStatement(sql: """
            SELECT EXISTS(
                SELECT 1 FROM people p
                LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                WHERE p.companyID = ? AND p.companyManual = 1
                  AND (? = 1 OR COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
            )
            """)
        func hasManualPeople(inCompany cid: String) throws -> Bool {
            if allExistingPreloaded { return manualPeopleCompanyIDs.contains(cid) }
            if let cached = manualPeopleExistsCache[cid] { return cached }
            let allowDirectFlag = foreignTargets.directCompanyIDs.contains(cid) ? 1 : 0
            let exists = (try Bool.fetchOne(hasManualPeopleStmt, arguments: [cid, allowDirectFlag, scopeAccount, scopeAccount])) == true
            manualPeopleExistsCache[cid] = exists
            return exists
        }
        func isExplicitlyDeletedCompany(_ cid: String) throws -> Bool {
            if let cached = tombstonedCompanyCache[cid] { return cached }
            let deleted = try Self.isCompanyExplicitlyDeleted(
                id: cid,
                activeAccount: foreignTargets.directCompanyIDs.contains(cid) ? nil : scopeAccount,
                in: db
            )
            tombstonedCompanyCache[cid] = deleted
            return deleted
        }
        func liveCompanyTier(_ cid: String, info: LiveCompanyInfo) throws -> DomainOwnerTier {
            if !info.auto || info.hasOwnContent { return .manualOrOwnContent }
            return (try hasManualPeople(inCompany: cid)) ? .autoWithManualPeople : .autoEmptyOfManualPeople
        }
        func shadowCompanyTier(_ cid: String) throws -> DomainOwnerTier {
            return (try hasManualPeople(inCompany: cid)) ? .autoWithManualPeople : .autoEmptyOfManualPeople
        }

        func loadLiveCompany(_ cid: String) throws -> LiveCompanyInfo? {
            if let cached = liveCompanies[cid] { return cached }
            if allExistingPreloaded || missingLiveCompanyIDs.contains(cid) { return nil }
            guard let row = try Row.fetchOne(
                db.cachedStatement(sql: """
                    SELECT c.id, c.name, c.description, c.auto, COALESCE(s.accountHash, '') AS accountHash
                    FROM companies c
                    LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                    WHERE c.id = ?
                    """),
                arguments: [cid]
            ) else {
                missingLiveCompanyIDs.insert(cid)
                return nil
            }
            let rowAccount: String = row["accountHash"]
            guard companyParticipates(cid, rowAccount: rowAccount) else {
                missingLiveCompanyIDs.insert(cid)
                return nil
            }
            let hasLogo = (try Bool.fetchOne(
                db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM companyLogos WHERE companyID = ?)"),
                arguments: [cid]
            )) == true
            let info = LiveCompanyInfo(
                id: cid,
                name: row["name"],
                description: row["description"],
                auto: (row["auto"] as Int) != 0,
                hasLogo: hasLogo,
                accountHash: rowAccount
            )
            liveCompanies[cid] = info

            let rawActive = try String.fetchAll(
                db.cachedStatement(sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid"),
                arguments: [cid]
            )
            let normalizedActive = Self.deduplicatedNormalizedDomains(rawActive)
            rawActiveDomainsByCompany[cid] = rawActive
            activeDomainsByCompany[cid] = normalizedActive

            if let override = overrideClaimedDomains[cid] {
                indexLiveClaims(cid, domains: Self.deduplicatedNormalizedDomains(override))
            } else {
                let indexed = try Self.loadIndexedCompanyDomainClaims(for: cid, in: db)
                if !indexed.isEmpty {
                    indexLiveClaims(cid, domains: indexed)
                } else {
                    indexLiveClaims(cid, domains: normalizedActive)
                }
            }
            return info
        }

        /// Loads an eligible auto-company shadow from `syncItems`. ONLY an automatic company
        /// without own content (`auto == true`, empty name/description, no logo) with
        /// `pendingDelete == 0` and a live snapshot may ever be restored from sync history.
        func loadEligibleShadowCompany(_ cid: String) throws -> ShadowCompanyInfo? {
            if let cached = shadowCompanies[cid] { return cached }
            if missingShadowCompanyIDs.contains(cid) || liveCompanies[cid] != nil { return nil }
            guard UUID(uuidString: cid) != nil,
                  let row = try Row.fetchOne(
                      db.cachedStatement(sql: """
                          SELECT accountHash, acceptedSnapshot, pendingUpload
                          FROM syncItems
                          WHERE kind = ? AND id = ? AND pendingDelete = 0
                            AND (acceptedSnapshot IS NOT NULL OR pendingUpload IS NOT NULL)
                          """),
                      arguments: [ItemSyncKind.company, cid]
                  ) else {
                missingShadowCompanyIDs.insert(cid)
                return nil
            }
            let rowAccount: String = row["accountHash"]
            if !Self.itemBelongsToActiveAccount(rowAccount, activeAccount: scopeAccount) {
                missingShadowCompanyIDs.insert(cid)
                return nil
            }
            let record: ItemRecord?
            if let pendingRaw: String = row["pendingUpload"],
               let pending = try? decoder.decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8)) {
                record = pending.snapshot
            } else if let acceptedRaw: String = row["acceptedSnapshot"],
                      let accepted = try? decoder.decode(ItemRecord.self, from: Data(acceptedRaw.utf8)) {
                record = accepted
            } else {
                record = nil
            }
            guard let record, !record.isDeleted else {
                missingShadowCompanyIDs.insert(cid)
                return nil
            }
            let fields = record.content.fields
            let auto = Self.boolValue(fields["auto"]) ?? false
            let name = Self.stringValue(fields["name"]) ?? ""
            let desc = Self.stringValue(fields["description"]) ?? ""
            let hasLogo = Self.blobValue(fields["logo"]) != nil
            guard auto && name.isEmpty && desc.isEmpty && !hasLogo else {
                missingShadowCompanyIDs.insert(cid)
                return nil
            }
            let shadow = ShadowCompanyInfo(
                id: cid,
                record: record,
                claimedDomains: Self.normalizedCompanyDomains(from: record)
            )
            shadowCompanies[cid] = shadow
            return shadow
        }

        // 1. Load initial scoped people and domains.
        var affectedPeopleByID: [String: PersonLinkInfo] = [:]
        var resolvedDomains: Set<String> = Set(scope.domains.compactMap(CompanyDomain.normalize))
            .union(scope.domainsWithChangedClaims.compactMap(CompanyDomain.normalize))
        var domainsWithChangedClaimsNormalized = Set(scope.domainsWithChangedClaims.compactMap(CompanyDomain.normalize))
        var touchedCompanyIDs: Set<String> = scope.companyIDs

        func loadPersonRow(_ row: Row) {
            let pid: String = row["id"]
            if affectedPeopleByID[pid] != nil { return }
            let info = PersonLinkInfo(
                id: pid,
                email: row["email"],
                companyID: row["companyID"],
                companyManual: (row["companyManual"] as Int) != 0,
                accountHash: row["accountHash"]
            )
            affectedPeopleByID[pid] = info
            if info.companyManual, let cid = info.companyID {
                manualPeopleCompanyIDs.insert(cid)
            }
        }

        // Look up current active owners for every affected domain via PK lookup on `companyDomains`
        // (or preloaded bulk maps when reconciling the whole database once on sync enablement).
        var oldOwnerByDomain: [String: String] = [:]

        if scope.allExisting {
            let logoCompanyIDs = Set(try String.fetchAll(db, sql: "SELECT companyID FROM companyLogos"))
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT c.id, c.name, c.description, c.auto, COALESCE(s.accountHash, '') AS accountHash
                    FROM companies c
                    LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                    WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                    """,
                arguments: [activeAccount, activeAccount]
            ) {
                let cid: String = row["id"]
                liveCompanies[cid] = LiveCompanyInfo(
                    id: cid,
                    name: row["name"],
                    description: row["description"],
                    auto: (row["auto"] as Int) != 0,
                    hasLogo: logoCompanyIDs.contains(cid),
                    accountHash: row["accountHash"]
                )
                touchedCompanyIDs.insert(cid)
            }
            for row in try Row.fetchAll(db, sql: "SELECT domain, companyID FROM companyDomains ORDER BY rowid") {
                let cid: String = row["companyID"]
                let rawDom: String = row["domain"]
                guard liveCompanies[cid] != nil else {
                    if let norm = CompanyDomain.normalize(rawDom) {
                        foreignActiveDomains.insert(norm)
                    }
                    continue
                }
                rawActiveDomainsByCompany[cid, default: []].append(rawDom)
                if let norm = CompanyDomain.normalize(rawDom) {
                    var active = activeDomainsByCompany[cid] ?? []
                    if !active.contains(norm) { active.append(norm) }
                    activeDomainsByCompany[cid] = active
                    if oldOwnerByDomain[norm] == nil { oldOwnerByDomain[norm] = cid }
                    resolvedDomains.insert(norm)
                    domainsWithChangedClaimsNormalized.insert(norm)
                }
            }
            var indexedClaimsByCompany: [String: [String]] = [:]
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT cl.domain, cl.companyID
                    FROM syncCompanyDomainClaims cl
                    LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cl.companyID
                    WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                    ORDER BY cl.position, cl.domain
                    """,
                arguments: [activeAccount, activeAccount]
            ) {
                let dom: String = row["domain"]
                let cid: String = row["companyID"]
                indexedClaimsByCompany[cid, default: []].append(dom)
                allIndexedClaimantsByDomain[dom, default: []].append(cid)
                resolvedDomains.insert(dom)
                domainsWithChangedClaimsNormalized.insert(dom)
            }
            for cid in liveCompanies.keys {
                if let override = overrideClaimedDomains[cid] {
                    indexLiveClaims(cid, domains: Self.deduplicatedNormalizedDomains(override))
                } else if let indexed = indexedClaimsByCompany[cid], !indexed.isEmpty {
                    indexLiveClaims(cid, domains: indexed)
                } else {
                    indexLiveClaims(cid, domains: activeDomainsByCompany[cid] ?? [])
                }
            }
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                    FROM people p
                    LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                    WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                    """,
                arguments: [activeAccount, activeAccount]
            ) {
                loadPersonRow(row)
                if let domain = Self.syncWorkDomain(email: row["email"]) {
                    resolvedDomains.insert(domain)
                    domainsWithChangedClaimsNormalized.insert(domain)
                }
            }
        } else {
            if case .allUnlinked = scope.createMissingAutoCompanies {
                let unlinkedRows = try Row.fetchAll(
                    db.cachedStatement(sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                        FROM people p
                        LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                        WHERE p.companyID IS NULL AND p.companyManual = 0
                          AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                        """),
                    arguments: [scopeAccount, scopeAccount]
                )
                for row in unlinkedRows {
                    loadPersonRow(row)
                    if let domain = Self.syncWorkDomain(email: row["email"]) {
                        resolvedDomains.insert(domain)
                    }
                }
            }
            if !scope.personIDs.isEmpty {
                if scope.personIDs.count == 1, let pid = scope.personIDs.first {
                    let personStmt = try db.cachedStatement(sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                        FROM people p
                        LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                        WHERE p.id = ?
                        """)
                    if let row = try Row.fetchOne(personStmt, arguments: [pid]),
                       personParticipates(pid, rowAccount: row["accountHash"]) {
                        loadPersonRow(row)
                        if let domain = Self.syncWorkDomain(email: row["email"]) {
                            resolvedDomains.insert(domain)
                        }
                        if let cid: String = row["companyID"] {
                            touchedCompanyIDs.insert(cid)
                        }
                    }
                } else {
                    let idsJSON = String(decoding: try JSONEncoder().encode(Array(scope.personIDs)), as: UTF8.self)
                    let batchPersonStmt = try db.cachedStatement(sql: """
                        SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                        FROM people p
                        LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                        WHERE p.id IN (SELECT value FROM json_each(?))
                        """)
                    for row in try Row.fetchAll(batchPersonStmt, arguments: [idsJSON]) {
                        let pid: String = row["id"]
                        guard personParticipates(pid, rowAccount: row["accountHash"]) else { continue }
                        loadPersonRow(row)
                        if let domain = Self.syncWorkDomain(email: row["email"]) {
                            resolvedDomains.insert(domain)
                        }
                        if let cid: String = row["companyID"] {
                            touchedCompanyIDs.insert(cid)
                        }
                    }
                }
            }

            // Load all directly touched live companies (and eligible auto shadows for any touched
            // company not currently live, e.g. when a manual pin arrives for a shadowed auto company).
            // Include claimed domains of touched auto companies whose tier may have changed when a
            // cross-domain manual person was pinned or unpinned.
            for cid in touchedCompanyIDs {
                if let info = try loadLiveCompany(cid) {
                    if info.auto && !info.hasOwnContent {
                        for dom in claimedDomainsByCompany[cid] ?? [] {
                            resolvedDomains.insert(dom)
                        }
                    }
                } else if let shadow = try loadEligibleShadowCompany(cid) {
                    for dom in shadow.claimedDomains {
                        resolvedDomains.insert(dom)
                    }
                }
            }
        }

        let domainOwnerLookupStmt = try db.cachedStatement(sql: """
            SELECT cd.companyID FROM companyDomains cd
            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
            WHERE (cd.domain = ? OR cd.domain = ?)
              AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
            ORDER BY cd.domain LIMIT 1
            """)
        func loadOldOwner(for domain: String) throws -> String? {
            if let existing = oldOwnerByDomain[domain] { return existing }
            if allExistingPreloaded { return nil }
            if let ownerID = try String.fetchOne(domainOwnerLookupStmt, arguments: [domain, "www." + domain, scopeAccount, scopeAccount]) {
                oldOwnerByDomain[domain] = ownerID
                touchedCompanyIDs.insert(ownerID)
                _ = try loadLiveCompany(ownerID)
                return ownerID
            }
            return nil
        }
        if !allExistingPreloaded {
            for domain in resolvedDomains {
                _ = try loadOldOwner(for: domain)
            }
        }

        // 2. Resolve the single deterministic surviving owner for every domain in `resolvedDomains`
        //    using the O(log N) primary-key index `syncCompanyDomainClaims(domain, companyID)`.
        var domainOwner: [String: DomainOwnerCandidate] = [:]
        var readOnlyForeignOwnerByDomain: [String: String] = [:]
        let indexedClaimantsStmt = try db.cachedStatement(sql: """
            SELECT cl.companyID FROM syncCompanyDomainClaims cl
            LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = cl.companyID
            WHERE cl.domain = ?
              AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
            """)

        func resolveDomain(_ domain: String) throws {
            var winner: DomainOwnerCandidate?
            var candidateLiveIDs: [String] = []
            var seenCandidates: Set<String> = []
            func consider(_ candidate: DomainOwnerCandidate) {
                if let current = winner {
                    if beats(candidate, current) { winner = candidate }
                } else {
                    winner = candidate
                }
            }

            // Consider all already-loaded live companies (scoped to `scopeAccount` + unbound +
            // explicitly named `directCompanyIDs`) and touched shadows claiming `domain`.
            for cid in liveCompanyIDsByClaimedDomain[domain] ?? [] {
                if let info = liveCompanies[cid], seenCandidates.insert(cid).inserted {
                    candidateLiveIDs.append(cid)
                    consider(DomainOwnerCandidate(companyID: cid, tier: try liveCompanyTier(cid, info: info)))
                }
            }
            for (cid, shadow) in shadowCompanies where shadow.claimedDomains.contains(domain) {
                if seenCandidates.insert(cid).inserted {
                    consider(DomainOwnerCandidate(companyID: cid, tier: try shadowCompanyTier(cid)))
                }
            }

            // O(log N) indexed lookup (or preloaded map) of every live, displaced, or shadow company
            // in `scopeAccount` + unbound claiming `domain`.
            let indexedClaimants = allExistingPreloaded
                ? (allIndexedClaimantsByDomain[domain] ?? [])
                : try String.fetchAll(indexedClaimantsStmt, arguments: [domain, scopeAccount, scopeAccount])
            for cid in indexedClaimants {
                guard seenCandidates.insert(cid).inserted else { continue }
                if let info = try loadLiveCompany(cid) {
                    if (claimedDomainsByCompany[cid] ?? []).contains(domain) {
                        candidateLiveIDs.append(cid)
                        consider(DomainOwnerCandidate(companyID: cid, tier: try liveCompanyTier(cid, info: info)))
                    }
                } else if let shadow = try loadEligibleShadowCompany(cid),
                          shadow.claimedDomains.contains(domain) {
                    consider(DomainOwnerCandidate(companyID: cid, tier: try shadowCompanyTier(cid)))
                }
            }
            claimantCompanyIDsByDomain[domain] = candidateLiveIDs

            // Record the deterministic winner for `domain`. Tier 0 (manual/own-content) and Tier 1
            // (auto with manual people) always outrank Tier 2 (auto without manual people); if a
            // Tier 2 winner ends up with zero referenced people, Step 6a skips materializing it
            // (for shadows) and Step 6c prunes it (for live rows).
            if let resolved = winner {
                domainOwner[domain] = resolved
                touchedCompanyIDs.insert(resolved.companyID)
            } else {
                domainOwner.removeValue(forKey: domain)
            }
        }

        for domain in resolvedDomains.sorted() {
            try resolveDomain(domain)
        }

        // Read-only fallback for a newly created contact (`savePerson`) when `scopeAccount` +
        // unbound have no surviving company for its domain: read the existing `companyDomains`
        // owner without loading it into `touchedCompanyIDs` or mutating any foreign rows.
        if foreignTargets.allowReadOnlyForeignCompanyFallback {
            let anyActiveDomainOwnerStmt = try db.cachedStatement(
                sql: "SELECT companyID FROM companyDomains WHERE domain = ? OR domain = ? ORDER BY domain LIMIT 1"
            )
            for domain in resolvedDomains where domainOwner[domain] == nil {
                if let foreignCID = try String.fetchOne(anyActiveDomainOwnerStmt, arguments: [domain, "www." + domain]) {
                    readOnlyForeignOwnerByDomain[domain] = foreignCID
                }
            }
        }

        // 3. Create brand-new auto companies ONLY for allowed newly-added local people whose
        //    work domain currently has no live or synced owner (outside apply-guard so sync uploads them).
        var domainsToCreate: [String] = []
        switch scope.createMissingAutoCompanies {
        case .none:
            break
        case .allUnlinked:
            var seen: Set<String> = []
            for person in affectedPeopleByID.values where !person.companyManual && person.companyID == nil {
                guard let domain = Self.syncWorkDomain(email: person.email),
                      domainOwner[domain] == nil,
                      readOnlyForeignOwnerByDomain[domain] == nil,
                      seen.insert(domain).inserted else { continue }
                domainsToCreate.append(domain)
            }
        case .emails(let allowedEmails):
            if !allowedEmails.isEmpty {
                var seen: Set<String> = []
                for person in affectedPeopleByID.values where !person.companyManual && allowedEmails.contains(person.email) {
                    guard let domain = Self.syncWorkDomain(email: person.email),
                          domainOwner[domain] == nil,
                          readOnlyForeignOwnerByDomain[domain] == nil,
                          seen.insert(domain).inserted else { continue }
                    domainsToCreate.append(domain)
                }
            }
        }

        if !domainsToCreate.isEmpty {
            let stamp = AppDatabase.timestamp(date)
            let anyActiveDomainStmt = try db.cachedStatement(
                sql: "SELECT companyID FROM companyDomains WHERE domain = ? OR domain = ? LIMIT 1"
            )
            let insertCompanyStmt = try db.cachedStatement(sql: "INSERT INTO companies(id, auto, createdAt, updatedAt) VALUES (?, 1, ?, ?)")
            let insertDomainStmt = try db.cachedStatement(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)")
            let insertClaimStmt = try db.cachedStatement(sql: "INSERT OR REPLACE INTO syncCompanyDomainClaims(domain, companyID, position) VALUES (?, ?, 0)")
            for domain in domainsToCreate {
                // Never collide with a `companyDomains.domain` row already held by another account.
                if try String.fetchOne(anyActiveDomainStmt, arguments: [domain, "www." + domain]) != nil {
                    continue
                }
                let newID = UUID().uuidString
                try insertCompanyStmt.execute(arguments: [newID, stamp, stamp])
                try insertDomainStmt.execute(arguments: [domain, newID])
                try insertClaimStmt.execute(arguments: [domain, newID])
                liveCompanies[newID] = LiveCompanyInfo(id: newID, name: "", description: "", auto: true, hasLogo: false, accountHash: activeAccount)
                rawActiveDomainsByCompany[newID] = [domain]
                activeDomainsByCompany[newID] = [domain]
                indexLiveClaims(newID, domains: [domain])
                domainOwner[domain] = DomainOwnerCandidate(companyID: newID, tier: .autoEmptyOfManualPeople)
                touchedCompanyIDs.insert(newID)
            }
        }

        // 4. Load only the people whose company link could change (indexed lookups, zero full-table scans).
        if !allExistingPreloaded {
            var companiesNeedingPeopleRefresh = scope.companiesWithDroppedDomains
            let unlinkedDomainPeopleStmt = try db.cachedStatement(sql: """
                SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                FROM people p
                LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                WHERE p.companyID IS NULL AND p.companyManual = 0
                  AND substr(p.email, instr(p.email, '@') + 1) IN (?, ?)
                  AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                """)
            for domain in resolvedDomains {
                let prev = oldOwnerByDomain[domain]
                let next = domainOwner[domain]?.companyID
                if prev != next || domainsWithChangedClaimsNormalized.contains(domain) {
                    if let prev, prev != next { companiesNeedingPeopleRefresh.insert(prev) }
                    for claimantID in claimantCompanyIDsByDomain[domain] ?? [] where claimantID != next {
                        companiesNeedingPeopleRefresh.insert(claimantID)
                    }
                    if next != nil {
                        for row in try Row.fetchAll(unlinkedDomainPeopleStmt, arguments: [domain, "www." + domain, scopeAccount, scopeAccount]) {
                            loadPersonRow(row)
                        }
                    }
                }
            }
            if !companiesNeedingPeopleRefresh.isEmpty {
                let nonManualCompanyPeopleStmt = try db.cachedStatement(sql: """
                    SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                    FROM people p
                    LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                    WHERE p.companyID = ? AND p.companyManual = 0
                      AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                    """)
                let allCompanyPeopleStmt = try db.cachedStatement(sql: """
                    SELECT p.id, p.email, p.companyID, p.companyManual, COALESCE(s.accountHash, '') AS accountHash
                    FROM people p
                    LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                    WHERE p.companyID = ?
                      AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                    """)
                for cid in companiesNeedingPeopleRefresh {
                    // If `cid` was explicitly deleted/tombstoned, also load manual people pointing to
                    // it so dangling links into a deleted company are cleared.
                    let isDeleted = liveCompanies[cid] == nil ? try isExplicitlyDeletedCompany(cid) : false
                    let stmt = isDeleted ? allCompanyPeopleStmt : nonManualCompanyPeopleStmt
                    for row in try Row.fetchAll(stmt, arguments: [cid, scopeAccount, scopeAccount]) {
                        loadPersonRow(row)
                    }
                }
            }
        }

        // If a loaded non-manual person has a work domain outside `resolvedDomains` (e.g. a
        // company was deleted while an unrelated non-manual person pointed to it), resolve it too.
        var extraDomains: Set<String> = []
        for person in affectedPeopleByID.values where !person.companyManual {
            if let domain = Self.syncWorkDomain(email: person.email), !resolvedDomains.contains(domain) {
                extraDomains.insert(domain)
            }
        }
        if !extraDomains.isEmpty {
            for domain in extraDomains.sorted() {
                resolvedDomains.insert(domain)
                _ = try loadOldOwner(for: domain)
                try resolveDomain(domain)
            }
        }

        // 5. Compute target `companyID` for every affected person and collect referenced companies.
        var targetCompanyByPerson: [String: String?] = [:]
        var deferredManualCompanyByPerson: [String: String] = [:]
        var referencedCompanyIDs: Set<String> = []
        var candidateOrphanIDs: Set<String> = touchedCompanyIDs
        var effectiveForeignOrphanCleanupIDs: Set<String> = foreignTargets.orphanCleanupCompanyIDs
        let liveBoundCompanyMatchesDomainStmt = try db.cachedStatement(sql: """
            SELECT EXISTS(
                SELECT 1 FROM companies c
                JOIN syncItems s ON s.kind = 'company' AND s.id = c.id AND s.accountHash <> ''
                WHERE c.id = ?
                  AND (EXISTS(SELECT 1 FROM syncCompanyDomainClaims cl WHERE cl.companyID = c.id AND cl.domain = ?)
                       OR EXISTS(SELECT 1 FROM companyDomains cd WHERE cd.companyID = c.id AND (cd.domain = ? OR cd.domain = ?)))
            )
            """)
        for person in affectedPeopleByID.values {
            let target: String?
            if person.companyManual {
                if let cid = person.companyID, liveCompanies[cid] == nil {
                    if try isExplicitlyDeletedCompany(cid) {
                        target = nil
                        deferredManualCompanyByPerson[person.id] = cid
                    } else {
                        target = cid
                        _ = try loadEligibleShadowCompany(cid)
                    }
                } else {
                    target = person.companyID
                }
            } else if let domain = Self.syncWorkDomain(email: person.email) {
                if let ownerID = domainOwner[domain]?.companyID {
                    target = ownerID
                } else if foreignTargets.allowReadOnlyForeignCompanyFallback,
                          foreignTargets.directPersonIDs.contains(person.id),
                          let foreignOwnerID = readOnlyForeignOwnerByDomain[domain] {
                    target = foreignOwnerID
                } else if !isLocalUserAction,
                          activeAccount.isEmpty,
                          let existingCID = person.companyID,
                          (try Bool.fetchOne(
                              liveBoundCompanyMatchesDomainStmt,
                              arguments: [existingCID, domain, domain, "www." + domain]
                          )) == true {
                    // Background reconcile while signed out (no active account yet): preserve an
                    // unbound person's valid link into a live account-bound company until an
                    // account activates and reconciles definitively for that account.
                    target = existingCID
                } else {
                    target = nil
                }
            } else {
                target = nil
            }
            targetCompanyByPerson[person.id] = target
            if let target {
                referencedCompanyIDs.insert(target)
            }
            if let oldCID = person.companyID, oldCID != target {
                candidateOrphanIDs.insert(oldCID)
                if isLocalUserAction {
                    effectiveForeignOrphanCleanupIDs.insert(oldCID)
                }
            }
        }

        // 6. Apply all derived state changes inside the sync-apply guard so reconciliation never
        //    marks unchanged items dirty or triggers echo uploads.
        func applyDerivedChanges() throws {
            // 6a. Materialize any needed eligible auto shadow company referenced by at least one
            //     person (an auto company without own content must never exist with zero people).
            let shadowIDsToMaterialize = referencedCompanyIDs
                .filter { liveCompanies[$0] == nil && shadowCompanies[$0] != nil }
            for cid in shadowIDsToMaterialize.sorted() {
                guard let shadow = shadowCompanies[cid] else { continue }
                let fields = shadow.record.content.fields
                let name = Self.stringValue(fields["name"]) ?? ""
                let description = Self.stringValue(fields["description"]) ?? ""
                let auto = Self.boolValue(fields["auto"]) ?? true
                let logoData = Self.blobValue(fields["logo"])
                let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? AppDatabase.timestamp(date)
                let updatedAt = Self.resolvedUpdatedAt(from: shadow.record.content, fallback: createdAt)
                try db.execute(sql: """
                    INSERT INTO companies(id, name, description, auto, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        description = excluded.description,
                        auto = excluded.auto,
                        createdAt = excluded.createdAt,
                        updatedAt = excluded.updatedAt
                    """, arguments: [cid, name, description, auto ? 1 : 0, createdAt, updatedAt])
                if let logoData {
                    let logoUpdatedAt = Self.fieldTimestamp(fields["logo"]) ?? updatedAt
                    try db.execute(sql: """
                        INSERT INTO companyLogos(companyID, image, updatedAt) VALUES (?, ?, ?)
                        ON CONFLICT(companyID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt
                        """, arguments: [cid, logoData, logoUpdatedAt])
                }
                liveCompanies[cid] = LiveCompanyInfo(
                    id: cid,
                    name: name,
                    description: description,
                    auto: auto,
                    hasLogo: logoData != nil,
                    accountHash: scopeAccount
                )
                rawActiveDomainsByCompany[cid] = []
                activeDomainsByCompany[cid] = []
                indexLiveClaims(cid, domains: shadow.claimedDomains)
                touchedCompanyIDs.insert(cid)
            }

            // 6b. Update people whose linked company changed (non-manual people following domain
            //     ownership, plus manual people whose link pointed to an explicitly deleted company).
            //     In a local user action while signed into a different account, ONLY people
            //     explicitly named in `foreignTargets.directPersonIDs` may rebind per U13;
            //     otherwise queue any person never seen by the server.
            let updatePersonStmt = try db.cachedStatement(sql: "UPDATE people SET companyID = ? WHERE id = ?")
            for person in affectedPeopleByID.values {
                let target = targetCompanyByPerson[person.id] ?? nil
                if person.companyID != target {
                    try updatePersonStmt.execute(arguments: [target, person.id])
                    if isLocalUserAction,
                       !activeAccount.isEmpty,
                       !person.accountHash.isEmpty,
                       person.accountHash != activeAccount,
                       foreignTargets.directPersonIDs.contains(person.id) {
                        try Self.rebindPersonToActiveAccountAfterLocalAction(
                            id: person.id,
                            activeAccount: activeAccount,
                            at: date,
                            in: db
                        )
                    } else {
                        try Self.queueUnsyncedItemForUpload(kind: ItemSyncKind.person, id: person.id, activeAccount: activeAccount, at: date, in: db)
                    }
                }
                if let deferredCID = deferredManualCompanyByPerson[person.id] {
                    try Self.saveDeferredManualCompanyID(deferredCID, for: person.id, in: db)
                }
            }

            // 6c. Remove any candidate automatic company left with zero people and no own content (AC1),
            //     plus any foreign auto company explicitly named in `orphanCleanupCompanyIDs` whose
            //     last employee was just deleted or unpinned.
            var orphanIDs: [String] = []
            var checkedOrphanIDs: Set<String> = []
            let hasPeopleStmt = try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM people WHERE companyID = ?)")
            for cid in candidateOrphanIDs.sorted() {
                guard let info = try loadLiveCompany(cid) else { continue }
                checkedOrphanIDs.insert(cid)
                guard info.auto && !info.hasOwnContent else { continue }
                let hasPeople: Bool
                if allExistingPreloaded && referencedCompanyIDs.contains(cid) {
                    hasPeople = true
                } else {
                    hasPeople = (try Bool.fetchOne(hasPeopleStmt, arguments: [cid])) == true
                }
                if !hasPeople {
                    orphanIDs.append(cid)
                }
            }
            if !effectiveForeignOrphanCleanupIDs.isEmpty {
                let foreignAutoInfoStmt = try db.cachedStatement(sql: """
                    SELECT c.name, c.description, c.auto,
                           EXISTS(SELECT 1 FROM companyLogos l WHERE l.companyID = c.id) AS hasLogo
                    FROM companies c
                    WHERE c.id = ?
                    """)
                for cid in effectiveForeignOrphanCleanupIDs.sorted() where !checkedOrphanIDs.contains(cid) {
                    guard let row = try Row.fetchOne(foreignAutoInfoStmt, arguments: [cid]) else { continue }
                    let isEmptyAuto = (row["auto"] as Int) != 0
                        && (row["name"] as String).isEmpty
                        && (row["description"] as String).isEmpty
                        && (row["hasLogo"] as Int) == 0
                    guard isEmptyAuto else { continue }
                    if (try Bool.fetchOne(hasPeopleStmt, arguments: [cid])) != true {
                        orphanIDs.append(cid)
                    }
                }
            }
            if !orphanIDs.isEmpty {
                let deleteDomainsStmt = try db.cachedStatement(sql: "DELETE FROM companyDomains WHERE companyID = ?")
                let deleteLogosStmt = try db.cachedStatement(sql: "DELETE FROM companyLogos WHERE companyID = ?")
                let deleteCompanyStmt = try db.cachedStatement(sql: "DELETE FROM companies WHERE id = ?")
                let isSyncedCompanyStmt = try db.cachedStatement(sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM syncItems
                        WHERE kind = ? AND id = ? AND (acceptedSnapshot IS NOT NULL OR pendingUpload IS NOT NULL)
                    )
                    """)
                let clearUnsyncedStmt = try db.cachedStatement(sql: """
                    UPDATE syncItems SET dirty = 0, dirtyAt = '', fieldStamps = '{}'
                    WHERE kind = ? AND id = ? AND acceptedSnapshot IS NULL AND pendingUpload IS NULL
                    """)
                for orphanID in orphanIDs {
                    try deleteDomainsStmt.execute(arguments: [orphanID])
                    try deleteLogosStmt.execute(arguments: [orphanID])
                    try deleteCompanyStmt.execute(arguments: [orphanID])
                    let isSynced = (try Bool.fetchOne(isSyncedCompanyStmt, arguments: [ItemSyncKind.company, orphanID])) == true
                    if !isSynced {
                        try Self.replaceCompanyDomainClaims([], for: orphanID, in: db)
                    }
                    try clearUnsyncedStmt.execute(arguments: [ItemSyncKind.company, orphanID])
                    liveCompanies.removeValue(forKey: orphanID)
                    rawActiveDomainsByCompany.removeValue(forKey: orphanID)
                    activeDomainsByCompany.removeValue(forKey: orphanID)
                    claimedDomainsByCompany.removeValue(forKey: orphanID)
                }
            }

            // 6d. Synchronize `companyDomains` ONLY for touched surviving companies, skipping
            //     domains currently held by another account in `companyDomains` without spuriously
            //     rewriting unchanged rows or dirtying unsynced companies.
            let foreignDomainOwnerStmt = try db.cachedStatement(sql: """
                SELECT cd.companyID FROM companyDomains cd
                JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                WHERE (cd.domain = ? OR cd.domain = ?)
                  AND cd.companyID <> ?
                  AND s.accountHash <> '' AND (? = '' OR s.accountHash <> ?)
                LIMIT 1
                """)
            var foreignDomainCache: [String: Bool] = [:]
            func isForeignOccupiedDomain(_ domain: String, forCompany cid: String, companyAccount: String) throws -> Bool {
                if allExistingPreloaded { return foreignActiveDomains.contains(domain) }
                let ownerAccount = !companyAccount.isEmpty ? companyAccount : scopeAccount
                let cacheKey = "\(domain)|\(ownerAccount)|\(cid)"
                if let cached = foreignDomainCache[cacheKey] { return cached }
                let occupied = try String.fetchOne(
                    foreignDomainOwnerStmt,
                    arguments: [domain, "www." + domain, cid, ownerAccount, ownerAccount]
                ) != nil
                foreignDomainCache[cacheKey] = occupied
                return occupied
            }
            var desiredActiveByCompany: [String: [String]] = [:]
            var companiesNeedingDomainRewrite: [String] = []
            for cid in touchedCompanyIDs.sorted() {
                guard let info = liveCompanies[cid] else { continue }
                let claimed = claimedDomainsByCompany[cid] ?? []
                let currentActiveSet = Set(activeDomainsByCompany[cid] ?? [])
                var desiredActive: [String] = []
                for domain in claimed {
                    let shouldOwn = resolvedDomains.contains(domain)
                        ? (domainOwner[domain]?.companyID == cid)
                        : currentActiveSet.contains(domain)
                    if shouldOwn, !(try isForeignOccupiedDomain(domain, forCompany: cid, companyAccount: info.accountHash)) {
                        desiredActive.append(domain)
                    }
                }
                desiredActiveByCompany[cid] = desiredActive
                if (rawActiveDomainsByCompany[cid] ?? []) != desiredActive {
                    companiesNeedingDomainRewrite.append(cid)
                }
            }
            if !companiesNeedingDomainRewrite.isEmpty {
                let deleteCompanyDomainsStmt = try db.cachedStatement(sql: "DELETE FROM companyDomains WHERE companyID = ?")
                let deleteSpecificDomainStmt = try db.cachedStatement(sql: "DELETE FROM companyDomains WHERE domain = ? OR domain = ?")
                let insertCompanyDomainStmt = try db.cachedStatement(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)")
                for cid in companiesNeedingDomainRewrite {
                    try deleteCompanyDomainsStmt.execute(arguments: [cid])
                }
                for cid in companiesNeedingDomainRewrite {
                    for domain in desiredActiveByCompany[cid] ?? [] {
                        try deleteSpecificDomainStmt.execute(arguments: [domain, "www." + domain])
                        try insertCompanyDomainStmt.execute(arguments: [domain, cid])
                    }
                    try Self.queueUnsyncedItemForUpload(kind: ItemSyncKind.company, id: cid, activeAccount: activeAccount, at: date, in: db)
                }
            }
        }
        if alreadyInApplyGuard {
            try applyDerivedChanges()
        } else {
            try withSyncItemsApplyGuard(in: db, applyDerivedChanges)
        }
    }

    private func applyLabelRecord(_ record: ItemRecord, in db: Database) throws {
        guard UUID(uuidString: record.id) != nil else { return }
        let fields = record.content.fields
        guard let name = Self.nonEmptyStringValue(fields["name"]) else { return }
        let icon = Self.nonEmptyStringValue(fields["icon"]) ?? "bookmark"
        let color = Self.nonEmptyStringValue(fields["color"]) ?? "gray"
        let position = Int(Self.intValue(fields["position"]) ?? 0)

        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        // Resolve rare case-insensitive name collisions against a distinct label ID deterministically
        // without crashing SQLite's UNIQUE COLLATE NOCASE constraint.
        var effectiveName = name
        if let otherID = try String.fetchOne(
            db,
            sql: "SELECT id FROM labels WHERE name = ? COLLATE NOCASE AND id <> ?",
            arguments: [name, record.id]
        ) {
            if record.id < otherID {
                let disambiguated = "\(name) (\(otherID.prefix(4)))"
                try db.execute(sql: "UPDATE labels SET name = ? WHERE id = ?", arguments: [disambiguated, otherID])
            } else {
                effectiveName = "\(name) (\(record.id.prefix(4)))"
            }
        }

        try db.execute(sql: """
            INSERT INTO labels(id, name, icon, color, position, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                icon = excluded.icon,
                color = excluded.color,
                position = excluded.position,
                createdAt = excluded.createdAt,
                updatedAt = excluded.updatedAt
            """, arguments: [record.id, effectiveName, icon, color, position, createdAt, updatedAt])
    }

    private func applySpaceRecord(_ record: ItemRecord, in db: Database) throws {
        guard UUID(uuidString: record.id) != nil else { return }
        let fields = record.content.fields
        guard let name = Self.nonEmptyStringValue(fields["name"]) else { return }
        let description = Self.stringValue(fields["description"]) ?? ""
        let icon = Self.stringValue(fields["icon"]) ?? ""
        let color = Self.stringValue(fields["color"]) ?? ""
        let context = Self.stringValue(fields["context"]) ?? ""
        let position = Int(Self.intValue(fields["position"]) ?? 0)

        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        try db.execute(sql: """
            INSERT INTO spaces(id, name, description, icon, color, context, position, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                description = excluded.description,
                icon = excluded.icon,
                color = excluded.color,
                context = excluded.context,
                position = excluded.position,
                createdAt = excluded.createdAt,
                updatedAt = excluded.updatedAt
            """, arguments: [record.id, name, description, icon, color, context, position, createdAt, updatedAt])

        // Owned child collection `spaceResources`, deduplicated by `urlKey` via ItemSyncMerge (U2, U5).
        // `calendarSpaces` remains strictly local (U2).
        let resourceRows: [String: ItemChildRow] = record.content.children["resources"]?.rows ?? [:]
        var resources: [SpaceResourceEntry] = []
        resources.reserveCapacity(resourceRows.count)
        for child in resourceRows.values {
            guard UUID(uuidString: child.id) != nil,
                  let url = Self.nonEmptyStringValue(child.fields["url"]) else { continue }
            let title = Self.stringValue(child.fields["title"]) ?? ""
            let storedKey = Self.nonEmptyStringValue(child.fields["urlKey"])
            guard let urlKey = (try? NormalizedNoteLink.normalize(url, title: title).urlKey) ?? storedKey else { continue }
            let pos = Int(Self.intValue(child.fields["position"]) ?? 0)
            resources.append(SpaceResourceEntry(id: child.id, url: url, urlKey: urlKey, title: title, position: pos))
        }
        resources.sort { (lhs: SpaceResourceEntry, rhs: SpaceResourceEntry) -> Bool in
            lhs.position == rhs.position ? lhs.id < rhs.id : lhs.position < rhs.position
        }

        try db.execute(sql: "DELETE FROM spaceResources WHERE spaceID = ?", arguments: [record.id])
        var seenURLKeys: Set<String> = []
        for res in resources where seenURLKeys.insert(res.urlKey).inserted {
            try db.execute(sql: """
                INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [res.id, record.id, res.url, res.urlKey, res.title, res.position])
        }
    }

    private func applyOwnerEmailsRecord(
        _ record: ItemRecord,
        personNameChanges: inout [(personID: String, source: AppDatabase.PersonNameChangeSource)],
        in db: Database
    ) throws -> (companyIDs: Set<String>, domains: Set<String>) {
        let emailRows: [String: ItemChildRow] = record.content.children["emails"]?.rows ?? [:]
        let emails: [String] = emailRows.keys
            .map { PersonEmail.normalize($0) }
            .filter { PersonEmail.isValid($0) }
            .sorted()

        for email in emails {
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES (?)", arguments: [email])
        }

        // Remove any empty person rows matching newly-learned owner addresses so owner cards
        // never appear and disappear in a loop across Macs (U12, AC3).
        var erasedCompanyIDs: Set<String> = []
        var erasedDomains: Set<String> = []
        let allOwners = try AppDatabase.ownerEmails(in: db)
        for email in allOwners {
            let personID = AppDatabase.personID(for: email).uuidString
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM people WHERE id = ?", arguments: [personID]) else {
                continue
            }
            let hasPhoto = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM personPhotos WHERE personID = ?)",
                arguments: [personID]
            ) ?? false
            let spaceID = try String.fetchOne(
                db,
                sql: "SELECT spaceID FROM personSpaces WHERE personID = ?",
                arguments: [personID]
            )
            if Self.isEmptyOwnerPerson(
                role: row["role"],
                about: row["about"],
                labelID: row["labelID"],
                companyManual: row["companyManual"],
                hasPhoto: hasPhoto,
                spaceID: spaceID
            ) {
                if let cid: String = row["companyID"] { erasedCompanyIDs.insert(cid) }
                if let domain = Self.syncWorkDomain(email: email) { erasedDomains.insert(domain) }
                try Self.eraseEmptyOwnerPersonRow(id: personID, in: db)
                personNameChanges.append((personID, .externalDelete))
            }
        }
        return (erasedCompanyIDs, erasedDomains)
    }

    private func applyPromiseStatusRecord(_ record: ItemRecord, in db: Database) throws {
        guard !record.id.isEmpty else { return }
        let fields = record.content.fields
        guard let name = Self.nonEmptyStringValue(fields["name"]),
              let stageRaw = Self.nonEmptyStringValue(fields["stage"]),
              PromiseStage(rawValue: stageRaw) != nil else { return }
        let color = Self.stringValue(fields["color"]) ?? ""
        let description = Self.stringValue(fields["description"]) ?? ""
        let position = Int(Self.intValue(fields["position"]) ?? 0)
        let isDefault = Self.boolValue(fields["isDefault"]) ?? false
        let deletedAt = Self.nonEmptyStringValue(fields["deletedAt"])

        try db.execute(sql: """
            INSERT INTO promiseStatuses(id, name, stage, color, description, position, isDefault, deletedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                stage = excluded.stage,
                color = excluded.color,
                description = excluded.description,
                position = excluded.position,
                isDefault = excluded.isDefault,
                deletedAt = excluded.deletedAt
            """, arguments: [
                record.id, name, stageRaw, color, description, position, isDefault ? 1 : 0, deletedAt
            ])
    }

    private func applyPromiseRecord(_ record: ItemRecord, in db: Database) throws {
        guard UUID(uuidString: record.id) != nil else { return }
        let fields = record.content.fields
        guard let title = Self.nonEmptyStringValue(fields["title"]),
              let status = Self.nonEmptyStringValue(fields["status"]),
              let directionRaw = Self.nonEmptyStringValue(fields["direction"]),
              PromiseDirection(rawValue: directionRaw) != nil else { return }

        let description = Self.stringValue(fields["description"]) ?? ""
        // Preserve personID verbatim even if the person item has not arrived yet;
        // personName keeps the promise readable until the person syncs.
        let personID = Self.uuidStringValue(fields["personID"])
        let personName = Self.stringValue(fields["personName"]) ?? ""
        let dueDate = Self.stringValue(fields["dueDate"]) ?? ""
        let dueText = Self.stringValue(fields["dueText"]) ?? ""
        let cardID = Self.uuidStringValue(fields["cardID"])
        let quote = Self.stringValue(fields["quote"]) ?? ""
        let quoteAt = Self.intValue(fields["quoteAt"]).map(Int.init)
        let quoteSpeaker = Self.stringValue(fields["quoteSpeaker"]) ?? ""
        let closedAt = Self.nonEmptyStringValue(fields["closedAt"])

        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        try db.execute(sql: """
            INSERT INTO promises(
                id, title, description, status, direction, personID, personName,
                dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker,
                closedAt, createdAt, updatedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                description = excluded.description,
                status = excluded.status,
                direction = excluded.direction,
                personID = excluded.personID,
                personName = excluded.personName,
                dueDate = excluded.dueDate,
                dueText = excluded.dueText,
                cardID = excluded.cardID,
                quote = excluded.quote,
                quoteAt = excluded.quoteAt,
                quoteSpeaker = excluded.quoteSpeaker,
                closedAt = excluded.closedAt,
                createdAt = excluded.createdAt,
                updatedAt = excluded.updatedAt
            """, arguments: [
                record.id, title, description, status, directionRaw, personID, personName,
                dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker,
                closedAt, createdAt, updatedAt
            ])

        // 1. Owned child collection `promiseLinks`, deduplicated by `urlKey` (AC3).
        let linkRows: [String: ItemChildRow] = record.content.children["links"]?.rows ?? [:]
        var links: [PromiseLinkEntry] = []
        links.reserveCapacity(linkRows.count)
        for child in linkRows.values {
            guard UUID(uuidString: child.id) != nil,
                  let url = Self.nonEmptyStringValue(child.fields["url"]) else { continue }
            let linkTitle = Self.stringValue(child.fields["title"]) ?? ""
            let storedKey = Self.nonEmptyStringValue(child.fields["urlKey"])
            guard let urlKey = (try? NormalizedNoteLink.normalize(url, title: linkTitle).urlKey) ?? storedKey else { continue }
            let linkCreatedAt = Self.nonEmptyStringValue(child.fields["createdAt"]) ?? createdAt
            links.append(PromiseLinkEntry(id: child.id, url: url, urlKey: urlKey, title: linkTitle, createdAt: linkCreatedAt))
        }
        links.sort { lhs, rhs in
            lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt < rhs.createdAt
        }
        try db.execute(sql: "DELETE FROM promiseLinks WHERE promiseID = ?", arguments: [record.id])
        var seenURLKeys: Set<String> = []
        for link in links where seenURLKeys.insert(link.urlKey).inserted {
            try db.execute(sql: """
                INSERT INTO promiseLinks(id, promiseID, url, urlKey, title, createdAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [link.id, record.id, link.url, link.urlKey, link.title, link.createdAt])
        }

        // 2. Owned child collection `promiseComments`.
        let commentRows: [String: ItemChildRow] = record.content.children["comments"]?.rows ?? [:]
        var comments: [PromiseCommentEntry] = []
        comments.reserveCapacity(commentRows.count)
        for child in commentRows.values {
            guard Self.canStorePromiseCommentLocally(child),
                  let authorRaw = Self.nonEmptyStringValue(child.fields["author"]),
                  let body = Self.nonEmptyStringValue(child.fields["body"]) else { continue }
            let parentID = Self.uuidStringValue(child.fields["parentID"])
            let agentName = authorRaw == PromiseCommentAuthor.agent.rawValue ? (Self.stringValue(child.fields["agentName"]) ?? "") : ""
            let cCreatedAt = Self.nonEmptyStringValue(child.fields["createdAt"]) ?? createdAt
            let cUpdatedAt = Self.nonEmptyStringValue(child.fields["updatedAt"]) ?? cCreatedAt
            comments.append(PromiseCommentEntry(
                id: child.id, parentID: parentID, author: authorRaw, agentName: agentName,
                body: body, createdAt: cCreatedAt, updatedAt: cUpdatedAt
            ))
        }
        comments.sort { lhs, rhs in
            let lIsReply = lhs.parentID != nil
            let rIsReply = rhs.parentID != nil
            if lIsReply != rIsReply { return !lIsReply }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
        try db.execute(sql: "DELETE FROM promiseComments WHERE promiseID = ?", arguments: [record.id])
        for comment in comments {
            try db.execute(sql: """
                INSERT INTO promiseComments(id, promiseID, parentID, author, agentName, body, createdAt, updatedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    comment.id, record.id, comment.parentID, comment.author,
                    comment.agentName, comment.body, comment.createdAt, comment.updatedAt
                ])
        }

        // 3. Owned child collection `promiseEvents` (append-only, preserving local row IDs for existing events, AC2).
        var eventIDToLocalID: [String: Int64] = [:]
        for existing in try Row.fetchAll(
            db,
            sql: "SELECT id, eventID FROM promiseEvents WHERE promiseID = ? AND eventID <> ''",
            arguments: [record.id]
        ) {
            eventIDToLocalID[existing["eventID"]] = existing["id"]
        }

        let eventRows: [String: ItemChildRow] = record.content.children["events"]?.rows ?? [:]
        var events: [PromiseEventEntry] = []
        events.reserveCapacity(eventRows.count)
        for child in eventRows.values {
            guard Self.canStorePromiseEventLocally(child),
                  let kindRaw = Self.nonEmptyStringValue(child.fields["kind"]) else { continue }
            events.append(PromiseEventEntry(
                eventID: child.id,
                kind: kindRaw,
                agent: Self.stringValue(child.fields["agent"]) ?? "",
                field: Self.stringValue(child.fields["field"]) ?? "",
                oldValue: Self.stringValue(child.fields["oldValue"]) ?? "",
                newValue: Self.stringValue(child.fields["newValue"]) ?? "",
                cardID: Self.uuidStringValue(child.fields["cardID"]),
                quote: Self.stringValue(child.fields["quote"]) ?? "",
                quoteAt: Self.intValue(child.fields["quoteAt"]).map(Int.init),
                quoteSpeaker: Self.stringValue(child.fields["quoteSpeaker"]) ?? "",
                url: Self.stringValue(child.fields["url"]) ?? "",
                note: Self.stringValue(child.fields["note"]) ?? "",
                seq: Int(Self.intValue(child.fields["seq"]) ?? 0),
                createdAt: Self.nonEmptyStringValue(child.fields["createdAt"]) ?? createdAt
            ))
        }
        events.sort { lhs, rhs in
            let lCreated = lhs.kind == PromiseEventKind.created.rawValue ? 0 : 1
            let rCreated = rhs.kind == PromiseEventKind.created.rawValue ? 0 : 1
            if lCreated != rCreated { return lCreated < rCreated }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.eventID < rhs.eventID
        }
        for event in events {
            if let existingLocalID = eventIDToLocalID[event.eventID] {
                try db.execute(sql: """
                    UPDATE promiseEvents
                    SET kind = ?, agent = ?, field = ?, oldValue = ?, newValue = ?,
                        cardID = ?, quote = ?, quoteAt = ?, quoteSpeaker = ?, url = ?, note = ?, seq = ?, createdAt = ?
                    WHERE id = ?
                    """, arguments: [
                        event.kind, event.agent, event.field, event.oldValue, event.newValue,
                        event.cardID, event.quote, event.quoteAt, event.quoteSpeaker, event.url, event.note, event.seq, event.createdAt,
                        existingLocalID
                    ])
            } else {
                try db.execute(sql: """
                    INSERT INTO promiseEvents(
                        promiseID, eventID, kind, agent, field, oldValue, newValue,
                        cardID, quote, quoteAt, quoteSpeaker, url, note, seq, createdAt
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        record.id, event.eventID, event.kind, event.agent, event.field, event.oldValue, event.newValue,
                        event.cardID, event.quote, event.quoteAt, event.quoteSpeaker, event.url, event.note, event.seq, event.createdAt
                    ])
                eventIDToLocalID[event.eventID] = db.lastInsertedRowID
            }
        }

        // 4. Owned child collection `promiseQuoteSources` and text-free cut/deleted state in `recordingCutQuotes`.
        let existingLocalCuts: [String: (piece: String, state: String, quote: String, quoteAt: Int?, quoteSpeaker: String)] = {
            var map: [String: (piece: String, state: String, quote: String, quoteAt: Int?, quoteSpeaker: String)] = [:]
            if let rows = try? Row.fetchAll(
                db,
                sql: "SELECT ownerKind, ownerID, piece, state, quote, quoteAt, quoteSpeaker FROM recordingCutQuotes WHERE promiseID = ?",
                arguments: [record.id]
            ) {
                for row in rows {
                    let key = "\(row["ownerKind"] as String):\(row["ownerID"] as String)"
                    map[key] = (row["piece"], row["state"], row["quote"], row["quoteAt"], row["quoteSpeaker"])
                }
            }
            return map
        }()

        try db.execute(sql: """
            DELETE FROM promiseQuoteSources
            WHERE (ownerKind = 'promise' AND ownerID = ?)
               OR (ownerKind = 'event' AND ownerID IN (SELECT CAST(id AS TEXT) FROM promiseEvents WHERE promiseID = ?))
            """, arguments: [record.id, record.id])
        try db.execute(sql: "DELETE FROM recordingCutQuotes WHERE promiseID = ?", arguments: [record.id])

        let quoteSourceRows: [String: ItemChildRow] = record.content.children["quoteSources"]?.rows ?? [:]
        for key in quoteSourceRows.keys.sorted() {
            guard let child = quoteSourceRows[key],
                  let ownerKind = Self.nonEmptyStringValue(child.fields["ownerKind"]),
                  let stableOwnerID = Self.nonEmptyStringValue(child.fields["ownerID"]) else { continue }
            let localOwnerID: String
            switch ownerKind {
            case "promise":
                guard stableOwnerID == record.id else { continue }
                localOwnerID = record.id
            case "event":
                guard let localEventID = eventIDToLocalID[stableOwnerID] else { continue }
                localOwnerID = String(localEventID)
            default:
                continue
            }
            let cutState = Self.stringValue(child.fields["cutState"]) ?? ""
            let isCutOrDeleted = cutState == "cut" || cutState == "deleted"
            let recordingID = Self.uuidStringValue(child.fields["recordingID"])
            let channel = Self.stringValue(child.fields["channel"]) ?? ""
            let startUS = isCutOrDeleted ? nil : Self.intValue(child.fields["startUS"])
            let wordCount = Int(Self.intValue(child.fields["wordCount"]) ?? 0)
            let ambiguous = Self.boolValue(child.fields["ambiguous"]) ?? false
            let atWord = Self.boolValue(child.fields["atWord"]) ?? false
            try db.execute(sql: """
                INSERT OR REPLACE INTO promiseQuoteSources(
                    ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    ownerKind, localOwnerID, recordingID, channel, startUS, wordCount,
                    ambiguous ? 1 : 0, atWord ? 1 : 0
                ])

            if isCutOrDeleted {
                let cutPiece = Self.stringValue(child.fields["cutPiece"]) ?? ""
                let cutRecordingID = Self.stringValue(child.fields["cutRecordingID"]) ?? (recordingID ?? "")
                let cutOriginStartUS = Self.intValue(child.fields["cutOriginStartUS"]) ?? 0
                let cutSourceTitle = Self.stringValue(child.fields["cutSourceTitle"]) ?? ""
                let cutRestoreUntil = cutState == "cut" ? Self.doubleValue(child.fields["cutRestoreUntil"]) : nil
                let cutDeletedAt = cutState == "deleted" ? Self.nonEmptyStringValue(child.fields["cutDeletedAt"]) : nil
                // Preserve local hidden cut text ONLY if this Mac already holds the same still-cut piece;
                // never resurrect or keep quote text once `cutState == "deleted"`.
                let localKey = "\(ownerKind):\(localOwnerID)"
                let preserved = cutState == "cut"
                    ? existingLocalCuts[localKey].flatMap { $0.state == "cut" && $0.piece == cutPiece ? $0 : nil }
                    : nil
                try db.execute(sql: """
                    INSERT OR REPLACE INTO recordingCutQuotes(
                        ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                        quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        ownerKind, localOwnerID, record.id, cutPiece, cutRecordingID, channel, cutOriginStartUS,
                        preserved?.quote ?? "", preserved?.quoteAt, atWord ? 1 : 0, preserved?.quoteSpeaker ?? "",
                        cutSourceTitle, cutState, cutRestoreUntil, cutDeletedAt
                    ])
            }
        }
    }

    /// Ensures a deleted or closed-stage promise status never retains `isDefault == true` (AC9).
    private static func enforceValidPromiseStatusDefault(
        in record: inout ItemRecord,
        writer: String,
        nowMicros: Int64
    ) -> Bool {
        let isDeleted = Self.nonEmptyStringValue(record.content.fields["deletedAt"]) != nil
        let isClosed = Self.nonEmptyStringValue(record.content.fields["stage"])
            .flatMap(PromiseStage.init(rawValue:))?.isClosed ?? false
        guard isDeleted || isClosed,
              let existing = record.content.fields["isDefault"],
              existing.value == .bool(true) else {
            return false
        }
        let priorMicros: Int64
        switch existing.stamp {
        case .edited(let t, _): priorMicros = t
        case .preSync(_, let t?, _): priorMicros = t
        default: priorMicros = 0
        }
        record.content.fields["isDefault"] = ItemField(
            value: .bool(false),
            stamp: .edited(updatedAt: max(nowMicros, priorMicros + 1), writer: writer)
        )
        return true
    }

    /// Enforces the invariant that `promiseStatuses` always has exactly one live open default
    /// status across all concurrent default switches and deletions, deterministically on every Mac (AC9).
    /// Evaluates every live open status's authoritative synced/local `isDefault` state (including
    /// previously demoted candidates whose accepted snapshot still has `isDefault == true`) so
    /// deleting a higher-ranked winner converges to the exact same default in every delivery order.
    private func enforceSingleDefaultPromiseStatus(in db: Database) throws {
        // 1. Deleted or closed-stage statuses can never be default.
        try db.execute(
            sql: """
                UPDATE promiseStatuses SET isDefault = 0
                WHERE isDefault <> 0 AND (deletedAt IS NOT NULL OR stage IN ('completed', 'canceled'))
                """
        )

        let allRows = try Row.fetchAll(db, sql: "SELECT id, stage, position, isDefault, deletedAt FROM promiseStatuses")
        struct StatusCandidate {
            let id: String
            let stage: PromiseStage
            let position: Int
            let isDefault: Bool
            let isDeleted: Bool
        }
        let all: [StatusCandidate] = allRows.compactMap { row in
            guard let stage = PromiseStage(rawValue: row["stage"]) else { return nil }
            return StatusCandidate(
                id: row["id"],
                stage: stage,
                position: row["position"],
                isDefault: (row["isDefault"] as Int) != 0,
                isDeleted: (row["deletedAt"] as String?) != nil
            )
        }

        let liveOpen = all.filter { !$0.isDeleted && !$0.stage.isClosed }

        func fallbackOrder(_ lhs: StatusCandidate, _ rhs: StatusCandidate) -> Bool {
            if lhs.id == PromiseStatus.todo.id && rhs.id != PromiseStatus.todo.id { return true }
            if rhs.id == PromiseStatus.todo.id && lhs.id != PromiseStatus.todo.id { return false }
            func stageRank(_ stage: PromiseStage) -> Int {
                switch stage {
                case .unstarted: return 0
                case .backlog: return 1
                case .started: return 2
                case .triage: return 3
                case .completed: return 4
                case .canceled: return 5
                }
            }
            let lr = stageRank(lhs.stage), rr = stageRank(rhs.stage)
            if lr != rr { return lr < rr }
            if lhs.position != rhs.position { return lhs.position < rhs.position }
            return lhs.id < rhs.id
        }

        // Extreme fallback: if every open status was concurrently deleted, revive one deterministically.
        guard !liveOpen.isEmpty else {
            if let revive = all.filter({ !$0.stage.isClosed }).sorted(by: fallbackOrder).first {
                try db.execute(
                    sql: "UPDATE promiseStatuses SET deletedAt = NULL, isDefault = 1 WHERE id = ?",
                    arguments: [revive.id]
                )
            }
            return
        }

        struct RankedDefault {
            let id: String
            let field: ItemField
        }
        var statesByID: [String: SyncItemState] = [:]
        var genuineCandidates: [RankedDefault] = []
        for candidate in liveOpen {
            let syncState = try Self.fetchState(kind: ItemSyncKind.promiseStatus, id: candidate.id, in: db)
            if let syncState { statesByID[candidate.id] = syncState }
            let pendingField = syncState?.baseline?.pendingUpload?.snapshot.content.fields["isDefault"]
            let effectiveField: ItemField?
            if let localStamp = syncState?.fieldStamps["isDefault"] {
                let localField = ItemField(
                    value: .bool(candidate.isDefault),
                    stamp: Self.bindWriter(localStamp, writer: writer)
                )
                if let pendingField, Self.stampStrictlyPrecedes(localField.stamp, pendingField.stamp) {
                    effectiveField = pendingField
                } else {
                    effectiveField = localField
                }
            } else if let pendingField {
                effectiveField = pendingField
            } else if let accepted = syncState?.baseline?.accepted {
                effectiveField = accepted.content.fields["isDefault"]
            } else if candidate.isDefault {
                let isFactoryDefault = Self.factoryPromiseStatusesByID[candidate.id]?.isDefault == true
                effectiveField = ItemField(
                    value: .bool(true),
                    stamp: .preSync(
                        source: isFactoryDefault ? .automaticOrFactory : .owner,
                        updatedAt: nil,
                        writer: ""
                    )
                )
            } else {
                effectiveField = nil
            }
            if let effectiveField, effectiveField.value == .bool(true) {
                genuineCandidates.append(RankedDefault(id: candidate.id, field: effectiveField))
            }
        }

        let winnerID: String?
        if let best = genuineCandidates.max(by: { lhs, rhs in
            if lhs.field != rhs.field {
                return ItemSyncMerge.fieldPrecedes(lhs.field, rhs.field)
            }
            return lhs.id > rhs.id
        }) {
            winnerID = best.id
        } else {
            winnerID = liveOpen.sorted(by: fallbackOrder).first?.id
        }

        guard let winnerID else { return }
        for candidate in liveOpen {
            if candidate.id == winnerID && !candidate.isDefault {
                try db.execute(sql: "UPDATE promiseStatuses SET isDefault = 1 WHERE id = ?", arguments: [candidate.id])
            } else if candidate.id != winnerID && candidate.isDefault {
                try db.execute(sql: "UPDATE promiseStatuses SET isDefault = 0 WHERE id = ?", arguments: [candidate.id])
                if var demotedState = statesByID[candidate.id],
                   demotedState.fieldStamps["isDefault"] != nil {
                    demotedState.fieldStamps.removeValue(forKey: "isDefault")
                    try Self.saveState(demotedState, in: db)
                }
            }
        }
    }

    private static func stampStrictlyPrecedes(_ lhs: ItemFieldStamp, _ rhs: ItemFieldStamp) -> Bool {
        switch (lhs, rhs) {
        case (.preSync, .edited):
            return true
        case (.edited, .preSync):
            return false
        case (.edited(let lTime, let lWriter), .edited(let rTime, let rWriter)):
            if lTime != rTime { return lTime < rTime }
            return lWriter.utf8.lexicographicallyPrecedes(rWriter.utf8)
        case (.preSync(let lSource, let lTime, let lWriter), .preSync(let rSource, let rTime, let rWriter)):
            if lSource != rSource { return lSource < rSource }
            switch (lTime, rTime) {
            case (.none, .some): return true
            case (.some, .none): return false
            case (.some(let lt), .some(let rt)) where lt != rt: return lt < rt
            default: break
            }
            return lWriter.utf8.lexicographicallyPrecedes(rWriter.utf8)
        }
    }

    private static func canStorePromiseCommentLocally(_ row: ItemChildRow) -> Bool {
        guard UUID(uuidString: row.id) != nil,
              let authorRaw = Self.nonEmptyStringValue(row.fields["author"]),
              PromiseCommentAuthor(rawValue: authorRaw) != nil,
              Self.nonEmptyStringValue(row.fields["body"]) != nil else {
            return false
        }
        return true
    }

    private static func canStorePromiseEventLocally(_ row: ItemChildRow) -> Bool {
        guard !row.id.isEmpty,
              let kindRaw = Self.nonEmptyStringValue(row.fields["kind"]),
              PromiseEventKind(rawValue: kindRaw) != nil else {
            return false
        }
        return true
    }

    /// Promotes any comment reply whose parent comment was concurrently deleted to a top-level
    /// comment so replies are never orphaned or hidden from `PromiseCommentThread.threads` or `get_promise`.
    private static func promoteOrphanedCommentReplies(
        in record: inout ItemRecord,
        writer: String,
        nowMicros: Int64
    ) -> Bool {
        guard var col = record.content.children["comments"] else { return false }
        let rootIDs = Set(col.rows.compactMap { id, row -> String? in
            Self.uuidStringValue(row.fields["parentID"]) == nil ? id : nil
        })
        var changed = false
        for (id, var row) in col.rows {
            guard let parentID = Self.uuidStringValue(row.fields["parentID"]),
                  !rootIDs.contains(parentID) else { continue }
            let priorMicros: Int64
            switch row.fields["parentID"]?.stamp {
            case .edited(let t, _): priorMicros = t
            case .preSync(_, let t?, _): priorMicros = t
            default: priorMicros = 0
            }
            let promoteAt = max(nowMicros, priorMicros + 1)
            row.fields["parentID"] = ItemField(value: .null, stamp: .edited(updatedAt: promoteAt, writer: writer))
            col.rows[id] = row
            changed = true
        }
        if changed {
            record.content.children["comments"] = col
        }
        return changed
    }

    /// Ensures permanent quote erasure (`cutState == "deleted"`) always dominates active/cut states
    /// across pre-migration and post-migration edits, and clears active quote source pointers plus
    /// visible quote fields whenever a merged quote is `"cut"` or `"deleted"`.
    private static func enforceCutOrDeletedQuotes(
        in record: inout ItemRecord,
        local: ItemRecord?,
        server: ItemRecord,
        writer: String,
        nowMicros: Int64
    ) -> Bool {
        func bumpStamp(_ prior: ItemFieldStamp?) -> ItemFieldStamp {
            let prev: Int64
            switch prior {
            case .edited(let t, _): prev = t
            case .preSync(_, let t?, _): prev = t
            default: prev = 0
            }
            return .edited(updatedAt: max(nowMicros, prev + 1), writer: writer)
        }

        var changed = false

        // 1. Permanent erasure (`cutState == "deleted"`) is irreversible: if either side recorded
        //    `deleted` (even pre-migration without `.edited` stamps), promote it over `""` or `"cut"`.
        let localSources = local?.content.children["quoteSources"]?.rows ?? [:]
        let serverSources = server.content.children["quoteSources"]?.rows ?? [:]
        var deletedCandidates: [String: ItemChildRow] = [:]
        for (rowKey, row) in serverSources where Self.stringValue(row.fields["cutState"]) == "deleted" {
            deletedCandidates[rowKey] = row
        }
        for (rowKey, row) in localSources where Self.stringValue(row.fields["cutState"]) == "deleted" {
            if deletedCandidates[rowKey] == nil {
                deletedCandidates[rowKey] = row
            }
        }
        if !deletedCandidates.isEmpty {
            var sourcesCol = record.content.children["quoteSources"] ?? ItemChildCollection(strategy: .byID, rows: [:])
            for (rowKey, deletedRow) in deletedCandidates {
                var mergedRow = sourcesCol.rows[rowKey] ?? deletedRow
                if Self.stringValue(mergedRow.fields["cutState"]) != "deleted" {
                    mergedRow.fields["cutState"] = ItemField(
                        value: .string("deleted"),
                        stamp: bumpStamp(mergedRow.fields["cutState"]?.stamp)
                    )
                    for metaKey in ["ownerKind", "ownerID", "cutPiece", "cutRecordingID", "cutOriginStartUS", "cutSourceTitle", "cutDeletedAt"] {
                        if let metaField = deletedRow.fields[metaKey], metaField.value.isFilled,
                           mergedRow.fields[metaKey]?.value != metaField.value {
                            mergedRow.fields[metaKey] = ItemField(
                                value: metaField.value,
                                stamp: bumpStamp(mergedRow.fields[metaKey]?.stamp)
                            )
                        }
                    }
                    sourcesCol.rows[rowKey] = mergedRow
                    changed = true
                }
            }
            record.content.children["quoteSources"] = sourcesCol
        }

        // 2. Enforce cleared active fields on every `"cut"` or `"deleted"` quote source row and
        //    collect the affected promise / event quote targets.
        guard var sourcesCol = record.content.children["quoteSources"] else { return changed }
        var clearPromise = false
        var clearEvents: Set<String> = []
        var sourcesModified = false
        for (rowKey, var row) in sourcesCol.rows {
            let cutState = Self.stringValue(row.fields["cutState"]) ?? ""
            guard cutState == "cut" || cutState == "deleted",
                  let ownerKind = Self.nonEmptyStringValue(row.fields["ownerKind"]),
                  let stableOwnerID = Self.nonEmptyStringValue(row.fields["ownerID"]) else { continue }
            var rowModified = false
            let sourceClears: [(String, ItemSyncValue)] = cutState == "deleted"
                ? [
                    ("recordingID", .null),
                    ("channel", .string("")),
                    ("startUS", .null),
                    ("wordCount", .int(0)),
                    ("ambiguous", .bool(false)),
                    ("cutRestoreUntil", .null)
                ]
                : [("startUS", .null)]
            for (key, replacement) in sourceClears {
                if let existing = row.fields[key], existing.value != replacement {
                    row.fields[key] = ItemField(value: replacement, stamp: bumpStamp(existing.stamp))
                    rowModified = true
                }
            }
            if rowModified {
                sourcesCol.rows[rowKey] = row
                sourcesModified = true
                changed = true
            }
            if ownerKind == "promise" && stableOwnerID == record.id {
                clearPromise = true
            } else if ownerKind == "event" {
                clearEvents.insert(stableOwnerID)
            }
        }
        if sourcesModified {
            record.content.children["quoteSources"] = sourcesCol
        }
        guard clearPromise || !clearEvents.isEmpty else { return changed }

        if clearPromise {
            for (key, replacement) in [
                ("quote", ItemSyncValue.string("")),
                ("quoteAt", ItemSyncValue.null),
                ("quoteSpeaker", ItemSyncValue.string(""))
            ] {
                if let existing = record.content.fields[key], existing.value != replacement {
                    record.content.fields[key] = ItemField(value: replacement, stamp: bumpStamp(existing.stamp))
                    changed = true
                }
            }
        }
        if var eventsCol = record.content.children["events"] {
            for (eventID, var row) in eventsCol.rows {
                let isCreated = Self.stringValue(row.fields["kind"]) == PromiseEventKind.created.rawValue
                guard (clearPromise && isCreated) || clearEvents.contains(eventID) else { continue }
                for (key, replacement) in [
                    ("quote", ItemSyncValue.string("")),
                    ("quoteAt", ItemSyncValue.null),
                    ("quoteSpeaker", ItemSyncValue.string(""))
                ] {
                    if let existing = row.fields[key], existing.value != replacement {
                        row.fields[key] = ItemField(value: replacement, stamp: bumpStamp(existing.stamp))
                        changed = true
                    }
                }
                eventsCol.rows[eventID] = row
            }
            record.content.children["events"] = eventsCol
        }
        return changed
    }

    private static func deletedQuoteTargets(in record: ItemRecord) -> (scrubPromise: Bool, eventIDs: Set<String>) {
        guard let sources = record.content.children["quoteSources"]?.rows else { return (false, []) }
        var scrubPromise = false
        var eventIDs: Set<String> = []
        for row in sources.values {
            guard Self.stringValue(row.fields["cutState"]) == "deleted",
                  let ownerKind = Self.nonEmptyStringValue(row.fields["ownerKind"]),
                  let stableOwnerID = Self.nonEmptyStringValue(row.fields["ownerID"]) else { continue }
            if ownerKind == "promise" && stableOwnerID == record.id {
                scrubPromise = true
            } else if ownerKind == "event" {
                eventIDs.insert(stableOwnerID)
            }
        }
        return (scrubPromise, eventIDs)
    }

    /// Scrubs newly-cut quote text out of an unconfirmed `pendingUpload.snapshot` in place while
    /// preserving its `(revision, writer)` identity and pre-cut non-quote content so a lost
    /// confirmation never drops the cut or subsequent local edits (comments, field edits).
    static func scrubPendingUploadForCutQuote(
        promiseID: String,
        ownerKind: String,
        ownerID: String,
        in db: Database
    ) throws {
        guard try db.tableExists("syncItems"),
              let row = try Row.fetchOne(
                  db,
                  sql: "SELECT pendingUpload FROM syncItems WHERE kind = ? AND id = ?",
                  arguments: [ItemSyncKind.promise, promiseID]
              ),
              let pendingRaw: String = row["pendingUpload"],
              var pending = try? JSONDecoder().decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8))
        else { return }

        var scrubPromiseQuoteFor: Set<String> = []
        var scrubEventsByPromise: [String: Set<String>] = [:]
        if ownerKind == "promise" {
            scrubPromiseQuoteFor.insert(promiseID)
        } else if ownerKind == "event", let localID = Int64(ownerID),
                  let eventID = try String.fetchOne(db, sql: "SELECT eventID FROM promiseEvents WHERE id = ?", arguments: [localID]),
                  !eventID.isEmpty {
            scrubEventsByPromise[promiseID] = [eventID]
        } else {
            return
        }

        if Self.scrubPromiseContent(
            &pending.snapshot.content,
            promiseID: promiseID,
            scrubPromiseQuoteFor: scrubPromiseQuoteFor,
            scrubEventsByPromise: scrubEventsByPromise
        ) {
            let encoded = try AppDatabase.encodeSyncJSON(pending)
            try db.execute(
                sql: "UPDATE syncItems SET pendingUpload = ?, dirty = 1 WHERE kind = ? AND id = ?",
                arguments: [encoded, ItemSyncKind.promise, promiseID]
            )
        }
    }

    private static func scrubPromiseContent(
        _ content: inout ItemContent,
        promiseID: String,
        scrubPromiseQuoteFor: Set<String>,
        scrubEventsByPromise: [String: Set<String>]
    ) -> Bool {
        var changed = false
        let scrubPromise = scrubPromiseQuoteFor.contains(promiseID)
        let eventTargets = scrubEventsByPromise[promiseID] ?? []
        let scrubAllEvents = eventTargets.contains("*")

        if scrubPromise {
            for (key, replacement) in [
                ("quote", ItemSyncValue.string("")),
                ("quoteAt", ItemSyncValue.null),
                ("quoteSpeaker", ItemSyncValue.string(""))
            ] {
                if var field = content.fields[key], field.value != replacement {
                    field.value = replacement
                    content.fields[key] = field
                    changed = true
                }
            }
        }

        if var eventsCol = content.children["events"] {
            for (eventID, var row) in eventsCol.rows {
                let isCreated = Self.stringValue(row.fields["kind"]) == PromiseEventKind.created.rawValue
                let shouldScrub = (scrubPromise && isCreated) || scrubAllEvents || eventTargets.contains(eventID)
                guard shouldScrub else { continue }
                for (key, replacement) in [
                    ("quote", ItemSyncValue.string("")),
                    ("quoteAt", ItemSyncValue.null),
                    ("quoteSpeaker", ItemSyncValue.string(""))
                ] {
                    if var field = row.fields[key], field.value != replacement {
                        field.value = replacement
                        row.fields[key] = field
                        changed = true
                    }
                }
                eventsCol.rows[eventID] = row
            }
            content.children["events"] = eventsCol
        }

        if var sourcesCol = content.children["quoteSources"] {
            let promiseKey = Self.quoteSourceRowKey(ownerKind: "promise", stableOwnerID: promiseID)
            for (rowKey, var row) in sourcesCol.rows {
                let matchesPromise = scrubPromise && rowKey == promiseKey
                let matchesEvent: Bool
                if rowKey.hasPrefix("event:") {
                    let eid = String(rowKey.dropFirst("event:".count))
                    matchesEvent = scrubAllEvents || eventTargets.contains(eid)
                } else {
                    matchesEvent = false
                }
                guard matchesPromise || matchesEvent else { continue }
                for (key, replacement) in [
                    ("recordingID", ItemSyncValue.null),
                    ("channel", ItemSyncValue.string("")),
                    ("startUS", ItemSyncValue.null),
                    ("wordCount", ItemSyncValue.int(0)),
                    ("ambiguous", ItemSyncValue.bool(false)),
                    ("cutRestoreUntil", ItemSyncValue.null)
                ] {
                    if var field = row.fields[key], field.value != replacement {
                        field.value = replacement
                        row.fields[key] = field
                        changed = true
                    }
                }
                sourcesCol.rows[rowKey] = row
            }
            content.children["quoteSources"] = sourcesCol
        }
        return changed
    }

    /// Permanently scrubs erased quote texts from `syncItems` (`acceptedSnapshot`, `lastLiveContent`,
    /// `pendingUpload`) in place, preserving `pendingUpload.version` identity so lost confirmations
    /// never conflate two distinct upload contents.
    static func scrubErasedPromiseQuotes(
        affectedPromises: Set<String>,
        scrubPromiseQuoteFor: Set<String>,
        scrubEventsByPromise: [String: Set<String>],
        in db: Database
    ) throws {
        guard !affectedPromises.isEmpty else { return }
        let decoder = JSONDecoder()

        for promiseID in affectedPromises.sorted() {
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT acceptedSnapshot, lastLiveContent, pendingUpload, dirty FROM syncItems WHERE kind = ? AND id = ?",
                arguments: [ItemSyncKind.promise, promiseID]
            ) else { continue }

            var acceptedRaw: String? = row["acceptedSnapshot"]
            var lastLiveRaw: String? = row["lastLiveContent"]
            var pendingRaw: String? = row["pendingUpload"]
            var dirty: Int = row["dirty"]
            var modified = false

            if let raw = acceptedRaw,
               var record = try? decoder.decode(ItemRecord.self, from: Data(raw.utf8)),
               Self.scrubPromiseContent(
                   &record.content,
                   promiseID: promiseID,
                   scrubPromiseQuoteFor: scrubPromiseQuoteFor,
                   scrubEventsByPromise: scrubEventsByPromise
               ) {
                acceptedRaw = try AppDatabase.encodeSyncJSON(record)
                modified = true
            }
            if let raw = lastLiveRaw,
               var content = try? decoder.decode(ItemContent.self, from: Data(raw.utf8)),
               Self.scrubPromiseContent(
                   &content,
                   promiseID: promiseID,
                   scrubPromiseQuoteFor: scrubPromiseQuoteFor,
                   scrubEventsByPromise: scrubEventsByPromise
               ) {
                lastLiveRaw = try AppDatabase.encodeSyncJSON(content)
                modified = true
            }
            if let raw = pendingRaw,
               var pending = try? decoder.decode(ItemPendingUpload.self, from: Data(raw.utf8)),
               Self.scrubPromiseContent(
                   &pending.snapshot.content,
                   promiseID: promiseID,
                   scrubPromiseQuoteFor: scrubPromiseQuoteFor,
                   scrubEventsByPromise: scrubEventsByPromise
               ) {
                // Keep `pending.version` intact so a lost-response upload cannot reuse `(revision, writer)`,
                // while ensuring zero erased quote bytes remain in SQLite or get re-uploaded.
                pendingRaw = try AppDatabase.encodeSyncJSON(pending)
                dirty = 1
                modified = true
            }
            if modified {
                try db.execute(sql: """
                    UPDATE syncItems
                    SET acceptedSnapshot = ?, lastLiveContent = ?, pendingUpload = ?, dirty = ?
                    WHERE kind = ? AND id = ?
                    """, arguments: [acceptedRaw, lastLiveRaw, pendingRaw, dirty, ItemSyncKind.promise, promiseID])
            }
        }
    }

    // MARK: - Helpers

    private static func isEmptyOwnerPerson(
        role: String,
        about: String,
        labelID: String?,
        companyManual: Bool,
        hasPhoto: Bool,
        spaceID: String?
    ) -> Bool {
        AppDatabase.isEmptyOwnerPerson(
            labelID: labelID,
            role: role,
            companyManual: companyManual,
            about: about,
            hasPhoto: hasPhoto,
            hasExplicitSpace: spaceID != nil
        )
    }

    private static func eraseEmptyOwnerPersonRow(id: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM meetingPeople WHERE personID = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM personPhotos WHERE personID = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM personSpaces WHERE personID = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM people WHERE id = ?", arguments: [id])
        try db.execute(sql: "UPDATE promises SET personID = NULL WHERE personID = ?", arguments: [id])
        try Self.saveDeferredManualCompanyID(nil, for: id, in: db)
        try db.execute(
            sql: "UPDATE syncItems SET dirty = 0, dirtyAt = '', pendingUpload = NULL, fieldStamps = '{}' WHERE kind = ? AND id = ?",
            arguments: [ItemSyncKind.person, id]
        )
    }

    private static func preservedUnknownContent(
        from accepted: ItemContent?,
        knownFields: Set<String>,
        knownTexts: Set<String>,
        knownChildren: Set<String>
    ) -> ItemContent {
        guard let accepted else { return .empty }
        return ItemContent(
            fields: accepted.fields.filter { !knownFields.contains($0.key) },
            texts: accepted.texts.filter { !knownTexts.contains($0.key) },
            children: accepted.children.filter { !knownChildren.contains($0.key) }
        )
    }

    private static func resolvedField(
        key: String,
        value: ItemSyncValue,
        accepted: ItemRecord?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        matchesAccepted: ((ItemSyncValue, ItemSyncValue) -> Bool)? = nil,
        isOmittedDefault: ((ItemSyncValue) -> Bool)? = nil,
        fallback: () -> ItemFieldStamp
    ) -> ItemField? {
        resolvedOptionalField(
            stampKey: key,
            fieldName: key,
            value: value,
            acceptedFields: accepted?.content.fields,
            hasAcceptedContainer: accepted != nil,
            fieldStamps: fieldStamps,
            writer: writer,
            matchesAccepted: matchesAccepted,
            isOmittedDefault: isOmittedDefault,
            fallback: fallback
        )
    }

    private static func isUntouchedDefaultWhenOmitted(key: String, value: ItemSyncValue) -> Bool {
        if key == "createdAt" { return true }
        switch value {
        case .null: return true
        case .string(let s): return s.isEmpty
        case .bool(let b): return !b
        case .int(let i):
            return i == 0 && (key == "position" || key == "wordCount" || key == "cutOriginStartUS")
        case .double, .blob: return false
        }
    }

    private static func normalizedEmailMatches(_ accepted: ItemSyncValue, _ local: ItemSyncValue) -> Bool {
        guard case .string(let a) = accepted, case .string(let l) = local else { return accepted == local }
        return PersonEmail.normalize(a) == PersonEmail.normalize(l)
    }

    private static func normalizedDomainMatches(_ accepted: ItemSyncValue, _ local: ItemSyncValue) -> Bool {
        guard case .string(let a) = accepted, case .string(let l) = local else { return accepted == local }
        return CompanyDomain.normalize(a) == CompanyDomain.normalize(l)
    }

    private static func normalizedUUIDMatches(_ accepted: ItemSyncValue, _ local: ItemSyncValue) -> Bool {
        guard case .string(let a) = accepted, case .string(let l) = local else { return accepted == local }
        return UUID(uuidString: a)?.uuidString == UUID(uuidString: l)?.uuidString
    }

    private static func resolvedOptionalField(
        stampKey: String,
        fieldName: String,
        value: ItemSyncValue,
        acceptedFields: [String: ItemField]?,
        hasAcceptedContainer: Bool,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        matchesAccepted: ((ItemSyncValue, ItemSyncValue) -> Bool)? = nil,
        isOmittedDefault: ((ItemSyncValue) -> Bool)? = nil,
        fallback: () -> ItemFieldStamp
    ) -> ItemField? {
        if let localStamp = fieldStamps[stampKey] {
            return ItemField(value: value, stamp: Self.bindWriter(localStamp, writer: writer))
        }
        if let acceptedField = acceptedFields?[fieldName] {
            if acceptedField.value == value || (matchesAccepted?(acceptedField.value, value) == true) {
                return acceptedField
            }
        } else if hasAcceptedContainer,
                  (isOmittedDefault?(value) ?? Self.isUntouchedDefaultWhenOmitted(key: fieldName, value: value)) {
            return nil
        }
        return ItemField(value: value, stamp: fallback())
    }

    private static func resolvedOptionalChildField(
        stampKey: String,
        fieldName: String,
        value: ItemSyncValue,
        acceptedRow: ItemChildRow?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        matchesAccepted: ((ItemSyncValue, ItemSyncValue) -> Bool)? = nil,
        isOmittedDefault: ((ItemSyncValue) -> Bool)? = nil,
        fallback: () -> ItemFieldStamp
    ) -> ItemField? {
        resolvedOptionalField(
            stampKey: stampKey,
            fieldName: fieldName,
            value: value,
            acceptedFields: acceptedRow?.fields,
            hasAcceptedContainer: acceptedRow != nil,
            fieldStamps: fieldStamps,
            writer: writer,
            matchesAccepted: matchesAccepted,
            isOmittedDefault: isOmittedDefault,
            fallback: fallback
        )
    }

    static func childStampKey(_ collection: String, rowID: String, field: String) -> String {
        "\(collection)/\(rowID)/\(field)"
    }

    static func childStampPrefix(_ collection: String, rowID: String) -> String {
        "\(collection)/\(rowID)/"
    }

    private static func bindWriter(_ stamp: ItemFieldStamp, writer: String) -> ItemFieldStamp {
        switch stamp {
        case .edited(let updatedAt, let existing):
            return .edited(updatedAt: updatedAt, writer: existing.isEmpty ? writer : existing)
        case .preSync:
            return stamp
        }
    }

    /// Retains only pre-existing local edit stamps whose fields still exist in `local` and
    /// differ from `accepted`, never injecting synthetic fallback `.preSync` stamps.
    private static func prunedFieldStamps(
        _ existing: [String: ItemFieldStamp],
        local: ItemContent,
        accepted: ItemContent?
    ) -> [String: ItemFieldStamp] {
        guard !existing.isEmpty else { return [:] }
        let differing = differingFieldStamps(local: local, accepted: accepted)
        return existing.filter { differing[$0.key] != nil }
    }

    /// Extracts stamps for scalar and child fields whose current value/stamp differs from `accepted`.
    private static func differingFieldStamps(
        local: ItemContent,
        accepted: ItemContent?
    ) -> [String: ItemFieldStamp] {
        var result: [String: ItemFieldStamp] = [:]
        for (key, field) in local.fields where accepted?.fields[key] != field {
            result[key] = field.stamp
        }
        for (colName, col) in local.children {
            let acceptedRows = accepted?.children[colName]?.rows ?? [:]
            for (rowID, row) in col.rows {
                let acceptedRow = acceptedRows[rowID]
                for (fieldName, field) in row.fields where acceptedRow?.fields[fieldName] != field {
                    result[childStampKey(colName, rowID: rowID, field: fieldName)] = field.stamp
                }
            }
        }
        return result
    }

    private static func resolvedUpdatedAt(from content: ItemContent, fallback: String) -> String {
        var maxMicros: Int64?
        func consider(_ stamp: ItemFieldStamp) {
            let candidate: Int64?
            switch stamp {
            case .edited(let t, _): candidate = t
            case .preSync(_, let t, _): candidate = t
            }
            if let candidate {
                maxMicros = maxMicros.map { max($0, candidate) } ?? candidate
            }
        }
        for field in content.fields.values { consider(field.stamp) }
        for col in content.children.values {
            for row in col.rows.values {
                for field in row.fields.values { consider(field.stamp) }
            }
        }
        return maxMicros.map(AppDatabase.syncTimestamp(microseconds:)) ?? fallback
    }

    private static func fieldTimestamp(_ field: ItemField?) -> String? {
        guard let field else { return nil }
        switch field.stamp {
        case .edited(let t, _): return AppDatabase.syncTimestamp(microseconds: t)
        case .preSync(_, let t?, _): return AppDatabase.syncTimestamp(microseconds: t)
        case .preSync(_, .none, _): return nil
        }
    }

    private static func stringValue(_ field: ItemField?) -> String? {
        guard let field, case .string(let s) = field.value else { return nil }
        return s
    }

    private static func nonEmptyStringValue(_ field: ItemField?) -> String? {
        guard let s = stringValue(field), !s.isEmpty else { return nil }
        return s
    }

    private static func uuidStringValue(_ field: ItemField?) -> String? {
        guard let s = nonEmptyStringValue(field), let uuid = UUID(uuidString: s) else { return nil }
        return uuid.uuidString
    }

    private static func boolValue(_ field: ItemField?) -> Bool? {
        guard let field, case .bool(let b) = field.value else { return nil }
        return b
    }

    private static func intValue(_ field: ItemField?) -> Int64? {
        guard let field, case .int(let i) = field.value else { return nil }
        return i
    }

    private static func doubleValue(_ field: ItemField?) -> Double? {
        guard let field, case .double(let d) = field.value else { return nil }
        return d
    }

    private struct CompanyDomainEntry {
        let domain: String
        let position: Int64
    }

    private struct SpaceResourceEntry {
        let id: String
        let url: String
        let urlKey: String
        let title: String
        let position: Int
    }

    private struct PromiseLinkEntry {
        let id: String
        let url: String
        let urlKey: String
        let title: String
        let createdAt: String
    }

    private struct PromiseCommentEntry {
        let id: String
        let parentID: String?
        let author: String
        let agentName: String
        let body: String
        let createdAt: String
        let updatedAt: String
    }

    private struct PromiseEventEntry {
        let eventID: String
        let kind: String
        let agent: String
        let field: String
        let oldValue: String
        let newValue: String
        let cardID: String?
        let quote: String
        let quoteAt: Int?
        let quoteSpeaker: String
        let url: String
        let note: String
        let seq: Int
        let createdAt: String
    }

    private static func blobValue(_ field: ItemField?) -> Data? {
        guard let field, case .blob(let data) = field.value else { return nil }
        return data
    }
}
