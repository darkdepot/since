import Foundation
import CryptoKit
import SQLiteData
import GRDB
import OSLog
import os
import Darwin

public enum TranscriptStatus: String, Codable, Sendable, QueryBindable { case ready, processing, none, recording, failed }
/// What an empty Plaud transcript answer means for a saved note.
public enum EmptyTranscript: Sendable, Equatable {
    /// Plaud may still be transcribing: keep retrying as processing.
    case pending
    /// The recording ended long ago and Plaud has no transcript: it is not making one.
    case notTranscribed
    /// The recording is gone from Plaud (404).
    case gone
}
/// `unavailable`: Plaud has no transcript for the recording and is not making one
/// (never transcribed, or the recording is gone from Plaud). Final until Plaud has text.
public enum NoteTranscript: Equatable, Sendable { case ready(String), processing, unavailable, noRecording }

/// Column names and types are shared with the future sync tables.
@Table("notes")
public struct NoteRecord: Identifiable, Sendable, Equatable {
    @Column(as: UUID.UppercasedRepresentation.self)
    public var id: UUID
    public var plaudID: String
    public var title: String
    public var start: String
    public var durationSeconds: Int
    public var transcriptStatus: TranscriptStatus
    public var transcript: String
    public var transcriptSHA256: String
    public var callApp: String?

    public var date: Date { PlaudTime.parseUTC(start) ?? .distantPast }
    public var presentedTranscript: NoteTranscript { transcript.isEmpty ? (transcriptStatus == .none || transcriptStatus == .ready ? .unavailable : .processing) : .ready(transcript) }
}

@Table("noteTitles")
public struct NoteTitle: Identifiable, Sendable, Equatable {
    @Column(as: UUID.UppercasedRepresentation.self)
    public var id: UUID
    public var title: String
    public var seq: Int64 = 0
}

/// Feed rows carry metadata only; the open note observes its text separately.
public struct NoteRow: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let plaudID: String
    public let title: String
    public let plaudTitle: String
    public let manualTitle: String?
    public let start: String
    public let durationSeconds: Int
    public let transcriptStatus: TranscriptStatus
    public let callApp: String?
    public let isReceivedSync: Bool
    /// Parsed once: the feed sorts and groups by it on every change.
    public let date: Date

    public init(id: UUID, plaudID: String, title: String, plaudTitle: String, manualTitle: String?, start: String,
                durationSeconds: Int, transcriptStatus: TranscriptStatus, callApp: String? = nil,
                isReceivedSync: Bool = false) {
        self.id = id; self.plaudID = plaudID; self.title = title; self.plaudTitle = plaudTitle; self.manualTitle = manualTitle
        self.start = start; self.durationSeconds = durationSeconds; self.transcriptStatus = transcriptStatus; self.callApp = callApp
        self.isReceivedSync = isReceivedSync
        date = PlaudTime.parseUTC(start) ?? .distantPast
    }
}

@Table("deletedPlaudIDs")
public struct DeletedPlaudID: Identifiable, Sendable, Equatable {
    @Column(as: UUID.UppercasedRepresentation.self)
    public var id: UUID
    public var plaudID: String
    public var deletedAt: String
}

/// Transaction observer attached to `AppDatabaseWriter` that collects `syncItems` rowIDs
/// dirtied inside a tracked write transaction so automatic person-company reconciliation
/// runs once in a single unified pass before commit.
final class ItemSyncPersonDirtyTracker: TransactionObserver, @unchecked Sendable {
    private static let activeByConnection = OSAllocatedUnfairLock<[UInt: ItemSyncPersonDirtyTracker]>(initialState: [:])

    private var inTrackedWriteTransaction = false
    private var suppressDepth = 0
    private var dirtySyncItemRowIDs: [Int64] = []
    private var explicitPersonIDs: Set<String> = []
    private var skippedPersonIDs: Set<String> = []
    private var orphanCleanupCompanyIDs: Set<String> = []
    private var isBackgroundSyncTransaction = false

    static func current(for db: Database) -> ItemSyncPersonDirtyTracker? {
        guard let conn = db.sqliteConnection else { return nil }
        let key = UInt(bitPattern: conn)
        return activeByConnection.withLock { $0[key] }
    }

    func beginTransaction(for db: Database) {
        inTrackedWriteTransaction = true
        suppressDepth = 0
        dirtySyncItemRowIDs.removeAll(keepingCapacity: true)
        explicitPersonIDs.removeAll(keepingCapacity: true)
        skippedPersonIDs.removeAll(keepingCapacity: true)
        orphanCleanupCompanyIDs.removeAll(keepingCapacity: true)
        isBackgroundSyncTransaction = false
        if let conn = db.sqliteConnection {
            let key = UInt(bitPattern: conn)
            Self.activeByConnection.withLock { $0[key] = self }
        }
    }

    func endTransaction(for db: Database) {
        if let conn = db.sqliteConnection {
            let key = UInt(bitPattern: conn)
            _ = Self.activeByConnection.withLock { $0.removeValue(forKey: key) }
        }
        resetState()
    }

    private func resetState() {
        inTrackedWriteTransaction = false
        suppressDepth = 0
        dirtySyncItemRowIDs.removeAll(keepingCapacity: true)
        explicitPersonIDs.removeAll(keepingCapacity: true)
        skippedPersonIDs.removeAll(keepingCapacity: true)
        orphanCleanupCompanyIDs.removeAll(keepingCapacity: true)
        isBackgroundSyncTransaction = false
    }

    func withSuppression<T>(_ body: () throws -> T) rethrows -> T {
        suppressDepth += 1
        defer { suppressDepth -= 1 }
        return try body()
    }

    func enqueueExplicitPerson(_ personID: String, orphanCleanupCompanyID: String? = nil) {
        guard inTrackedWriteTransaction, suppressDepth == 0 else { return }
        explicitPersonIDs.insert(personID)
        if let orphanCleanupCompanyID {
            orphanCleanupCompanyIDs.insert(orphanCleanupCompanyID)
        }
    }

    func noteOrphanCleanupCompanyID(_ companyID: String) {
        guard inTrackedWriteTransaction, suppressDepth == 0 else { return }
        orphanCleanupCompanyIDs.insert(companyID)
    }

    func markSkippedForTransaction(_ personID: String) {
        guard inTrackedWriteTransaction else { return }
        skippedPersonIDs.insert(personID)
    }

    func markBackgroundSyncTransaction() {
        guard inTrackedWriteTransaction else { return }
        isBackgroundSyncTransaction = true
    }

    struct DrainedPending {
        let syncItemRowIDs: [Int64]
        let explicitPersonIDs: Set<String>
        let skippedPersonIDs: Set<String>
        let orphanCleanupCompanyIDs: Set<String>
        let isBackgroundSync: Bool

        var isEmpty: Bool {
            syncItemRowIDs.isEmpty && explicitPersonIDs.isEmpty && orphanCleanupCompanyIDs.isEmpty
        }
    }

