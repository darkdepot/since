import Foundation
import GRDB

/// Syncable item kinds implemented in `syncItems` (U1, U2, U4, U12).
public enum ItemSyncKind {
    public static let namingKey = "namingKey"
    public static let person = "person"
    public static let company = "company"
    public static let label = "label"
    public static let space = "space"
    public static let ownerEmails = "ownerEmails"

    /// Canonical singleton ID for the per-account `ownerEmails` union item (U12).
    public static let ownerEmailsID = "owner"

    /// Kinds this store can assemble from and apply to local domain tables.
    public static let supportedKinds: Set<String> = [person, company, label, space, ownerEmails]

    /// Deterministic ordering when processing dirty batches so referenced items
    /// (`ownerEmails`, `label`, `company`, `space`) travel ahead of `person`.
    static func sortRank(_ kind: String) -> Int {
        switch kind {
        case ownerEmails: return 0
        case label: return 1
        case company: return 2
        case space: return 3
        case person: return 4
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
public struct SyncItemState: Codable, Equatable, Sendable {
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

    /// Records the active iCloud account hash for `syncItems` dirty tracking (U13).
    /// Pass `nil` on sign-out. Never deletes or modifies local data or existing `syncItems` baselines.
    public func setActiveItemSyncAccount(_ accountHash: String?) throws {
        if let accountHash, !accountHash.isEmpty {
            try setSyncStateValue(Data(accountHash.utf8), forKey: Self.syncItemsAccountKey)
        } else {
            try setSyncStateValue(nil, forKey: Self.syncItemsAccountKey)
        }
    }

    /// Runs an automatic/background write (calendar reconcile, auto company linking, or incoming
    /// `Meeting` import) without letting SQLite triggers rebind a `syncItems` row that belongs to
    /// another iCloud account (R8, U13, AC4). For items already owned by the active account (or
    /// brand-new/unbound items), triggers fire normally.
    static func withAutomaticSyncItemWritePreservingForeignAccount(
        kind: String,
        id: String,
        in db: Database,
        _ body: () throws -> Void
    ) throws {
        let activeAccount: String = (try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [syncItemsAccountKey]
        )).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let existingAccount = try String.fetchOne(
            db,
            sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?",
            arguments: [kind, id]
        )
        let isForeign = !activeAccount.isEmpty
            && existingAccount != nil
            && !existingAccount!.isEmpty
            && existingAccount != activeAccount
        guard isForeign else {
            try body()
            return
        }
        let alreadySuppressing = (try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)",
            arguments: [syncItemsApplyingKey]
        )) ?? false
        if !alreadySuppressing {
            try db.execute(
                sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                arguments: [syncItemsApplyingKey, Data([1])]
            )
        }
        defer {
            if !alreadySuppressing {
                try? db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [syncItemsApplyingKey]
                )
            }
        }
        try body()
    }

    /// Binds any unbound (`accountHash == ''`) rows in `syncItems` to `previousAccountHash`
    /// right before switching to a different iCloud account so pre-switch edits never leak
    /// into the new account automatically (R8, U13). Never touches local domain tables.
    public func bindUnboundSyncItems(to previousAccountHash: String) throws {
        guard !previousAccountHash.isEmpty else { return }
        try writer.write { db in
            try db.execute(
                sql: "UPDATE syncItems SET accountHash = ? WHERE accountHash = ''",
                arguments: [previousAccountHash]
            )
        }
    }

    private struct StashedSyncItem: Codable {
        var state: SyncItemState
        var localSnapshot: ItemRecord?
    }

    struct FrozenLocalItem: Codable {
        var snapshot: ItemRecord?
        var restoredUpdatedAt: String
    }

    /// Atomically preserves `previousAccountHash`'s per-item `syncItems` baselines/dirty flags
    /// and local snapshots in `syncState` and restores any previously stashed rows belonging to
    /// `newAccountHash` so editing the same local record under another account (A -> B -> A)
    /// never erases Account A's unsent edits, baselines, or ability to receive peer updates,
    /// while never leaking Account B's edits into Account A (R8, U13, AC4).
    public func switchSyncItemsAccount(
        from previousAccountHash: String?,
        to newAccountHash: String,
        writer localWriter: String = ""
    ) throws {
        guard !newAccountHash.isEmpty else { return }
        try writer.write { db in
            if let previous = previousAccountHash, !previous.isEmpty, previous != newAccountHash {
                try Self.stashSyncItems(forAccount: previous, writer: localWriter, in: db)
            }
            let targetKey = Self.syncItemsStashKey(for: newAccountHash)
            guard let rawStash = try Data.fetchOne(
                db,
                sql: "SELECT value FROM syncState WHERE key = ?",
                arguments: [targetKey]
            ),
            let stashed = try? JSONDecoder().decode([String: StashedSyncItem].self, from: rawStash),
            !stashed.isEmpty else {
                return
            }

            // Collect any live rows currently owned by other accounts that will be displaced,
            // and stash them (with their live snapshots) under their own account before restoring
            // `newAccountHash`'s rows.
            var displacedByAccount: [String: [StashedSyncItem]] = [:]
            for entry in stashed.values {
                var stateToRestore = entry.state
                var displacedOtherAccount = false
                if let current = try ItemSyncStore.fetchState(kind: stateToRestore.kind, id: stateToRestore.id, in: db) {
                    if current.accountHash == newAccountHash {
                        // Live row already belongs to the target account and is newer than stash.
                        continue
                    }
                    if !current.accountHash.isEmpty {
                        displacedOtherAccount = true
                        let displacedSnapshot = try Self.captureLocalSnapshot(
                            for: current,
                            writer: localWriter,
                            in: db
                        )
                        displacedByAccount[current.accountHash, default: []].append(
                            StashedSyncItem(state: current, localSnapshot: displacedSnapshot)
                        )
                    }
                }
                if displacedOtherAccount {
                    // Use a unique non-ISO sentinel for `updatedAt` so any subsequent explicit
                    // local edit under `newAccountHash` (which writes an ISO timestamp via SQLite
                    // triggers) deterministically invalidates the frozen snapshot even within the
                    // same clock tick.
                    let sentinel = "restored:\(UUID().uuidString)"
                    stateToRestore.updatedAt = sentinel
                    try ItemSyncStore.saveState(stateToRestore, in: db)
                    try Self.saveFrozenLocal(
                        FrozenLocalItem(snapshot: entry.localSnapshot, restoredUpdatedAt: sentinel),
                        accountHash: newAccountHash,
                        kind: stateToRestore.kind,
                        id: stateToRestore.id,
                        in: db
                    )
                } else {
                    try ItemSyncStore.saveState(stateToRestore, in: db)
                }
            }
            for (otherAccount, entries) in displacedByAccount {
                try Self.mergeIntoSyncItemsStash(entries, forAccount: otherAccount, in: db)
            }
        }
    }

    private static func captureLocalSnapshot(
        for state: SyncItemState,
        writer localWriter: String,
        in db: Database
    ) throws -> ItemRecord? {
        if let frozen = loadFrozenLocal(
            accountHash: state.accountHash,
            kind: state.kind,
            id: state.id,
            stateUpdatedAt: state.updatedAt,
            in: db
        ) {
            return frozen.snapshot
        }
        if state.dirty || state.baseline?.pendingUpload != nil {
            if let pending = state.baseline?.pendingUpload, !state.dirty {
                return pending.snapshot
            }
            if ItemSyncKind.supportedKinds.contains(state.kind) {
                return try ItemSyncStore.buildLocalRecord(
                    kind: state.kind,
                    id: state.id,
                    baseline: state.baseline,
                    fieldStamps: state.fieldStamps,
                    writer: localWriter,
                    in: db
                )
            }
        }
        return state.baseline?.accepted
    }

    private static func stashSyncItems(
        forAccount accountHash: String,
        writer localWriter: String,
        in db: Database
    ) throws {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM syncItems WHERE accountHash = ?",
            arguments: [accountHash]
        )
        let states = rows.map(ItemSyncStore.decodeState(from:))
        guard !states.isEmpty else { return }
        var entries: [StashedSyncItem] = []
        entries.reserveCapacity(states.count)
        for state in states {
            let snapshot = try captureLocalSnapshot(for: state, writer: localWriter, in: db)
            entries.append(StashedSyncItem(state: state, localSnapshot: snapshot))
        }
        try mergeIntoSyncItemsStash(entries, forAccount: accountHash, in: db)
    }

    private static func mergeIntoSyncItemsStash(
        _ entries: [StashedSyncItem],
        forAccount accountHash: String,
        in db: Database
    ) throws {
        guard !accountHash.isEmpty, !entries.isEmpty else { return }
        let key = syncItemsStashKey(for: accountHash)
        var map: [String: StashedSyncItem] = [:]
        if let existingData = try Data.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key]),
           let existing = try? JSONDecoder().decode([String: StashedSyncItem].self, from: existingData) {
            map = existing
        }
        for entry in entries {
            map["\(entry.state.kind)\0\(entry.state.id)"] = entry
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(map)
        try db.execute(
            sql: "INSERT INTO syncState(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [key, encoded]
        )
    }

    private static func syncItemsStashKey(for accountHash: String) -> String {
        "sync_items_stash:\(accountHash)"
    }

    static func frozenLocalKey(accountHash: String, kind: String, id: String) -> String {
        "sync_item_frozen_local:\(accountHash):\(kind):\(id)"
    }

    static func loadFrozenLocal(
        accountHash: String,
        kind: String,
        id: String,
        stateUpdatedAt: String?,
        in db: Database
    ) -> FrozenLocalItem? {
        guard !accountHash.isEmpty, let stateUpdatedAt else { return nil }
        let key = frozenLocalKey(accountHash: accountHash, kind: kind, id: id)
        guard let data = try? Data.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key]),
              let frozen = try? JSONDecoder().decode(FrozenLocalItem.self, from: data) else {
            return nil
        }
        if frozen.restoredUpdatedAt == stateUpdatedAt {
            return frozen
        }
        try? db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
        return nil
    }

    static func saveFrozenLocal(
        _ frozen: FrozenLocalItem,
        accountHash: String,
        kind: String,
        id: String,
        in db: Database
    ) throws {
        guard !accountHash.isEmpty else { return }
        let key = frozenLocalKey(accountHash: accountHash, kind: kind, id: id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(frozen)
        try db.execute(
            sql: "INSERT INTO syncState(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [key, data]
        )
    }

    static func clearFrozenLocal(
        accountHash: String,
        kind: String,
        id: String,
        in db: Database
    ) {
        guard !accountHash.isEmpty else { return }
        let key = frozenLocalKey(accountHash: accountHash, kind: kind, id: id)
        try? db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
    }

    /// Resets `syncItems` server baselines and cached `Item` record archives/naming key for
    /// `accountHash` after an iCloud encrypted data key reset (`CKErrorUserDidResetEncryptedDataKey`),
    /// zone deletion, or rotated naming key from a peer.
    /// Preserves per-field timestamps from `acceptedSnapshot` into `fieldStamps` so untouched fields
    /// keep their true pre-reset timestamps when merging against a peer's recreated-zone upload.
    /// When `markAllDirty` is `false`, only items that already had local changes (`dirty = 1` or
    /// `pendingUpload IS NOT NULL`) remain queued for upload.
    /// When `preserveDeferredItems` is `true`, durably held `sync_deferred_item` rows are preserved
    /// so adopting a rotated key from the deferred queue cannot lose remaining deferred records.
    /// When `newNamingKey` is provided (32 bytes), it is persisted atomically in the same transaction.
    public func requeueSyncItemsAfterKeyReset(
        accountHash: String,
        markAllDirty: Bool = true,
        preserveDeferredItems: Bool = false,
        newNamingKey: Data? = nil,
        now: Date = Date()
    ) throws {
        guard !accountHash.isEmpty else { return }
        let stamp = Self.timestamp(now)
        let supported = ItemSyncKind.supportedKinds.sorted()
        let placeholders = Array(repeating: "?", count: supported.count).joined(separator: ", ")
        try writer.write { db in
            // Carry per-field stamps from each row's acceptedSnapshot into fieldStamps (without
            // overwriting newer local edits already recorded in fieldStamps) before clearing baselines.
            var selectArgs: [any DatabaseValueConvertible] = [accountHash]
            selectArgs.append(contentsOf: supported)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM syncItems
                    WHERE accountHash = ? AND kind IN (\(placeholders))
                    """,
                arguments: StatementArguments(selectArgs)
            )
            for row in rows {
                let state = ItemSyncStore.decodeState(from: row)
                var mergedStamps = state.fieldStamps
                for sourceSnapshot in [state.baseline?.pendingUpload?.snapshot, state.baseline?.accepted] {
                    guard let snapshot = sourceSnapshot else { continue }
                    for (fieldName, field) in snapshot.content.fields where mergedStamps[fieldName] == nil {
                        mergedStamps[fieldName] = field.stamp
                    }
                    for (collection, childCollection) in snapshot.content.children {
                        for (rowID, childRow) in childCollection.rows {
                            for (fieldName, field) in childRow.fields {
                                let key = "\(collection).\(rowID).\(fieldName)"
                                if mergedStamps[key] == nil {
                                    mergedStamps[key] = field.stamp
                                }
                            }
                        }
                    }
                }
                let encodedStamps = (try? Self.encodeSyncJSON(mergedStamps)) ?? "{}"
                let keepDirty = markAllDirty || state.dirty || state.baseline?.pendingUpload != nil
                let dirtyAtValue = keepDirty ? (state.dirtyAt.isEmpty ? stamp : state.dirtyAt) : ""
                try db.execute(
                    sql: """
                        UPDATE syncItems
                        SET serverRevision = 0,
                            serverWriter = '',
                            acceptedSnapshot = NULL,
                            lastLiveContent = NULL,
                            pendingUpload = NULL,
                            dirty = ?,
                            dirtyAt = ?,
                            fieldStamps = ?,
                            updatedAt = ?
                        WHERE kind = ? AND id = ?
                        """,
                    arguments: [keepDirty ? 1 : 0, dirtyAtValue, encodedStamps, stamp, state.kind, state.id]
                )
            }
            var unknownArgs: [any DatabaseValueConvertible] = [stamp, accountHash]
            unknownArgs.append(contentsOf: supported)
            try db.execute(
                sql: """
                    UPDATE syncItems
                    SET serverRevision = 0,
                        serverWriter = '',
                        acceptedSnapshot = NULL,
                        lastLiveContent = NULL,
                        pendingUpload = NULL,
                        dirty = 0,
                        dirtyAt = '',
                        updatedAt = ?
                    WHERE accountHash = ? AND kind NOT IN (\(placeholders))
                    """,
                arguments: StatementArguments(unknownArgs)
            )
            if preserveDeferredItems {
                try db.execute(
                    sql: """
                        DELETE FROM syncState
                        WHERE key = ?
                           OR key = ?
                           OR key = ?
                           OR key LIKE ?
                           OR key LIKE ?
                        """,
                    arguments: [
                        "sync_item_naming_key:\(accountHash)",
                        "sync_item_refetch_queue:\(accountHash)",
                        Self.syncItemsStashKey(for: accountHash),
                        "item_server_record:\(accountHash):%",
                        "sync_item_frozen_local:\(accountHash):%"
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                        DELETE FROM syncState
                        WHERE key = ?
                           OR key = ?
                           OR key = ?
                           OR key LIKE ?
                           OR key LIKE ?
                           OR key LIKE ?
                        """,
                    arguments: [
                        "sync_item_naming_key:\(accountHash)",
                        "sync_item_refetch_queue:\(accountHash)",
                        Self.syncItemsStashKey(for: accountHash),
                        "item_server_record:\(accountHash):%",
                        "sync_deferred_item:\(accountHash):%",
                        "sync_item_frozen_local:\(accountHash):%"
                    ]
                )
            }
            if let newNamingKey, newNamingKey.count == 32 {
                try db.execute(
                    sql: "INSERT INTO syncState(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    arguments: ["sync_item_naming_key:\(accountHash)", newNamingKey]
                )
            }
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
            "syncItems_ownerEmails_delete"
        ]
        for table in ["people", "companies", "labels", "spaces"] {
            names.insert("syncItems_\(table)_insert")
            names.insert("syncItems_\(table)_update")
        }
        for table in ["personPhotos", "personSpaces", "companyDomains", "companyLogos", "spaceResources"] {
            names.insert("syncItems_\(table)_insert")
            names.insert("syncItems_\(table)_update")
            names.insert("syncItems_\(table)_delete")
        }
        return names
    }()

    /// Configures `syncItems_*` triggers and per-field edit tracking for this database connection:
    /// - If item sync has never been enabled on this database (no `syncItems_*` triggers exist)
    ///   and `enabled` is `false`, performs no writes and leaves tracking disabled.
    /// - If `enabled` is `true` or any `syncItems_*` trigger already exists in the database,
    ///   tracking stays active (disabling sync never drops triggers) and any incomplete or extra
    ///   `syncItems_*` trigger set is recreated cleanly in a single transaction.
    func configureItemSyncTracking(enabled: Bool) throws {
        let active: Bool = try writer.writeWithoutTransaction { db in
            let current = try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
            )
            let shouldTrack = enabled || !current.isEmpty
            guard shouldTrack else { return false }
            if Set(current) != Self.syncItemsTriggerNames {
                try db.inTransaction {
                    let latest = try String.fetchAll(
                        db,
                        sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'"
                    )
                    guard Set(latest) != Self.syncItemsTriggerNames else { return .commit }
                    for name in latest {
                        let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                        try db.execute(sql: "DROP TRIGGER IF EXISTS \"\(escaped)\"")
                    }
                    try Self.createSyncItemsTriggers(in: db)
                    return .commit
                }
            }
            return true
        }
        setItemSyncTrackingFlag(active)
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
        let parents: [(table: String, kind: String)] = [
            ("people", ItemSyncKind.person),
            ("companies", ItemSyncKind.company),
            ("labels", ItemSyncKind.label),
            ("spaces", ItemSyncKind.space)
        ]
        for (table, kind) in parents {
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_insert AFTER INSERT ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.id", timeExpr: "new.updatedAt"))
                END;
                CREATE TRIGGER IF NOT EXISTS syncItems_\(table)_update AFTER UPDATE ON \(table)
                \(guardClause)
                BEGIN
                    \(markSQL(kind: kind, idExpr: "new.id", timeExpr: "new.updatedAt"))
                END;
                """)
        }

        // Owned child tables: INSERT, UPDATE, and DELETE mark the parent item dirty.
        let children: [(table: String, kind: String, ownerCol: String, hasUpdatedAt: Bool)] = [
            ("personPhotos", ItemSyncKind.person, "personID", true),
            ("personSpaces", ItemSyncKind.person, "personID", false),
            ("companyDomains", ItemSyncKind.company, "companyID", false),
            ("companyLogos", ItemSyncKind.company, "companyID", true),
            ("spaceResources", ItemSyncKind.space, "spaceID", false)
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
        // Never record stamps during remote apply.
        let applying = try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)",
            arguments: [syncItemsApplyingKey]
        ) ?? false
        guard !applying else { return }

        let activeAccount: String = (try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [syncItemsAccountKey]
        )).flatMap { String(data: $0, encoding: .utf8) } ?? ""

        let micros = syncMicroseconds(date)
        let iso = timestamp(date)
        let stamp = ItemFieldStamp.edited(updatedAt: micros, writer: "")
        var existing: [String: ItemFieldStamp] = [:]
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT accountHash, fieldStamps FROM syncItems WHERE kind = ? AND id = ?",
            arguments: [kind, id]
        ) {
            let rowAccount: String = row["accountHash"]
            let switchedAccount = !activeAccount.isEmpty && !rowAccount.isEmpty && rowAccount != activeAccount
            if !switchedAccount,
               let raw: String = row["fieldStamps"],
               let data = raw.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([String: ItemFieldStamp].self, from: data) {
                existing = decoded
            }
        }
        for field in fields {
            existing[field] = stamp
        }
        let encoded = try encodeSyncJSON(existing)
        let acctChanged = "excluded.accountHash <> '' AND syncItems.accountHash <> '' AND syncItems.accountHash <> excluded.accountHash"
        try db.execute(sql: """
            INSERT INTO syncItems(kind, id, accountHash, dirty, dirtyAt, fieldStamps, updatedAt)
            VALUES (?, ?, ?, 1, ?, ?, ?)
            ON CONFLICT(kind, id) DO UPDATE SET
                accountHash = CASE WHEN excluded.accountHash <> '' THEN excluded.accountHash ELSE syncItems.accountHash END,
                serverRevision = CASE WHEN \(acctChanged) THEN 0 ELSE syncItems.serverRevision END,
                serverWriter = CASE WHEN \(acctChanged) THEN '' ELSE syncItems.serverWriter END,
                acceptedSnapshot = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.acceptedSnapshot END,
                lastLiveContent = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.lastLiveContent END,
                pendingUpload = CASE WHEN \(acctChanged) THEN NULL ELSE syncItems.pendingUpload END,
                dirty = 1,
                dirtyAt = CASE WHEN syncItems.dirty = 0 OR syncItems.dirtyAt = '' OR (\(acctChanged)) THEN excluded.dirtyAt ELSE syncItems.dirtyAt END,
                fieldStamps = excluded.fieldStamps,
                updatedAt = excluded.updatedAt
            """, arguments: [kind, id, activeAccount, iso, encoded, iso])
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

    public init(
        database: AppDatabase,
        writer: String,
        accountHash: String,
        enabled: Bool = ItemSync.enabled
    ) {
        self.database = database
        self.writer = writer
        self.accountHash = accountHash
        self.enabled = enabled
        if enabled, !database.isItemSyncTrackingEnabled {
            try? database.configureItemSyncTracking(enabled: true)
        }
    }

    // MARK: - Public Exchange Surface

    /// Marks `accountHash` as the active account for subsequent local edits (U13).
    /// Does not modify or delete any local data or prior account baselines.
    public func activateAccount() throws {
        guard enabled, !accountHash.isEmpty else { return }
        if !database.isItemSyncTrackingEnabled {
            try database.configureItemSyncTracking(enabled: true)
        }
        try database.setActiveItemSyncAccount(accountHash)
    }

    /// Dirty items eligible for upload under `accountHash` (including unbound local edits,
    /// unconfirmed in-flight uploads belonging to `accountHash`, and any never-synced
    /// company/label/space dependencies referenced by queued people).
    /// Returns `[]` while `enabled` is `false` (U13, U15, AC2).
    public func dirtyItemKeys() throws -> [ItemSyncKey] {
        guard enabled, !accountHash.isEmpty else { return [] }
        return try database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT kind, id FROM syncItems
                WHERE (accountHash = ? AND (dirty = 1 OR pendingUpload IS NOT NULL))
                   OR (accountHash = '' AND dirty = 1)
                """, arguments: [accountHash])
            var keys = Set(rows.map { ItemSyncKey(kind: $0["kind"], id: $0["id"]) })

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
        if !database.isItemSyncTrackingEnabled {
            try database.configureItemSyncTracking(enabled: true)
        }
        return try database.writer.write { db in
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

            let frozenLocal = AppDatabase.loadFrozenLocal(
                accountHash: accountHash,
                kind: kind,
                id: id,
                stateUpdatedAt: state?.updatedAt,
                in: db
            )

            let fieldStamps = state?.fieldStamps ?? [:]
            let local: ItemRecord?
            if let frozenLocal {
                local = frozenLocal.snapshot
            } else {
                local = try buildLocalRecord(
                    kind: kind,
                    id: id,
                    baseline: effectiveBaseline,
                    fieldStamps: fieldStamps,
                    in: db
                )
            }
            guard let local else {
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
                    state.dirty = false
                    state.dirtyAt = ""
                    state.fieldStamps = [:]
                    try Self.saveState(state, in: db)
                }
                return nil
            }

            let nowStamp = AppDatabase.timestamp(database.syncClock())
            let nextUpdatedAt = frozenLocal != nil ? "restored:\(UUID().uuidString)" : nowStamp
            var nextBaseline = effectiveBaseline ?? ItemSyncBaseline(accepted: nil)
            nextBaseline.pendingUpload = prepared.pending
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
                fieldStamps: fieldStamps,
                updatedAt: nextUpdatedAt
            )
            try Self.saveState(nextState, in: db)
            if let frozenLocal {
                try AppDatabase.saveFrozenLocal(
                    AppDatabase.FrozenLocalItem(snapshot: frozenLocal.snapshot, restoredUpdatedAt: nextUpdatedAt),
                    accountHash: accountHash,
                    kind: kind,
                    id: id,
                    in: db
                )
            }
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
        if !database.isItemSyncTrackingEnabled {
            try database.configureItemSyncTracking(enabled: true)
        }
        try database.writer.write { db in
            let state = try Self.fetchState(kind: uploaded.kind, id: uploaded.id, in: db)
            if let state, !state.accountHash.isEmpty, state.accountHash != accountHash {
                return
            }
            let effectiveBaseline: ItemSyncBaseline? = state?.baseline
            let confirmedBaseline = ItemSyncMerge.confirmUpload(baseline: effectiveBaseline, uploaded: uploaded)

            let frozenLocal = AppDatabase.loadFrozenLocal(
                accountHash: accountHash,
                kind: uploaded.kind,
                id: uploaded.id,
                stateUpdatedAt: state?.updatedAt,
                in: db
            )
            let existingStamps = state?.fieldStamps ?? [:]
            var stillDirty = false
            var remainingStamps: [String: ItemFieldStamp] = [:]

            if ItemSyncKind.supportedKinds.contains(uploaded.kind) {
                let currentLocal: ItemRecord?
                if let frozenLocal {
                    currentLocal = frozenLocal.snapshot
                } else {
                    currentLocal = try buildLocalRecord(
                        kind: uploaded.kind,
                        id: uploaded.id,
                        baseline: confirmedBaseline,
                        fieldStamps: existingStamps,
                        in: db
                    )
                }
                if let currentLocal,
                   ItemSyncMerge.prepareUpload(
                       baseline: confirmedBaseline,
                       local: currentLocal,
                       writer: writer
                   ) != nil {
                    // If local DB still differs from confirmed `uploaded` (edit made while in flight),
                    // retain dirty=1 and the stamps for those newer fields so the next upload sends them.
                    stillDirty = true
                    remainingStamps = Self.differingFieldStamps(
                        local: currentLocal.content,
                        accepted: confirmedBaseline.accepted?.content
                    )
                }
            }

            let nowStamp = AppDatabase.timestamp(database.syncClock())
            let nextUpdatedAt = frozenLocal != nil ? "restored:\(UUID().uuidString)" : nowStamp
            let nextState = SyncItemState(
                kind: uploaded.kind,
                id: uploaded.id,
                accountHash: accountHash,
                serverRevision: uploaded.version?.revision ?? 0,
                serverWriter: uploaded.version?.writer ?? "",
                baseline: confirmedBaseline,
                pendingDelete: state?.pendingDelete ?? false,
                dirty: stillDirty,
                dirtyAt: stillDirty ? ((state?.dirtyAt.isEmpty == false) ? state!.dirtyAt : nowStamp) : "",
                fieldStamps: remainingStamps,
                updatedAt: nextUpdatedAt
            )
            try Self.saveState(nextState, in: db)
            if frozenLocal != nil {
                try AppDatabase.saveFrozenLocal(
                    AppDatabase.FrozenLocalItem(snapshot: confirmedBaseline.accepted, restoredUpdatedAt: nextUpdatedAt),
                    accountHash: accountHash,
                    kind: uploaded.kind,
                    id: uploaded.id,
                    in: db
                )
            }
        }
    }

    /// Merges a remote `ItemRecord` with local state and applies the result in a single
    /// SQLite transaction with dirty triggers suppressed (U1, U2, U4, U5, U12, U15).
    /// When `isCanonicalServerRecord` is `false` (for example, a record fetched or held under a
    /// previous naming key whose recordName does not match the current key), the incoming record
    /// never becomes the server baseline or revision: its fields merge with local state strictly
    /// by field timestamp, and any newer values stay local and are marked dirty so they upload
    /// under the current naming key.
    @discardableResult
    public func applyRemote(_ server: ItemRecord, isCanonicalServerRecord: Bool = true) throws -> ItemApplyResult {
        guard enabled, !accountHash.isEmpty else {
            return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
        }
        if !database.isItemSyncTrackingEnabled {
            try database.configureItemSyncTracking(enabled: true)
        }
        return try database.writer.write { db in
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
            // Non-canonical (old-key) unknown-kind records must never overwrite the canonical
            // current-key baseline in `syncItems`.
            guard ItemSyncKind.supportedKinds.contains(server.kind) else {
                guard isCanonicalServerRecord else {
                    return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
                }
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

            let frozenLocal = AppDatabase.loadFrozenLocal(
                accountHash: accountHash,
                kind: server.kind,
                id: server.id,
                stateUpdatedAt: state?.updatedAt,
                in: db
            )
            if isCanonicalServerRecord,
               frozenLocal != nil,
               effectiveBaseline?.accepted?.version == server.version,
               !(state?.dirty ?? false),
               effectiveBaseline?.pendingUpload == nil {
                // Returned to this account after editing the same row under another account,
                // and server has not changed since this account last accepted it:
                // preserve local data untouched (R8) and never upload the other account's edits.
                return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
            }

            let local: ItemRecord?
            if let frozenLocal {
                local = frozenLocal.snapshot
            } else {
                local = try buildLocalRecord(
                    kind: server.kind,
                    id: server.id,
                    baseline: effectiveBaseline,
                    fieldStamps: existingStamps,
                    in: db
                )
            }

            if !isCanonicalServerRecord {
                // Stale-key record: compare by field timestamps without baseline revision rules
                // so a stale-key card can never become the server baseline, never clobber a newer
                // edit, and never drop a genuinely newer edit that only exists in the stale-key record.
                let outcome = ItemSyncMerge.merge(
                    baseline: nil,
                    local: local,
                    server: server
                )
                let merged = outcome.merged
                if let local {
                    let normalizedLocal = ItemSyncMerge.normalizedRecord(local)
                    guard ItemSyncMerge.recordDiffers(merged, normalizedLocal) else {
                        return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
                    }
                } else if merged.isDeleted {
                    return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
                }

                if !merged.isDeleted {
                    let suppressedOwnerPerson = try applyMergedRecord(merged, in: db)
                    if suppressedOwnerPerson {
                        return ItemApplyResult(applied: false, needsUpload: false, recognizedPendingUpload: false)
                    }
                }
                if frozenLocal != nil {
                    AppDatabase.clearFrozenLocal(accountHash: accountHash, kind: server.kind, id: server.id, in: db)
                }

                let accepted = effectiveBaseline?.accepted
                let needsUpload: Bool
                if let accepted {
                    needsUpload = ItemSyncMerge.recordDiffers(merged, ItemSyncMerge.normalizedRecord(accepted))
                        || (state?.dirty ?? false)
                        || effectiveBaseline?.pendingUpload != nil
                } else {
                    needsUpload = !merged.isDeleted
                }
                let nextFieldStamps = Self.differingFieldStamps(
                    local: merged.content,
                    accepted: accepted?.content
                )
                let nextState = SyncItemState(
                    kind: server.kind,
                    id: server.id,
                    accountHash: accountHash,
                    serverRevision: state?.serverRevision ?? 0,
                    serverWriter: state?.serverWriter ?? "",
                    baseline: effectiveBaseline,
                    pendingDelete: state?.pendingDelete ?? false,
                    dirty: needsUpload,
                    dirtyAt: needsUpload ? ((state?.dirtyAt.isEmpty == false) ? state!.dirtyAt : nowStamp) : "",
                    fieldStamps: nextFieldStamps,
                    updatedAt: nowStamp
                )
                try Self.saveState(nextState, in: db)
                return ItemApplyResult(
                    applied: true,
                    needsUpload: needsUpload,
                    recognizedPendingUpload: false
                )
            }

            let outcome = ItemSyncMerge.merge(
                baseline: effectiveBaseline,
                local: local,
                server: server
            )

            var needsUpload = outcome.needsUpload
            var effectiveMerged = outcome.merged

            if !effectiveMerged.isDeleted {
                let suppressedOwnerPerson = try applyMergedRecord(effectiveMerged, in: db)
                if suppressedOwnerPerson {
                    // Empty person row matching an owner email is dropped cleanly without re-upload (U12).
                    needsUpload = false
                    effectiveMerged = server
                }
            }
            if frozenLocal != nil {
                // Local tables now hold the cleanly merged record for `accountHash`.
                AppDatabase.clearFrozenLocal(accountHash: accountHash, kind: server.kind, id: server.id, in: db)
            }

            let nextFieldStamps: [String: ItemFieldStamp]
            if needsUpload {
                nextFieldStamps = Self.differingFieldStamps(
                    local: effectiveMerged.content,
                    accepted: outcome.baseline?.accepted?.content
                )
            } else {
                nextFieldStamps = [:]
            }

            let accepted = outcome.baseline?.accepted
            let nextState = SyncItemState(
                kind: server.kind,
                id: server.id,
                accountHash: accountHash,
                serverRevision: accepted?.version?.revision ?? server.version?.revision ?? 0,
                serverWriter: accepted?.version?.writer ?? server.version?.writer ?? "",
                baseline: outcome.baseline,
                pendingDelete: state?.pendingDelete ?? false,
                dirty: needsUpload,
                dirtyAt: needsUpload ? nowStamp : "",
                fieldStamps: nextFieldStamps,
                updatedAt: nowStamp
            )
            try Self.saveState(nextState, in: db)

            return ItemApplyResult(
                applied: true,
                needsUpload: needsUpload,
                recognizedPendingUpload: outcome.recognizedPendingUpload
            )
        }
    }

    // MARK: - SyncItems Persistence

    static func fetchState(kind: String, id: String, in db: Database) throws -> SyncItemState? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT * FROM syncItems WHERE kind = ? AND id = ?",
            arguments: [kind, id]
        ) else { return nil }
        return decodeState(from: row)
    }

    static func decodeState(from row: Row) -> SyncItemState {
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

    static func saveState(_ state: SyncItemState, in db: Database) throws {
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
        in db: Database
    ) throws -> ItemRecord? {
        try Self.buildLocalRecord(
            kind: kind,
            id: id,
            baseline: baseline,
            fieldStamps: fieldStamps,
            writer: writer,
            in: db
        )
    }

    static func buildLocalRecord(
        kind: String,
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        switch kind {
        case ItemSyncKind.person:
            return try buildPersonRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.company:
            return try buildCompanyRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.label:
            return try buildLabelRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.space:
            return try buildSpaceRecord(id: id, baseline: baseline, fieldStamps: fieldStamps, writer: writer, in: db)
        case ItemSyncKind.ownerEmails:
            return try buildOwnerEmailsRecord(id: id, baseline: baseline, in: db)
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

        set("email", .string(email), fallback: ownerFallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
        })
        set("name", .string(name), fallback: name.isEmpty ? { .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer) } : autoFallback)
        set("role", .string(role), fallback: emptyOrOwnerFallback(.string(role)))
        set("about", .string(about), fallback: emptyOrOwnerFallback(.string(about)))
        set("labelID", labelID.map(ItemSyncValue.string) ?? .null, fallback: emptyOrOwnerFallback(labelID.map(ItemSyncValue.string) ?? .null))
        set("companyID", companyID.map(ItemSyncValue.string) ?? .null, fallback: companyManual ? ownerFallback : autoFallback)
        set("companyManual", .bool(companyManual), fallback: companyManual ? ownerFallback : autoFallback)
        set("photo", photoData.map(ItemSyncValue.blob) ?? .null, fallback: {
            if photoData == nil {
                return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
            }
            return .preSync(source: .owner, updatedAt: photoMicros, writer: writer)
        })
        set("spaceID", spaceID.map(ItemSyncValue.string) ?? .null, fallback: emptyOrOwnerFallback(spaceID.map(ItemSyncValue.string) ?? .null))

        return ItemRecord(
            kind: ItemSyncKind.person,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content,
            unknownSections: accepted?.unknownSections ?? [:]
        )
    }

    private static let companyKnownFields: Set<String> = ["name", "description", "auto", "logo", "createdAt"]
    private static let companyDomainKnownFields: Set<String> = ["domain", "position"]

    private static func buildCompanyRecord(
        id: String,
        baseline: ItemSyncBaseline?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        in db: Database
    ) throws -> ItemRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM companies WHERE id = ?", arguments: [id]) else {
            return nil
        }
        let name: String = row["name"]
        let description: String = row["description"]
        let auto: Bool = row["auto"]
        let createdAt: String = row["createdAt"]
        let updatedAt: String = row["updatedAt"]

        let domains = try String.fetchAll(
            db,
            sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid",
            arguments: [id]
        )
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
        for (index, domain) in domains.enumerated() {
            let acceptedRow = acceptedDomains[domain]
            var rowFields = (acceptedRow?.fields ?? [:]).filter { !Self.companyDomainKnownFields.contains($0.key) }
            let rowTexts = acceptedRow?.texts ?? [:]

            let domainStampKey = Self.childStampKey("domains", rowID: domain, field: "domain")
            rowFields["domain"] = resolvedChildField(
                stampKey: domainStampKey,
                fieldName: "domain",
                value: .string(domain),
                acceptedRow: acceptedRow,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: defaultFallback
            )
            let posStampKey = Self.childStampKey("domains", rowID: domain, field: "position")
            rowFields["position"] = resolvedChildField(
                stampKey: posStampKey,
                fieldName: "position",
                value: .int(Int64(index)),
                acceptedRow: acceptedRow,
                fieldStamps: fieldStamps,
                writer: writer,
                fallback: defaultFallback
            )
            domainRows[domain] = ItemChildRow(id: domain, fields: rowFields, texts: rowTexts)
        }
        if !domainRows.isEmpty {
            content.children["domains"] = ItemChildCollection(strategy: .byID, rows: domainRows)
        }

        return ItemRecord(
            kind: ItemSyncKind.company,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content,
            unknownSections: accepted?.unknownSections ?? [:]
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
            .preSync(source: source, updatedAt: rowMicros, writer: writer)
        }
        set("name", .string(name), fallback: fallback)
        set("icon", .string(icon), fallback: fallback)
        set("color", .string(color), fallback: fallback)
        set("position", .int(Int64(position)), fallback: fallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: isFactoryUntouched ? nil : AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
        })

        return ItemRecord(
            kind: ItemSyncKind.label,
            id: id,
            version: accepted?.version,
            incorporatedVersions: accepted?.incorporatedVersions ?? [:],
            content: content,
            unknownSections: accepted?.unknownSections ?? [:]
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
            .preSync(source: source, updatedAt: rowMicros, writer: writer)
        }
        let emptyAwareFallback: (String) -> () -> ItemFieldStamp = { text in
            {
                if text.isEmpty {
                    return .preSync(source: .automaticOrFactory, updatedAt: nil, writer: writer)
                }
                return .preSync(source: source, updatedAt: rowMicros, writer: writer)
            }
        }

        set("name", .string(name), fallback: fallback)
        set("description", .string(description), fallback: emptyAwareFallback(description))
        set("icon", .string(icon), fallback: emptyAwareFallback(icon))
        set("color", .string(color), fallback: emptyAwareFallback(color))
        set("context", .string(context), fallback: emptyAwareFallback(context))
        set("position", .int(Int64(position)), fallback: fallback)
        set("createdAt", .string(createdAt), fallback: {
            .preSync(source: .automaticOrFactory, updatedAt: isFactoryPersonal ? nil : AppDatabase.syncMicroseconds(timestamp: createdAt), writer: writer)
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

            for (fieldName, value) in [
                ("url", ItemSyncValue.string(url)),
                ("urlKey", ItemSyncValue.string(urlKey)),
                ("title", ItemSyncValue.string(title)),
                ("position", ItemSyncValue.int(Int64(resPos)))
            ] {
                let stampKey = Self.childStampKey("resources", rowID: resID, field: fieldName)
                fields[fieldName] = resolvedChildField(
                    stampKey: stampKey,
                    fieldName: fieldName,
                    value: value,
                    acceptedRow: acceptedByID,
                    fieldStamps: fieldStamps,
                    writer: writer,
                    fallback: fallback
                )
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
            content: content,
            unknownSections: accepted?.unknownSections ?? [:]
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
        var rows: [String: ItemChildRow] = [:]
        for email in emails {
            let normalized = PersonEmail.normalize(email)
            guard PersonEmail.isValid(normalized) else { continue }
            if let existing = acceptedRows[normalized] {
                rows[normalized] = existing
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
            content: content,
            unknownSections: accepted?.unknownSections ?? [:]
        )
    }

    // MARK: - Remote Item Application (ItemRecord -> SQLite, 1 Transaction)

    /// Applies a merged known-kind `ItemRecord` to local domain tables.
    /// Returns `true` only when a `person` item was skipped/erased because its email is an empty owner address.
    private func applyMergedRecord(_ record: ItemRecord, in db: Database) throws -> Bool {
        switch record.kind {
        case ItemSyncKind.person:
            return try applyPersonRecord(record, in: db)
        case ItemSyncKind.company:
            try applyCompanyRecord(record, in: db)
            return false
        case ItemSyncKind.label:
            try applyLabelRecord(record, in: db)
            return false
        case ItemSyncKind.space:
            try applySpaceRecord(record, in: db)
            return false
        case ItemSyncKind.ownerEmails:
            try applyOwnerEmailsRecord(record, in: db)
            return false
        default:
            return false
        }
    }

    private func applyPersonRecord(_ record: ItemRecord, in db: Database) throws -> Bool {
        guard UUID(uuidString: record.id) != nil else { return false }
        let fields = record.content.fields
        guard let rawEmail = Self.stringValue(fields["email"]), !rawEmail.isEmpty else { return false }
        let email = PersonEmail.normalize(rawEmail)
        guard PersonEmail.isValid(email) else { return false }

        let name = Self.stringValue(fields["name"]) ?? ""
        let role = Self.stringValue(fields["role"]) ?? ""
        let about = Self.stringValue(fields["about"]) ?? ""
        let labelID = Self.uuidStringValue(fields["labelID"])
        var companyID = Self.uuidStringValue(fields["companyID"])
        let companyManual = Self.boolValue(fields["companyManual"]) ?? false
        let photoData = Self.blobValue(fields["photo"])
        let spaceID = Self.uuidStringValue(fields["spaceID"])

        // For an automatically linked person whose auto company lost its domain in a cross-Mac
        // conflict, re-point to the canonical company that owns the work domain.
        // Never move a person off a named/manual company (`auto = 0`) whose domain was explicitly removed.
        if !companyManual, let domain = CompanyDomain.work(email: email),
           let canonicalCompany = try String.fetchOne(
               db,
               sql: "SELECT companyID FROM companyDomains WHERE domain = ?",
               arguments: [domain]
           ),
           canonicalCompany != companyID {
            let shouldRepoint: Bool
            if let companyID {
                let companyRow = try Row.fetchOne(
                    db,
                    sql: "SELECT auto FROM companies WHERE id = ?",
                    arguments: [companyID]
                )
                let isMissingOrAuto = companyRow.map { ($0["auto"] as Int) != 0 } ?? true
                let hasDomains = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE companyID = ?)",
                    arguments: [companyID]
                ) ?? false
                shouldRepoint = isMissingOrAuto && !hasDomains
            } else {
                shouldRepoint = true
            }
            if shouldRepoint {
                companyID = canonicalCompany
            }
        }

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
            return true
        }

        let nowStamp = AppDatabase.timestamp(database.syncClock())
        let createdAt = Self.nonEmptyStringValue(fields["createdAt"]) ?? nowStamp
        let updatedAt = Self.resolvedUpdatedAt(from: record.content, fallback: createdAt)

        try db.execute(sql: """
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
            """, arguments: [
                record.id, email, name, role, companyID, companyManual ? 1 : 0, labelID, about, createdAt, updatedAt
            ])

        if let photoData {
            let photoUpdatedAt = Self.fieldTimestamp(fields["photo"]) ?? updatedAt
            try db.execute(sql: """
                INSERT INTO personPhotos(personID, image, updatedAt) VALUES (?, ?, ?)
                ON CONFLICT(personID) DO UPDATE SET image = excluded.image, updatedAt = excluded.updatedAt
                """, arguments: [record.id, photoData, photoUpdatedAt])
        } else {
            try db.execute(sql: "DELETE FROM personPhotos WHERE personID = ?", arguments: [record.id])
        }

        try db.execute(sql: "DELETE FROM personSpaces WHERE personID = ?", arguments: [record.id])
        if let spaceID {
            try db.execute(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)", arguments: [record.id, spaceID])
        }
        return false
    }

    private func applyCompanyRecord(_ record: ItemRecord, in db: Database) throws {
        guard UUID(uuidString: record.id) != nil else { return }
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

        // Owned child collection `companyDomains`: sorted deterministically by (position, domain).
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

        try db.execute(sql: "DELETE FROM companyDomains WHERE companyID = ?", arguments: [record.id])
        var inserted: Set<String> = []
        var displacedAutoCompanies: Set<String> = []
        var winningOwnerForLostAuto: String?
        for entry in domainEntries where inserted.insert(entry.domain).inserted {
            if let existingOwner = try String.fetchOne(
                db,
                sql: "SELECT companyID FROM companyDomains WHERE domain = ?",
                arguments: [entry.domain]
            ), existingOwner != record.id {
                let ownerIsAuto = (try Int.fetchOne(
                    db,
                    sql: "SELECT auto FROM companies WHERE id = ?",
                    arguments: [existingOwner]
                ) ?? 0) != 0
                let shouldTake = (ownerIsAuto && !auto) || (ownerIsAuto == auto && record.id < existingOwner)
                if shouldTake {
                    try db.execute(sql: "DELETE FROM companyDomains WHERE domain = ?", arguments: [entry.domain])
                    try db.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [entry.domain, record.id])
                    if ownerIsAuto {
                        try db.execute(
                            sql: "UPDATE people SET companyID = ? WHERE companyID = ? AND companyManual = 0",
                            arguments: [record.id, existingOwner]
                        )
                        displacedAutoCompanies.insert(existingOwner)
                    }
                } else if auto {
                    winningOwnerForLostAuto = existingOwner
                }
            } else {
                try db.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [entry.domain, record.id])
            }
        }
        // If this incoming auto company lost its domain(s) to an existing company, re-point
        // any non-manual people referencing it to the winning owner so no one is stranded on an empty auto company.
        if auto, let winner = winningOwnerForLostAuto {
            let remainingDomains = try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM companyDomains WHERE companyID = ?",
                arguments: [record.id]
            ) ?? 0
            if remainingDomains == 0 {
                try db.execute(
                    sql: "UPDATE people SET companyID = ? WHERE companyID = ? AND companyManual = 0",
                    arguments: [winner, record.id]
                )
            }
        }
        // Remove orphaned domainless auto companies whose people were re-pointed above.
        for orphanID in displacedAutoCompanies {
            let hasDomains = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE companyID = ?)", arguments: [orphanID]) ?? false
            let hasPeople = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM people WHERE companyID = ?)", arguments: [orphanID]) ?? false
            if !hasDomains && !hasPeople {
                try db.execute(sql: "DELETE FROM companyLogos WHERE companyID = ?", arguments: [orphanID])
                try db.execute(sql: "DELETE FROM companies WHERE id = ? AND auto = 1 AND name = '' AND description = ''", arguments: [orphanID])
                if db.changesCount > 0 {
                    try db.execute(
                        sql: "UPDATE syncItems SET dirty = 0, dirtyAt = '', pendingUpload = NULL, fieldStamps = '{}' WHERE kind = ? AND id = ?",
                        arguments: [ItemSyncKind.company, orphanID]
                    )
                }
            }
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
                  let url = Self.nonEmptyStringValue(child.fields["url"]),
                  let storedKey = Self.nonEmptyStringValue(child.fields["urlKey"]) else { continue }
            let title = Self.stringValue(child.fields["title"]) ?? ""
            let urlKey = (try? NormalizedNoteLink.normalize(url, title: title).urlKey) ?? storedKey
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

    private func applyOwnerEmailsRecord(_ record: ItemRecord, in db: Database) throws {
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
                try Self.eraseEmptyOwnerPersonRow(id: personID, in: db)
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
            children: accepted.children.filter { !knownChildren.contains($0.key) },
            unknownSections: accepted.unknownSections
        )
    }

    private static func resolvedField(
        key: String,
        value: ItemSyncValue,
        accepted: ItemRecord?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        fallback: () -> ItemFieldStamp
    ) -> ItemField? {
        if let localStamp = fieldStamps[key] {
            return ItemField(value: value, stamp: Self.bindWriter(localStamp, writer: writer))
        }
        if let acceptedField = accepted?.content.fields[key] {
            if acceptedField.value == value {
                return acceptedField
            }
        } else if accepted != nil, Self.isUntouchedDefaultWhenOmitted(key: key, value: value) {
            // Accepted snapshot omitted this field and local still carries only the synthesized default;
            // keep it omitted so repeated deliveries of sparse snapshots do not trigger echo uploads.
            return nil
        }
        return ItemField(value: value, stamp: fallback())
    }

    private static func isUntouchedDefaultWhenOmitted(key: String, value: ItemSyncValue) -> Bool {
        if key == "createdAt" { return true }
        switch value {
        case .null: return true
        case .string(let s): return s.isEmpty
        case .bool(let b): return !b
        case .int, .double, .blob: return false
        }
    }

    private static func resolvedChildField(
        stampKey: String,
        fieldName: String,
        value: ItemSyncValue,
        acceptedRow: ItemChildRow?,
        fieldStamps: [String: ItemFieldStamp],
        writer: String,
        fallback: () -> ItemFieldStamp
    ) -> ItemField {
        if let localStamp = fieldStamps[stampKey] {
            return ItemField(value: value, stamp: Self.bindWriter(localStamp, writer: writer))
        }
        if let acceptedField = acceptedRow?.fields[fieldName], acceptedField.value == value {
            return acceptedField
        }
        return ItemField(value: value, stamp: fallback())
    }

    static func childStampKey(_ collection: String, rowID: String, field: String) -> String {
        "\(collection)/\(rowID)/\(field)"
    }

    private static func bindWriter(_ stamp: ItemFieldStamp, writer: String) -> ItemFieldStamp {
        switch stamp {
        case .edited(let updatedAt, let existing):
            return .edited(updatedAt: updatedAt, writer: existing.isEmpty ? writer : existing)
        case .preSync(let source, let updatedAt, let existing):
            return .preSync(source: source, updatedAt: updatedAt, writer: existing.isEmpty ? writer : existing)
        }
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

    private static func blobValue(_ field: ItemField?) -> Data? {
        guard let field, case .blob(let data) = field.value else { return nil }
        return data
    }
}