    func drainPending() -> DrainedPending {
        let result = DrainedPending(
            syncItemRowIDs: dirtySyncItemRowIDs,
            explicitPersonIDs: explicitPersonIDs,
            skippedPersonIDs: skippedPersonIDs,
            orphanCleanupCompanyIDs: orphanCleanupCompanyIDs,
            isBackgroundSync: isBackgroundSyncTransaction
        )
        dirtySyncItemRowIDs.removeAll(keepingCapacity: true)
        explicitPersonIDs.removeAll(keepingCapacity: true)
        orphanCleanupCompanyIDs.removeAll(keepingCapacity: true)
        return result
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        switch eventKind {
        case .insert(let tableName), .update(let tableName, _):
            return tableName == "syncItems"
        case .delete:
            return false
        }
    }

    func databaseDidChange(with event: DatabaseEvent) {
        guard inTrackedWriteTransaction, suppressDepth == 0, event.tableName == "syncItems" else { return }
        dirtySyncItemRowIDs.append(event.rowID)
    }

    func databaseDidCommit(_ db: Database) { }

    func databaseDidRollback(_ db: Database) {
        resetState()
    }
}

/// Concrete `DatabaseWriter` wrapper for `AppDatabase` that intercepts write transactions
/// so any transaction dirtying a person card in `syncItems` runs the shared automatic
/// company-link reconciliation once before commit.
final class AppDatabaseWriter: Sendable {
    private let base: any DatabaseWriter
    let isPool: Bool
    let poolPath: String?
    let syncClock: @Sendable () -> Date
    let personDirtyTracker = ItemSyncPersonDirtyTracker()

    init(_ base: any DatabaseWriter, syncClock: @escaping @Sendable () -> Date) {
        self.base = base
        self.isPool = base is DatabasePool
        self.poolPath = (base as? DatabasePool)?.path
        self.syncClock = syncClock
        if !base.configuration.readonly {
            base.writeWithoutTransaction { [personDirtyTracker] db in
                db.add(transactionObserver: personDirtyTracker, extent: .databaseLifetime)
            }
        }
    }

    @_disfavoredOverload
    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try base.writeWithoutTransaction { db in
            var result: T?
            try db.inTransaction {
                self.personDirtyTracker.beginTransaction(for: db)
                defer { self.personDirtyTracker.endTransaction(for: db) }
                let value = try updates(db)
                try self.flushPendingItemSyncReconciliation(in: db, at: self.syncClock())
                result = value
                return .commit
            }
            return result!
        }
    }

    func write<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await base.writeWithoutTransaction { db in
            var result: T?
            try db.inTransaction {
                self.personDirtyTracker.beginTransaction(for: db)
                defer { self.personDirtyTracker.endTransaction(for: db) }
                let value = try updates(db)
                try self.flushPendingItemSyncReconciliation(in: db, at: self.syncClock())
                result = value
                return .commit
            }
            return result!
        }
    }

    func asyncWrite<T>(
        _ updates: @escaping @Sendable (Database) throws -> T,
        completion: @escaping @Sendable (Database, Result<T, Error>) -> Void
    ) {
        base.asyncWriteWithoutTransaction { db in
            do {
                var result: T?
                try db.inTransaction {
                    self.personDirtyTracker.beginTransaction(for: db)
                    defer { self.personDirtyTracker.endTransaction(for: db) }
                    let value = try updates(db)
                    try self.flushPendingItemSyncReconciliation(in: db, at: self.syncClock())
                    result = value
                    return .commit
                }
                completion(db, .success(result!))
            } catch {
                completion(db, .failure(error))
            }
        }
    }

    /// Executes a write transaction without automatic local-action person reconciliation
    /// (used for `ItemSyncStore`'s own metadata persistence and remote apply transactions).
    func writeWithoutAutoPersonReconcile<T>(_ updates: (Database) throws -> T) throws -> T {
        try base.write(updates)
    }
}

extension AppDatabaseWriter: DatabaseReader {
    var configuration: Configuration { base.configuration }
    var path: String { base.path }
    func close() throws { try base.close() }
    func interrupt() { base.interrupt() }

    @_disfavoredOverload
    func read<T>(_ value: (Database) throws -> T) throws -> T {
        try base.read(value)
    }

    func read<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await base.read(value)
    }

    func asyncRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncRead(value)
    }

    @_disfavoredOverload
    func unsafeRead<T>(_ value: (Database) throws -> T) throws -> T {
        try base.unsafeRead(value)
    }

    func unsafeRead<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await base.unsafeRead(value)
    }

    func asyncUnsafeRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncUnsafeRead(value)
    }

    func unsafeReentrantRead<T>(_ value: (Database) throws -> T) throws -> T {
        try base.unsafeReentrantRead(value)
    }

    func _add<Reducer: ValueReducer>(
        observation: ValueObservation<Reducer>,
        scheduling scheduler: some ValueObservationScheduler,
        onChange: @escaping @Sendable (Reducer.Value) -> Void
    ) -> AnyDatabaseCancellable {
        base._add(observation: observation, scheduling: scheduler, onChange: onChange)
    }
}

extension AppDatabaseWriter: DatabaseWriter {
    @_disfavoredOverload
    func writeWithoutTransaction<T>(_ updates: (Database) throws -> T) rethrows -> T {
        try base.writeWithoutTransaction(updates)
    }

    func writeWithoutTransaction<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await base.writeWithoutTransaction(updates)
    }

    @_disfavoredOverload
    func barrierWriteWithoutTransaction<T>(_ updates: (Database) throws -> T) throws -> T {
        try base.barrierWriteWithoutTransaction(updates)
    }

    func barrierWriteWithoutTransaction<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await base.barrierWriteWithoutTransaction(updates)
    }

    func asyncBarrierWriteWithoutTransaction(_ updates: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncBarrierWriteWithoutTransaction(updates)
    }

    func asyncWriteWithoutTransaction(_ updates: @escaping @Sendable (Database) -> Void) {
        base.asyncWriteWithoutTransaction(updates)
    }

    func unsafeReentrantWrite<T>(_ updates: (Database) throws -> T) rethrows -> T {
        try base.unsafeReentrantWrite(updates)
    }

    func spawnConcurrentRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.spawnConcurrentRead(value)
    }
}

/// SQLite owns serialization, atomicity and observation. No filesystem note cache.
public final class AppDatabase: Sendable {
    public static let defaultURL = AppIdentity.dataDirectory.appendingPathComponent(AppIdentity.databaseFileName)
    private static let logger = Logger(subsystem: "SinceKit", category: "Database")
    public let wasCreated: Bool
    let writer: AppDatabaseWriter
    let profileColor: @Sendable () -> NoteTileColor
    let syncClock: @Sendable () -> Date
    private struct ItemSyncTrackingState: Sendable {
        var enabled = false
        var reconciledAccount: String?
        var checkedSchemaVersion: Int64?
    }
    private let syncDirtyNotifier = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let itemSyncTrackingLock = OSAllocatedUnfairLock(initialState: ItemSyncTrackingState())
    private let instanceLock: AgentInstanceLock?
    @MainActor public lazy var notesModel = NotesModel(database: self)
    public static var latestMigration: String { migrator.migrations.last! }
    /// The database file; nil for an in-memory database (tests, previews).
    public var fileURL: URL? { writer.poolPath.map { URL(fileURLWithPath: $0) } }
    /// Whether `syncItems` dirty triggers and per-field edit stamps are active on this connection.
    public var isItemSyncTrackingEnabled: Bool { itemSyncTrackingLock.withLock { $0.enabled } }
    /// Account hash (`""` for unbound-only) for which enablement reconciliation has completed on this connection.
    var reconciledItemSyncAccount: String? { itemSyncTrackingLock.withLock { $0.reconciledAccount } }
    /// Whether item sync tracking is active and enablement reconciliation has completed for `accountHash`.
    func isItemSyncReady(for accountHash: String) -> Bool {
        itemSyncTrackingLock.withLock { $0.enabled && $0.reconciledAccount == accountHash }
    }

    /// nil opens an isolated in-memory database, including for app unit tests.
    public init(url: URL? = AppDatabase.defaultURL, instanceLock: AgentInstanceLock? = nil,
                profileColor: @escaping @Sendable () -> NoteTileColor = { NoteTileColor.allCases.randomElement()! },
                syncClock: @escaping @Sendable () -> Date = { Date() },
                itemSyncEnabled: Bool = ItemSync.enabled) throws {
        self.profileColor = profileColor
        self.syncClock = syncClock
        if url?.standardizedFileURL == Self.defaultURL.standardizedFileURL {
            self.instanceLock = try instanceLock ?? AgentInstanceLock()
        } else { self.instanceLock = instanceLock }
        wasCreated = url.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let pool = try DatabasePool(path: url.path) // DatabasePool enables WAL.
            // GRDB sets synchronous=NORMAL while enabling WAL, after prepareDatabase.
            // Configure the persistent writer afterwards so committed edits survive
            // OS/power failure, including flushing the drive cache on macOS.
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA secure_delete=ON")
            }
            writer = AppDatabaseWriter(pool, syncClock: syncClock)
        } else { writer = AppDatabaseWriter(try DatabaseQueue(), syncClock: syncClock) }
        let migrator = Self.migrator
        let needsMigration: Bool
        if let url, !wasCreated {
            needsMigration = try writer.read { !(try migrator.hasCompletedMigrations($0)) }
            try Self.backUpBeforeMigration(writer, at: url, migrator: migrator)
        } else {
            needsMigration = false
        }
        try migrator.migrate(writer)
        try configureItemSyncTracking(enabled: itemSyncEnabled)
        if url != nil, needsMigration {
            _ = try? writer.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        }
    }

    /// No data writes or migrations. SQLite may create/update WAL coordination sidecars.
    public init(readOnlyAt url: URL) throws {
        profileColor = { .gray }
        syncClock = { Date() }
        instanceLock = nil
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CardReadError.openApp
        }
        // Apple's SQLite cannot open a WAL database read-only when the WAL is
        // absent. S12 permits a new empty WAL. Exclusive creation never opens or
        // truncates an existing WAL, including one just created by the app.
        let wal = open(url.path + "-wal", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if wal >= 0 {
            close(wal)
        } else if errno != EEXIST {
            throw CardReadError.invalid("Since could not create its database journal (WAL). Check access to the Since data folder.")
        }
        wasCreated = false
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        // DatabasePool gives its reader connections a separate default timeout.
        configuration.prepareDatabase { try $0.execute(sql: "PRAGMA busy_timeout = 5000") }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try pool.read(Self.checkMigrations)
        writer = AppDatabaseWriter(pool, syncClock: { Date() })
    }
    /// The helper keeps one pool per process: every call re-checks that Since has
    /// not migrated the database past this helper (one small query).
    func checkMigrations() throws { try writer.read(Self.checkMigrations) }
    private static func checkMigrations(_ db: Database) throws {
        guard try db.tableExists("grdb_migrations") else { throw CardReadError.updateDatabase }
        let applied = Set(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"))
        let expected = Set(migrator.migrations)
        guard applied.subtracting(expected).subtracting([markerMigration]).isEmpty else { throw CardReadError.updateHelper }
        guard expected.isSubset(of: applied) else { throw CardReadError.updateDatabase }
    }

    func setItemSyncTrackingFlag(_ enabled: Bool, reconciledAccount: String? = nil, schemaVersion: Int64? = nil) {
        itemSyncTrackingLock.withLock { state in
            state.enabled = enabled
            state.reconciledAccount = reconciledAccount
            state.checkedSchemaVersion = schemaVersion
        }
    }

    func clearItemSyncReconciledFlagInMemory() {
        itemSyncTrackingLock.withLock { state in
            state.reconciledAccount = nil
        }
    }

    /// Resolves whether per-field item sync stamps should be recorded inside an active write
    /// transaction. Once active, costs zero SQL queries; while inactive, detects when another
    /// handle/process enables item sync by checking `PRAGMA schema_version` before scanning triggers.
    func resolveItemSyncTracking(in db: Database) throws -> Bool {
        let snapshot = itemSyncTrackingLock.withLock { $0 }
        if snapshot.enabled { return true }
        // An in-memory database cannot have another process enable sync behind its back.
        if fileURL == nil { return false }
        let currentVersion = try Int64.fetchOne(db.cachedStatement(sql: "PRAGMA schema_version"))
        if let checked = snapshot.checkedSchemaVersion, checked == currentVersion {
            return false
        }
        let active = try Self.hasSyncItemsTriggers(in: db)
        itemSyncTrackingLock.withLock { state in
            if active { state.enabled = true }
            state.checkedSchemaVersion = currentVersion
        }
        return active
    }

    func setSyncDirtyNotifier(_ handler: (@Sendable () -> Void)?) {
        syncDirtyNotifier.withLock { $0 = handler }
    }

    func notifySyncDirty() {
        let handler = syncDirtyNotifier.withLock { $0 }
        handler?()
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-notes") { db in
            try db.execute(sql: """
                CREATE TABLE notes (
                    id TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE,
                    plaudID TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    title TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    start TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '1970-01-01T00:00:00Z',
                    durationSeconds INTEGER NOT NULL ON CONFLICT REPLACE DEFAULT 0,
                    transcriptStatus TEXT NOT NULL ON CONFLICT REPLACE DEFAULT 'processing',
                    transcript TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    transcriptSHA256 TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
                ) STRICT;
                CREATE TABLE deletedPlaudIDs (
                    id TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE,
                    plaudID TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    deletedAt TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '1970-01-01T00:00:00Z'
                ) STRICT;
                """)
        }
        migrator.registerMigration("v2-notes-search") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE notes_fts USING fts5(
                    title, transcript, content='notes', content_rowid='rowid',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER notes_fts_insert AFTER INSERT ON notes BEGIN
                    INSERT INTO notes_fts(rowid, title, transcript) VALUES (new.rowid, new.title, new.transcript);
                END;
                CREATE TRIGGER notes_fts_delete AFTER DELETE ON notes BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript) VALUES ('delete', old.rowid, old.title, old.transcript);
                END;
                CREATE TRIGGER notes_fts_update AFTER UPDATE ON notes BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript) VALUES ('delete', old.rowid, old.title, old.transcript);
                    INSERT INTO notes_fts(rowid, title, transcript) VALUES (new.rowid, new.title, new.transcript);
                END;
                INSERT INTO notes_fts(notes_fts) VALUES ('rebuild');
                """)
        }
        migrator.registerMigration("v3-meetings") { db in
            try db.execute(sql: """
                CREATE TABLE meetings (
                    id TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE,
                    calendarItemExternalID TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    occurrenceStart TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    calendarID TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    calendarTitle TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    title TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    start TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '1970-01-01T00:00:00Z',
                    end TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '1970-01-01T00:00:00Z',
                    attendees TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
                ) STRICT;
                CREATE TABLE noteMeetings (
                    noteID TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE,
                    meetingID TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    link TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
                ) STRICT;
                """)
        }
        migrator.registerMigration("v4-note-titles") { db in
            try db.execute(sql: """
                CREATE TABLE noteTitles (
                    id TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE,
                    title TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
                ) STRICT;
                DROP TRIGGER notes_fts_insert;
                DROP TRIGGER notes_fts_update;
                DROP TRIGGER notes_fts_delete;
                DROP TABLE notes_fts;
                CREATE VIEW noteSearch AS
                    SELECT notes.rowid AS rowid, notes.id, notes.plaudID, notes.start,
                           COALESCE(NULLIF(noteTitles.title, ''), notes.title) AS title, notes.transcript AS transcript
                    FROM notes LEFT JOIN noteTitles ON noteTitles.id = notes.id;
                CREATE VIRTUAL TABLE notes_fts USING fts5(
                    title, transcript, content='noteSearch', content_rowid='rowid',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER notes_fts_insert AFTER INSERT ON notes BEGIN
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = new.id;
                END;
                CREATE TRIGGER notes_fts_delete AFTER DELETE ON notes BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        VALUES ('delete', old.rowid,
                            COALESCE((SELECT NULLIF(title, '') FROM noteTitles WHERE id = old.id), old.title), old.transcript);
                END;
                CREATE TRIGGER notes_fts_update AFTER UPDATE ON notes BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        VALUES ('delete', old.rowid,
                            COALESCE((SELECT NULLIF(title, '') FROM noteTitles WHERE id = old.id), old.title), old.transcript);
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = new.id;
                END;
                CREATE TRIGGER noteTitles_fts_insert AFTER INSERT ON noteTitles BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        SELECT 'delete', rowid, title, transcript FROM notes WHERE id = new.id;
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = new.id;
                END;
                CREATE TRIGGER noteTitles_fts_update AFTER UPDATE ON noteTitles BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        SELECT 'delete', rowid, COALESCE(NULLIF(old.title, ''), title), transcript FROM notes WHERE id = old.id;
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = new.id;
                END;
                CREATE TRIGGER noteTitles_fts_delete AFTER DELETE ON noteTitles BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        SELECT 'delete', rowid, COALESCE(NULLIF(old.title, ''), title), transcript FROM notes WHERE id = old.id;
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = old.id;
                END;
                INSERT INTO notes_fts(notes_fts) VALUES ('rebuild');
                """)
        }
        migrator.registerMigration("v5-note-summaries") { db in
            try db.execute(sql: """
                CREATE TABLE noteSummaries (
                    id TEXT PRIMARY KEY ON CONFLICT REPLACE NOT NULL,
                    body TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
                    writtenAt TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
                ) STRICT;
                """)
        }
        migrator.registerMigration("v6-note-bodies") { db in
            try db.execute(sql: """
                CREATE TABLE noteBodies (
                    id TEXT PRIMARY KEY NOT NULL,
                    body TEXT NOT NULL DEFAULT '',
                    updatedAt TEXT NOT NULL DEFAULT ''
                ) STRICT;
                """)
        }
        migrator.registerMigration("v7-note-links") { db in
            try db.execute(sql: """
                CREATE TABLE noteLinks (
                    id TEXT PRIMARY KEY NOT NULL,
                    cardID TEXT NOT NULL,
                    url TEXT NOT NULL,
                    urlKey TEXT NOT NULL,
                    title TEXT NOT NULL DEFAULT '',
                    createdAt TEXT NOT NULL,
                    UNIQUE(cardID, urlKey)
                ) STRICT;
                CREATE INDEX noteLinks_card_created ON noteLinks(cardID, createdAt);
                """)
        }
        migrator.registerMigration("v8-note-profiles") { db in
            try db.execute(sql: """
                CREATE TABLE noteProfiles (
                    id TEXT PRIMARY KEY NOT NULL,
                    tileColor TEXT NOT NULL,
                    description TEXT,
                    descriptionSeq INTEGER NOT NULL DEFAULT 0,
                    icon TEXT,
                    iconSeq INTEGER NOT NULL DEFAULT 0
                ) STRICT;
                CREATE TABLE writeCounter (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    value INTEGER NOT NULL
                ) STRICT;
                INSERT INTO writeCounter(id, value) VALUES (1, 0);
                ALTER TABLE noteTitles ADD COLUMN seq INTEGER NOT NULL DEFAULT 0;
                CREATE TRIGGER notes_profile_delete AFTER DELETE ON notes BEGIN
                    DELETE FROM noteProfiles WHERE id = old.id;
                END;
                CREATE TRIGGER meetings_profile_delete AFTER DELETE ON meetings BEGIN
                    DELETE FROM noteProfiles WHERE id = old.id;
                    DELETE FROM noteTitles WHERE id = old.id;
                END;
                """)
            // Each existing card gets one independent color; text tables are untouched.
            for table in ["notes", "meetings"] {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO noteProfiles(id, tileColor)
                    SELECT id, CASE abs(random() % 9)
                        WHEN 0 THEN 'gray' WHEN 1 THEN 'slate' WHEN 2 THEN 'indigo'
                        WHEN 3 THEN 'blue' WHEN 4 THEN 'teal' WHEN 5 THEN 'green'
                        WHEN 6 THEN 'yellow' WHEN 7 THEN 'purple' ELSE 'red' END FROM \(table)
                    """)
            }
        }
        migrator.registerMigration("v9-note-text-search") { db in
            // A contentful index can be deleted by rowid without knowing which
            // text a cascading trigger has already removed. The legacy index is untouched.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE noteText_fts USING fts5(
                    body, description, tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER noteText_notes_insert AFTER INSERT ON notes BEGIN
                    DELETE FROM noteText_fts WHERE rowid = new.rowid;
                    INSERT INTO noteText_fts(rowid, body, description)
                        SELECT n.rowid, coalesce(b.body, ''), coalesce(p.description, '')
                        FROM notes n LEFT JOIN noteBodies b ON b.id = n.id
                        LEFT JOIN noteProfiles p ON p.id = n.id WHERE n.rowid = new.rowid;
                END;
                CREATE TRIGGER noteText_notes_delete AFTER DELETE ON notes BEGIN
                    DELETE FROM noteText_fts WHERE rowid = old.rowid;
                END;
                """)
            for (table, column) in [("noteBodies", "body"), ("noteProfiles", "description")] {
                for (name, event, row) in [("insert", "INSERT", "new"),
                                            ("update", "UPDATE OF \(column)", "new"),
                                            ("delete", "DELETE", "old")] {
                    // DELETE + INSERT also works under an outer upsert. INSERT OR
                    // REPLACE inherits the outer conflict policy and can fail instead.
                    try db.execute(sql: """
                        CREATE TRIGGER noteText_\(table)_\(name) AFTER \(event) ON \(table) BEGIN
                            DELETE FROM noteText_fts WHERE rowid = (SELECT rowid FROM notes WHERE id = \(row).id);
                            INSERT INTO noteText_fts(rowid, body, description)
                                SELECT n.rowid, coalesce(b.body, ''), coalesce(p.description, '')
                                FROM notes n LEFT JOIN noteBodies b ON b.id = n.id
                                LEFT JOIN noteProfiles p ON p.id = n.id WHERE n.id = \(row).id;
                        END;
                        """)
                }
            }
            try db.execute(sql: """
                INSERT INTO noteText_fts(rowid, body, description)
                    SELECT n.rowid, coalesce(b.body, ''), coalesce(p.description, '')
                    FROM notes n LEFT JOIN noteBodies b ON b.id = n.id LEFT JOIN noteProfiles p ON p.id = n.id;
                """)
        }
        migrator.registerMigration("v10-documents") { db in
            // Forward only; documents start empty. Card links move like noteLinks.
            try db.execute(sql: """
                CREATE TABLE documents (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL DEFAULT '',
                    body TEXT NOT NULL DEFAULT '',
                    icon TEXT,
                    iconColor TEXT,
                    revision INTEGER NOT NULL DEFAULT 1,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE documentMeetings (
                    documentID TEXT NOT NULL,
                    cardID TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    UNIQUE(documentID, cardID)
                ) STRICT;
                CREATE INDEX documentMeetings_card_position ON documentMeetings(cardID, position);
                CREATE TABLE documentVersions (
                    documentID TEXT NOT NULL,
                    revision INTEGER NOT NULL,
                    body TEXT NOT NULL,
                    supersededAt TEXT NOT NULL,
                    PRIMARY KEY(documentID, revision)
                ) STRICT;
                CREATE INDEX documentVersions_superseded ON documentVersions(supersededAt);
                """)
        }
        migrator.registerMigration("v11-people") { db in
            // Forward only; people start empty and are filled by reconcile and agents.
            // A person is keyed by a normalized email; meetingPeople follows meetings.
            try db.execute(sql: """
                CREATE TABLE people (
                    id TEXT PRIMARY KEY NOT NULL,
                    email TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL DEFAULT '',
                    type TEXT NOT NULL DEFAULT '',
                    role TEXT NOT NULL DEFAULT '',
                    company TEXT NOT NULL DEFAULT '',
                    about TEXT NOT NULL DEFAULT '',
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE personPhotos (
                    personID TEXT PRIMARY KEY NOT NULL,
                    image BLOB NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE TABLE meetingPeople (
                    meetingID TEXT NOT NULL,
                    personID TEXT NOT NULL,
                    declined INTEGER NOT NULL DEFAULT 0,
                    organizer INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(meetingID, personID)
                ) STRICT;
                CREATE INDEX meetingPeople_person ON meetingPeople(personID);
                CREATE TABLE ownerEmails (
                    email TEXT PRIMARY KEY NOT NULL
                ) STRICT;
                CREATE TRIGGER meetings_people_delete AFTER DELETE ON meetings BEGIN
                    DELETE FROM meetingPeople WHERE meetingID = old.id;
                END;
                """)
        }
        migrator.registerMigration("v12-promises") { db in
            // Forward only; promises start empty. cardID follows card moves like
            // other card texts; a deleted person leaves personID NULL, personName stays.
            try db.execute(sql: """
                CREATE TABLE promises (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'new',
                    direction TEXT NOT NULL,
                    personID TEXT,
                    personName TEXT NOT NULL DEFAULT '',
                    dueDate TEXT NOT NULL DEFAULT '',
                    dueText TEXT NOT NULL DEFAULT '',
                    cardID TEXT,
                    quote TEXT NOT NULL DEFAULT '',
                    quoteAt INTEGER,
                    quoteSpeaker TEXT NOT NULL DEFAULT '',
                    closedAt TEXT,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE INDEX promises_card ON promises(cardID);
                CREATE INDEX promises_person ON promises(personID);
                CREATE TABLE promiseLinks (
                    id TEXT PRIMARY KEY NOT NULL,
                    promiseID TEXT NOT NULL,
                    url TEXT NOT NULL,
                    urlKey TEXT NOT NULL,
                    title TEXT NOT NULL DEFAULT '',
                    createdAt TEXT NOT NULL,
                    UNIQUE(promiseID, urlKey)
                ) STRICT;
                CREATE TABLE promiseEvents (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    promiseID TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    agent TEXT NOT NULL DEFAULT '',
                    field TEXT NOT NULL DEFAULT '',
                    oldValue TEXT NOT NULL DEFAULT '',
                    newValue TEXT NOT NULL DEFAULT '',
                    cardID TEXT,
                    quote TEXT NOT NULL DEFAULT '',
                    quoteAt INTEGER,
                    quoteSpeaker TEXT NOT NULL DEFAULT '',
                    url TEXT NOT NULL DEFAULT '',
                    note TEXT NOT NULL DEFAULT '',
                    createdAt TEXT NOT NULL
                ) STRICT;
                CREATE INDEX promiseEvents_promise ON promiseEvents(promiseID, id);
                CREATE INDEX promiseEvents_card ON promiseEvents(cardID);
                CREATE TRIGGER promises_delete AFTER DELETE ON promises BEGIN
                    DELETE FROM promiseLinks WHERE promiseID = old.id;
                    DELETE FROM promiseEvents WHERE promiseID = old.id;
                END;
                """)
        }
        migrator.registerMigration("v13-lookup-indexes") { db in
            // Forward only, no data moves. Plaud import, tombstone checks and calendar
            // links look rows up by these columns; the transcript index is rebuilt only
            // when the indexed text changes (not on duration or status updates).
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS notes_plaudID ON notes(plaudID);
                CREATE INDEX IF NOT EXISTS deletedPlaudIDs_plaudID ON deletedPlaudIDs(plaudID);
                CREATE INDEX IF NOT EXISTS noteMeetings_meetingID ON noteMeetings(meetingID);
                DROP TRIGGER notes_fts_update;
                CREATE TRIGGER notes_fts_update AFTER UPDATE OF title, transcript ON notes BEGIN
                    INSERT INTO notes_fts(notes_fts, rowid, title, transcript)
                        VALUES ('delete', old.rowid,
                            COALESCE((SELECT NULLIF(title, '') FROM noteTitles WHERE id = old.id), old.title), old.transcript);
                    INSERT INTO notes_fts(rowid, title, transcript)
                        SELECT rowid, title, transcript FROM noteSearch WHERE id = new.id;
                END;
                """)
        }
        registerCompaniesMigration(&migrator)
        registerPromiseCommentsMigration(&migrator)
        registerPromiseStatusesMigration(&migrator)
        registerOwnerProfileMigration(&migrator)
        registerNoteBodiesSearchMigration(&migrator)
        registerSpacesMigration(&migrator)
        registerRecordingMigration(&migrator)
        registerRecordingEdits(&migrator)
        registerPromiseQuoteSources(&migrator)
        registerContinuationPieces(&migrator)
        registerSyncMeetingsMigration(&migrator)
        registerFTSSecureDeleteMigration(&migrator)
        registerSyncAudioMigration(&migrator)
        registerSyncDirtyMigration(&migrator)
        registerSyncArchiveMigration(&migrator)
        registerSyncItemsMigration(&migrator)
        registerPromiseEventIDsMigration(&migrator)
        registerPromiseEventOrderMigration(&migrator)
        return migrator
    }

    private static func registerFTSSecureDeleteMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v30-fts-secure-delete") { db in
            for table in ["notes_fts", "noteText_fts", "noteBodies_fts"] {
                try db.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES ('secure-delete', 1)")
                try db.execute(sql: "INSERT INTO \(table)(\(table)) VALUES ('rebuild')")
            }
        }
    }

    private static let localRecordingSeed: [UInt8] = [0x77, 0x68, 0x69, 0x73, 0x70, 0x72, 0x3a]
    public static let plaudNamespace = UUID(uuidString: "8C9276B7-72CB-5C03-9B2C-CC88DC1762A9")!
    public static func noteID(for plaudID: String) -> UUID {
        if plaudID.hasPrefix(RecordingNote.prefix) {
            return uuidV5(
                namespace: plaudNamespace,
                name: localRecordingSeed + Array(plaudID.dropFirst(RecordingNote.prefix.count).utf8)
            )
        }
        return uuidV5(namespace: plaudNamespace, name: plaudID)
    }
    static func uuidV5(namespace: UUID, name: String) -> UUID {
        uuidV5(namespace: namespace, name: Array(name.utf8))
    }
    static func uuidV5(namespace: UUID, name: [UInt8]) -> UUID {
        var uuid = namespace.uuid
        var bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        bytes.append(contentsOf: name)
        var hash = Array(Insecure.SHA1.hash(data: Data(bytes)).prefix(16))
        hash[6] = (hash[6] & 0x0f) | 0x50
        hash[8] = (hash[8] & 0x3f) | 0x80
        return UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                           hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]))
    }

    func containsNote(for plaudID: String) throws -> Bool {
        try writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE plaudID = ?)", arguments: [plaudID]) ?? false
        }
    }
    public func isDeleted(_ plaudID: String) throws -> Bool {
        try writer.read { try Self.isDeleted(plaudID, in: $0) }
    }
    static func isDeleted(_ plaudID: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM deletedPlaudIDs WHERE plaudID = ?)", arguments: [plaudID]) ?? false
    }

    /// Tombstones win; an empty answer preserves cached text and its hash.
    /// Updating only differing columns avoids sending unchanged fields in sync.
    /// `empty` says what an empty answer means. Without any text, `notTranscribed` and
    /// `gone` make the note `none` instead of processing. With cached text, `gone` keeps
    /// the old status (nothing left to retry); otherwise the note retries as processing.
    @discardableResult public func save(recording: PlaudRecording, transcript: String?, empty: EmptyTranscript = .pending) throws -> NoteRecord? {
        let (note, syncDirty) = try writer.write { db -> (NoteRecord?, Bool) in
            guard !recording.id.hasPrefix(RecordingNote.prefix), try !Self.isDeleted(recording.id, in: db) else { return (nil, false) }
            guard let duration = Int(exactly: recording.duration.rounded(.towardZero)) else { throw PlaudError.invalidResponse }
            let noteUUID = Self.noteID(for: recording.id)
            let id = noteUUID.uuidString
            let old = try Row.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [id])
            let text = transcript.flatMap { $0.isEmpty ? nil : $0 } ?? (old?["transcript"] as String? ?? "")
            let hash = transcript?.isEmpty == false ? Self.hash(text) : (old?["transcriptSHA256"] as String? ?? "")
            let oldStatus = (old?["transcriptStatus"] as String?).flatMap(TranscriptStatus.init(rawValue:))
            let status: TranscriptStatus = if transcript?.isEmpty == false { .ready }
                else if empty != .pending && text.isEmpty { TranscriptStatus.none }
                else if empty == .gone, let oldStatus { oldStatus }
                else { .processing }
            let values: [(String, DatabaseValue)] = [
                ("plaudID", recording.id.databaseValue), ("title", recording.name.databaseValue),
                ("start", Self.timestamp(recording.start).databaseValue),
                ("durationSeconds", duration.databaseValue),
                ("transcriptStatus", status.rawValue.databaseValue), ("transcript", text.databaseValue),
                ("transcriptSHA256", hash.databaseValue)
            ]
            var dirty = false
            if let old {
                let changed = values.filter { old[$0.0] as DatabaseValue != $0.1 }
                if !changed.isEmpty {
                    try db.execute(sql: "UPDATE notes SET " + changed.map { "\($0.0) = ?" }.joined(separator: ", ") + " WHERE id = ?",
                                   arguments: StatementArguments(changed.map(\.1) + [id.databaseValue]))
                    let oldText = old["transcript"] as String? ?? ""
                    let transcriptChanged = text != oldText || status != oldStatus
                    if transcriptChanged && status == .ready && !text.isEmpty,
                       let sync = try Self.syncMeeting(noteUUID, in: db),
                       sync.origin == .own,
                       sync.revision > 0,
                       sync.deletedAt == nil {
                        dirty = try Self.markOwnSyncMeetingDirty(noteUUID, at: syncClock(), in: db)
                    }
                }
            } else {
                try db.execute(sql: "INSERT INTO notes (id, " + values.map(\.0).joined(separator: ", ") + ") VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                               arguments: StatementArguments([id.databaseValue] + values.map(\.1)))
            }
            if old == nil { try Self.ensureProfile(noteUUID, color: profileColor(), in: db) }
            return (try Self.fetchNote(id, in: db), dirty)
        }
        if syncDirty { notifySyncDirty() }
        return note
    }
    /// A reset keeps the row: a future sync can merge resets and edits by the same field.
    public func rename(_ id: UUID, to title: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirty = try writer.write { db -> Bool in
            let old = try String.fetchOne(db, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [id.uuidString])
            guard title != (old ?? "") else { return false }
            try Self.storeTitle(title, seq: Self.nextWriteSequence(in: db), for: id, in: db)
            return try Self.markOwnSyncMeetingDirty(id, at: syncClock(), in: db)
        }
        if dirty { notifySyncDirty() }
    }
    public func notes() throws -> [NoteRecord] { try writer.read(Self.fetchNotes) }
    public func note(_ id: UUID) throws -> NoteRecord? {
        try writer.read { try Self.fetchNote(id.uuidString, in: $0) }
    }
    public func noteSummaries() throws -> [NoteRow] { try writer.read(Self.fetchNoteSummaries) }
    /// PLAUD account change. Local recordings, including starts in flight,
    /// belong to this Mac and retain their calendar cards and editor contents.
    @MainActor public func deleteLocalData() async throws {
        let localGlob = RecordingNote.globPattern
        let hasLocalCards = try await writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM recordingIntents) OR EXISTS(SELECT 1 FROM notes WHERE plaudID GLOB '\(localGlob)')
                """) == true
        }
        try await notesModel.deleting(closesEditor: !hasLocalCards) {
            try await self.notesModel.changeCards { db, texts in
                try Self.clearPlaudAccount(in: db, texts: texts)
                try Self.rebuildSearchIndex(in: db)
            }
        }
        await truncateWALIfPossible()
    }
    /// A full reset is distinct from changing the PLAUD account. Keep the deletion
    /// markers even if the process stops before the first engine call.
    @MainActor func commitMeetingReset(recordings: Set<UUID>) async throws {
        let localGlob = RecordingNote.globPattern
        try await notesModel.deleting(closesEditor: true) {
            try await self.notesModel.changeCards { db, texts in
                let resetDate = Date()
                let date = Self.timestamp(resetDate)
                for id in recordings {
                    try db.execute(sql: "INSERT OR IGNORE INTO deletedPlaudIDs (id, plaudID, deletedAt) VALUES (?, ?, ?)",
                                   arguments: [RecordingNote.id(id).uuidString, RecordingNote.source(id), date])
                }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO deletedPlaudIDs (id, plaudID, deletedAt)
                    SELECT id, plaudID, ? FROM notes WHERE plaudID GLOB '\(localGlob)'
                    """, arguments: [date])
                try db.execute(sql: """
                    INSERT OR IGNORE INTO syncResetTombstones (plaudID)
                    SELECT plaudID FROM deletedPlaudIDs WHERE plaudID GLOB '\(localGlob)'
                    """)
                for source in try String.fetchAll(db, sql: "SELECT plaudID FROM notes WHERE plaudID GLOB '\(localGlob)'") {
                    if let id = RecordingNote.recordingID(source) { try Self.eraseRecordingHistory(id.uuidString, at: resetDate, in: db) }
                }
                try texts.eraseAll()
                try db.execute(sql: """
                    DELETE FROM recordingIntents;
                    DELETE FROM noteMeetings;
                    DELETE FROM syncMeetings;
                    DELETE FROM syncAudioDeletions;
                    DELETE FROM syncState WHERE key GLOB 'exportedSpeakers:*' OR key IN ('\(Self.preservedPeopleNotesIndexKey)', '\(Self.pendingImportPeopleKey)', '\(Self.externalPersonNamesKey)', 'sync_pending_manual_people', '\(Self.dirtyPeopleMetaKey)', 'sync_dirty_people_own_only');
                    DELETE FROM notes;
                    DELETE FROM meetings;
                    DELETE FROM deletedPlaudIDs WHERE plaudID NOT GLOB '\(localGlob)';
                    """)
                try Self.rebuildSearchIndex(in: db)
            }
        }
        await truncateWALIfPossible()
    }

    private func truncateWALIfPossible() async {
        guard fileURL != nil else { return }
        _ = try? await writer.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
    }

    public func rebuildSearchIndex() throws { try writer.write(Self.rebuildSearchIndex) }
    static func rebuildSearchIndex(in db: Database) throws {
        try db.execute(sql: "INSERT INTO notes_fts(notes_fts) VALUES ('rebuild')")
        try db.execute(sql: "INSERT INTO noteBodies_fts(noteBodies_fts) VALUES ('rebuild')")
    }
    public func transcript(for note: NoteRecord) throws -> NoteTranscript {
        try writer.read { try Self.fetchTranscript(note.id, in: $0) }
    }
    @MainActor public func delete(_ note: NoteRecord, at date: Date = Date()) async throws {
        if let id = RecordingNote.recordingID(note.plaudID) {
            guard let recordings = notesModel.recordings else { throw CardReadError.openApp }
            try await recordings.delete(id, at: date)
            return
        }
        try await commitNoteDeletion(note, at: date)
    }

    @MainActor func commitNoteDeletion(_ note: NoteRecord, at date: Date) async throws {
        try await notesModel.deleting(closesEditor: notesModel.editorMatches(note)) {
          try await self.notesModel.changeCards { db, texts in
            if note.plaudID.hasPrefix(RecordingNote.prefix) {
                try Self.checkCanDeleteRecording(note.id, in: db)
                if let id = RecordingNote.recordingID(note.plaudID) {
                    try Self.eraseRecordingHistory(id.uuidString, at: date, in: db)
                }
            }
            let ids = try String.fetchAll(db, sql: "SELECT id FROM notes WHERE plaudID = ?", arguments: [note.plaudID]).compactMap(UUID.init(uuidString:))
            let canonicalID = Self.noteID(for: note.plaudID).uuidString
            try db.execute(sql: "INSERT OR IGNORE INTO deletedPlaudIDs (id, plaudID, deletedAt) VALUES (?, ?, ?)",
                           arguments: [canonicalID, note.plaudID, Self.timestamp(date)])
            try db.execute(sql: "DELETE FROM syncResetTombstones WHERE plaudID = ?", arguments: [note.plaudID])
            for id in Set(ids + [note.id]) {
                if note.plaudID.hasPrefix(RecordingNote.prefix),
                   let raw = try String.fetchOne(db, sql: "SELECT meetingID FROM noteMeetings WHERE noteID = ?", arguments: [id.uuidString]),
                   let meeting = UUID(uuidString: raw) {
                    // The tombstone already hides this recording from the newest-first snapshot.
                    let remaining = try Self.fetchMeetingSnapshot(db, matching: meeting).notes
                    let next = remaining.first { $0.recordingID != nil }
                    try texts.moveOwnerNotes(from: id, to: next?.id ?? meeting)
                }
                try texts.erase(id)
            }
            let deletedSyncNoteIDs = Set(ids.map(\.uuidString) + [note.id.uuidString, canonicalID])
            try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID IN (?, ?) OR noteID IN (SELECT id FROM notes WHERE plaudID = ?)", arguments: [note.id.uuidString, canonicalID, note.plaudID])
            try Self.removePreservedPeopleIndexEntries(forNoteIDs: deletedSyncNoteIDs, in: db)
            try db.execute(sql: "DELETE FROM syncState WHERE key IN (?, ?) OR key IN (SELECT 'exportedSpeakers:' || id FROM notes WHERE plaudID = ?)", arguments: ["exportedSpeakers:\(note.id.uuidString)", "exportedSpeakers:\(canonicalID)", note.plaudID])
            try db.execute(sql: "DELETE FROM noteMeetings WHERE noteID IN (SELECT id FROM notes WHERE plaudID = ?)", arguments: [note.plaudID])
            try db.execute(sql: "DELETE FROM noteTitles WHERE id = ? OR id IN (SELECT id FROM notes WHERE plaudID = ?)", arguments: [note.id.uuidString, note.plaudID])
            try db.execute(sql: "DELETE FROM notes WHERE plaudID = ?", arguments: [note.plaudID])
          }
        }
        await truncateWALIfPossible()
    }
    @MainActor public func observeNotes(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                        onChange: @escaping @MainActor @Sendable ([NoteRow]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in
            try Self.fetchNoteSummaries(db)
        }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    @MainActor public func observeTranscript(for id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                             onChange: @escaping @MainActor @Sendable (NoteTranscript) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.fetchTranscript(id, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// The open transcript, parsed into utterances on GRDB's background queue and
    /// delivered asynchronously: a 150k-character transcript never blocks the main actor.
    /// Parses are cached by note id + transcript hash, so reopening a meeting is free.
    @MainActor func observePreparedTranscript(for id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                              onChange: @escaping @MainActor @Sendable (PreparedTranscript) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db -> TranscriptKey in
            let row = try Row.fetchOne(db, sql: "SELECT transcript AS text, transcriptSHA256 AS hash, transcriptStatus AS status FROM notes WHERE id = ? AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)",
                                       arguments: [id.uuidString])
            return TranscriptKey(id: id, text: row?["text"] ?? "", hash: row?["hash"] ?? "",
                                 unavailable: row?["status"] == TranscriptStatus.none.rawValue || row?["status"] == TranscriptStatus.ready.rawValue)
        }.removeDuplicates().map { PreparedTranscript.cache.prepared($0) }
            .start(in: writer, scheduling: .mainActor, onError: onError, onChange: onChange)
    }
    @MainActor public func observeSummary(for id: UUID, followMeeting: Bool = false,
                                          onError: @escaping @MainActor @Sendable (Error) -> Void,
                                          onChange: @escaping @MainActor @Sendable (NoteSummary?) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db -> NoteSummary? in
            let summary = try Self.summary(id, in: db)
            guard followMeeting, summary == nil else { return summary }
            // The summary move can reach the open meeting before the card change.
            // Follow only an unambiguous link, in the same database snapshot.
            let links = try String.fetchAll(db, sql: "SELECT noteID FROM noteMeetings WHERE meetingID = ? LIMIT 2",
                                            arguments: [id.uuidString])
            guard links.count == 1, let note = UUID(uuidString: links[0]), try Self.noteExists(note, db) else { return nil }
            return try Self.summary(note, in: db)
        }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    private static func fetchTranscript(_ id: UUID, in db: Database) throws -> NoteTranscript {
        let row = try Row.fetchOne(db, sql: "SELECT transcript, transcriptStatus FROM notes WHERE id = ? AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)", arguments: [id.uuidString])
        let text: String = row?["transcript"] ?? ""
        if !text.isEmpty { return .ready(text) }
        let status: String? = row?["transcriptStatus"]
        return status == TranscriptStatus.none.rawValue || status == TranscriptStatus.ready.rawValue ? .unavailable : .processing
    }
    private static func fetchNotes(_ db: Database) throws -> [NoteRecord] {
        try Row.fetchAll(db, sql: "SELECT notes.*, noteSearch.title AS displayTitle FROM notes JOIN noteSearch ON noteSearch.id = notes.id WHERE notes.plaudID <> '' AND notes.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs) ORDER BY notes.start DESC, notes.id").compactMap(note)
    }
    static func fetchNote(_ id: String, in db: Database) throws -> NoteRecord? {
        try Row.fetchOne(db, sql: "SELECT notes.*, noteSearch.title AS displayTitle FROM notes JOIN noteSearch ON noteSearch.id = notes.id WHERE notes.id = ? AND notes.plaudID <> '' AND notes.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)", arguments: [id]).flatMap(note)
    }
    static func fetchNoteSummaries(_ db: Database) throws -> [NoteRow] {
        try fetchNoteSummaries(db, matching: nil)
    }
    static func fetchNoteSummaries(_ db: Database, matching id: UUID?) throws -> [NoteRow] {
        let filter = id == nil ? "" : " AND notes.id IN (SELECT ? UNION SELECT noteID FROM noteMeetings WHERE meetingID = ?)"
        let arguments = id.map { StatementArguments([$0.uuidString, $0.uuidString]) } ?? StatementArguments()
        return try fetchNoteSummaries(db, filter: filter, arguments: arguments)
    }
    /// `filter` continues the WHERE clause (` AND …`).
    static func fetchNoteSummaries(_ db: Database, filter: String, arguments: StatementArguments) throws -> [NoteRow] {
        try Row.fetchAll(db, sql: "SELECT notes.id, notes.plaudID, COALESCE(NULLIF(noteTitles.title, ''), notes.title) AS title, notes.title AS plaudTitle, NULLIF(noteTitles.title, '') AS manualTitle, notes.start, notes.durationSeconds, notes.transcriptStatus, notes.callApp, CASE WHEN syncMeetings.origin = 'received' THEN 1 ELSE 0 END AS isReceivedSync FROM notes LEFT JOIN noteTitles ON noteTitles.id = notes.id LEFT JOIN syncMeetings ON syncMeetings.noteID = notes.id WHERE notes.plaudID <> '' AND notes.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)\(filter) ORDER BY notes.start DESC, notes.id", arguments: arguments).compactMap { row in
            guard let id = Self.id(in: row) else { return nil }
            return NoteRow(id: id, plaudID: row["plaudID"], title: row["title"], plaudTitle: row["plaudTitle"], manualTitle: row["manualTitle"], start: row["start"],
                durationSeconds: row["durationSeconds"], transcriptStatus: TranscriptStatus(rawValue: row["transcriptStatus"]) ?? .processing, callApp: row["callApp"],
                isReceivedSync: (row["isReceivedSync"] as Int) != 0)
        }
    }
    private static func id(in row: Row) -> UUID? {
        guard let id = UUID(uuidString: row["id"]) else {
            logger.error("Ignoring a note row with an invalid UUID; the row remains in the database.")
            return nil
        }
        return id
    }
    private static func note(_ row: Row) -> NoteRecord? {
        guard let id = id(in: row) else { return nil }
        return NoteRecord(id: id, plaudID: row["plaudID"], title: row["displayTitle"], start: row["start"],
                 durationSeconds: row["durationSeconds"], transcriptStatus: TranscriptStatus(rawValue: row["transcriptStatus"]) ?? .processing,
                 transcript: row["transcript"], transcriptSHA256: row["transcriptSHA256"], callApp: row["callApp"])
    }
    static func timestamp(_ date: Date) -> String { timestampFormatter.string(from: date) }
    /// Thread-safe; one instance instead of one per call (calendar ids format every event).
    nonisolated(unsafe) private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter(); formatter.timeZone = .gmt
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    static func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}
