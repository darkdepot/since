import Foundation
import GRDB

public enum SyncMeetingOrigin: String, Codable, Equatable, Sendable {
    case own
    case received
}

public enum SyncMeetingStage: String, Codable, Equatable, Sendable {
    case pending
    case uploading
    case audioPending
    case synced
    case quotaWait
    case needsUpdate
    case failed
}

public struct SyncMeetingRecord: Equatable, Sendable {
    public let noteID: UUID
    public let accountHash: String
    public let origin: SyncMeetingOrigin
    public let revision: Int64
    public let writer: String
    public let baseRevision: Int64?
    public let baseWriter: String?
    public let contentSHA256: String
    public let format: Int
    public let minReader: Int
    public let stage: SyncMeetingStage
    public let deletedAt: String?
    public let lastAccepted: SyncLastAccepted?
    public let sortTime: String
    public let updatedAt: String
    public let audioRefs: [SyncAudioRef]
    public let archive: Bool
    public let dirtySeq: Int64
    public let dirtyAt: String?

    public init(
        noteID: UUID,
        accountHash: String,
        origin: SyncMeetingOrigin,
        revision: Int64,
        writer: String,
        baseRevision: Int64?,
        baseWriter: String?,
        contentSHA256: String,
        format: Int,
        minReader: Int,
        stage: SyncMeetingStage,
        deletedAt: String?,
        lastAccepted: SyncLastAccepted?,
        sortTime: String,
        updatedAt: String,
        audioRefs: [SyncAudioRef] = [],
        archive: Bool = false,
        dirtySeq: Int64 = 0,
        dirtyAt: String? = nil
    ) {
        self.noteID = noteID
        self.accountHash = accountHash
        self.origin = origin
        self.revision = revision
        self.writer = writer
        self.baseRevision = baseRevision
        self.baseWriter = baseWriter
        self.contentSHA256 = contentSHA256
        self.format = format
        self.minReader = minReader
        self.stage = stage
        self.deletedAt = deletedAt
        self.lastAccepted = lastAccepted
        self.sortTime = sortTime
        self.updatedAt = updatedAt
        self.audioRefs = audioRefs
        self.archive = archive
        self.dirtySeq = dirtySeq
        self.dirtyAt = dirtyAt
    }
}

public struct ArchiveSyncCandidate: Equatable, Sendable {
    public let noteID: UUID
    public let recordingID: UUID?
    public let sortTime: String
    public let existing: SyncMeetingRecord?

    public init(noteID: UUID, recordingID: UUID?, sortTime: String, existing: SyncMeetingRecord?) {
        self.noteID = noteID
        self.recordingID = recordingID
        self.sortTime = sortTime
        self.existing = existing
    }
}

/// Compact snapshot of the last accepted field values from sync, used for 3-way merge
/// so local edits on the receiving Mac are never overwritten (U8, U13).
/// Stores SHA-256 digests rather than full transcript or summary bodies so `syncMeetings`
/// never duplicates private meeting text.
public struct SyncLastAccepted: Codable, Equatable, Sendable {
    public struct Note: Codable, Equatable, Sendable {
        public var plaudID: String
        public var title: String
        public var start: String
        public var durationSeconds: Int
        public var transcriptStatus: String
        public var transcriptBodySHA256: String
        public var transcriptSHA256: String
        public var callApp: String?
    }

    public struct Summary: Codable, Equatable, Sendable {
        public var bodySHA256: String
        public var writtenAt: String
    }

    public struct Meeting: Codable, Equatable, Sendable {
        public var id: String
        public var calendarItemExternalID: String
        public var occurrenceStart: String
        public var calendarID: String
        public var calendarTitle: String
        public var title: String
        public var start: String
        public var end: String
        public var attendees: String
    }

    public struct NoteMeetingLink: Codable, Equatable, Sendable {
        public var meetingID: String
        public var link: String
    }

    public struct MeetingPerson: Codable, Equatable, Hashable, Sendable {
        public var personID: String
        public var declined: Bool
        public var organizer: Bool
    }

    public struct Person: Codable, Equatable, Hashable, Sendable {
        public var id: String
        public var email: String
        public var name: String
    }

    public struct Continuation: Codable, Equatable, Hashable, Sendable {
        public var recordingID: String
        public var offsetUS: Int64
        public var gapUS: Int64
    }

    /// Pre-existing local person name preserved during import alongside the latest incoming name
    /// from the meeting payload, so untouched local names are neither uploaded nor overwritten
    /// while genuine local renames or clears are detected and uploaded.
    public struct PreservedPersonName: Codable, Equatable, Sendable {
        public var local: String
        public var incoming: String

        public init(local: String, incoming: String) {
            self.local = local
            self.incoming = incoming
        }
    }

    public var note: Note
    public var manualTitle: String?
    public var summary: Summary?
    public var meeting: Meeting?
    public var noteMeeting: NoteMeetingLink?
    public var meetingPeople: [MeetingPerson]
    public var continuations: [Continuation]
    public var recordingContentSHA256: String?
    public var recordingAssignmentsSHA256: String?
    public var recordingTimelineSHA256: String? = nil
    public var recordingGroupAssignmentDigests: [String: String]?
    public var recordingLineEditDigests: [String]?
    public var recordingSourceLineEditDigests: [String]?
    public var recordingVoiceRejectionDigests: [String]?
    /// Last accepted display name per canonical local person ID, so renames on the origin Mac
    /// propagate to unmodified people on receiving Macs without overwriting local renames (U13).
    public var peopleNames: [String: String]?
    /// Last accepted `(id, email, name)` rows for foreign-account meetings so re-exporting
    /// preserves server `people` rows without ever reading home `AppDatabase.people` cards.
    public var people: [Person]? = nil
    /// Pre-existing local person names kept unapplied during import alongside the latest incoming
    /// name from the meeting payload (nil when none exist or in older rows).
    public var preservedPeopleNames: [String: PreservedPersonName]? = nil
    /// Person IDs with unsent manual name edits pending upload for this received meeting,
    /// mapped to the meeting's `dirtySeq` when marked so upload completion clears only marks
    /// covered by the uploaded revision (`seq <= startingDirtySeq`).
    public var pendingManualPeople: [String: Int64]? = nil
    /// Monotonic `syncDirtyPeople` versions already resolved as external/peer-won during import
    /// of this received meeting so a still-queued dirty-person entry neither re-dirties this
    /// meeting nor overrides its external-write export marker. Cleared once drained or superseded.
    public var settledDirtyPeopleVersions: [String: Int64]? = nil
    /// Highest accepted revision per writer (including ancestor baseWriter watermarks)
    /// so stale files from prior writers cannot roll back newer versions.
    public var seenRevisions: [String: Int64]
}

extension AppDatabase {
    public static let lastSyncAccountHashKey = "sync_last_account_hash"
    public static let archiveSyncAccountHashKey = "sync_archive_account_hash"
    /// Sentinel stored in `syncMeetings.accountHash` when a new recording starts with sync enabled
    /// before the current session's iCloud account is confirmed (offline launch, temporary outage,
    /// signed out, or immediately after toggle-on). Distinct from legacy empty `accountHash == ""`.
    public static let pendingSyncAccountHash = "pending-account"
    static let preservedPeopleNotesIndexKey = "sync_preserved_people_notes"
    static let pendingImportPeopleKey = "sync_pending_import_people"
    static let externalPersonNamesKey = "sync_external_person_names"
    static let dirtyPeopleMetaKey = "sync_dirty_people_meta"

    private struct DirtyPersonQueueEntry: Codable, Equatable, Sendable {
        var version: Int64
        var ownOnly: Bool
        /// Monotonic queue version of the latest MANUAL edit for this person (`nil` while `ownOnly == true`).
        /// External fills (calendar backfill, import) advance `version` without advancing `manualVersion`.
        var manualVersion: Int64? = nil
    }

    private struct DirtyPeopleQueueState: Codable, Equatable, Sendable {
        var nextVersion: Int64 = 0
        var entries: [String: DirtyPersonQueueEntry] = [:]
    }

    struct PendingImportPeopleState: Codable, Equatable, Sendable {
        var isReceived: Bool
        var peopleNames: [String: String]
        var preservedPeopleNames: [String: SyncLastAccepted.PreservedPersonName]?
        var manualEditDetected: Bool
        var manualEditPersonIDs: [String]? = nil
        var settledDirtyPeopleVersions: [String: Int64]? = nil
    }

    enum PersonNameChangeSource: Equatable, Sendable {
        /// Edited manually by the user on this Mac (UI, clear, Agent socket, MCP).
        case manual(newName: String)
        /// Deleted manually by the user (`deletePerson`).
        case manualDelete
        /// Updated automatically from a non-manual source (`ItemSyncStore`, another meeting import, calendar).
        case external(newName: String)
        /// Removed automatically (empty owner person row cleanup).
        case externalDelete
    }

    static func registerSyncMeetingsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v28-sync-meetings") { db in
            try db.execute(sql: """
                CREATE TABLE syncMeetings (
                    noteID TEXT PRIMARY KEY NOT NULL,
                    accountHash TEXT NOT NULL DEFAULT '',
                    origin TEXT NOT NULL CHECK(origin IN ('own','received')),
                    revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0),
                    writer TEXT NOT NULL DEFAULT '',
                    baseRevision INTEGER CHECK(baseRevision IS NULL OR baseRevision >= 0),
                    baseWriter TEXT,
                    contentSHA256 TEXT NOT NULL DEFAULT '',
                    format INTEGER NOT NULL DEFAULT 1 CHECK(format >= 1),
                    minReader INTEGER NOT NULL DEFAULT 1 CHECK(minReader >= 1),
                    stage TEXT NOT NULL DEFAULT 'pending'
                        CHECK(stage IN ('pending','uploading','audioPending','synced','quotaWait','needsUpdate','failed')),
                    deletedAt TEXT,
                    lastAccepted TEXT,
                    sortTime TEXT NOT NULL DEFAULT '',
                    updatedAt TEXT NOT NULL DEFAULT ''
                ) STRICT;
                CREATE INDEX syncMeetings_queue ON syncMeetings(stage, sortTime DESC, noteID);
                CREATE TABLE syncState (
                    key TEXT PRIMARY KEY NOT NULL,
                    value BLOB NOT NULL
                ) STRICT;
                """)
        }
        migrator.registerMigration("v29-sync-reset") { db in
            try db.execute(sql: """
                CREATE TABLE syncResetTombstones (
                    plaudID TEXT PRIMARY KEY NOT NULL
                ) STRICT;
                """)
        }
    }

    static func registerSyncAudioMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v31-sync-audio") { db in
            try db.execute(sql: """
                ALTER TABLE syncMeetings ADD COLUMN audioRefs TEXT NOT NULL DEFAULT '[]';
                CREATE TABLE syncAudioDeletions (
                    recordName TEXT PRIMARY KEY NOT NULL,
                    createdAt TEXT NOT NULL
                ) STRICT;
                """)
        }
    }

    static func registerSyncDirtyMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v32-sync-dirty") { db in
            try db.execute(sql: """
                ALTER TABLE syncMeetings ADD COLUMN dirtySeq INTEGER NOT NULL DEFAULT 0 CHECK(dirtySeq >= 0);
                ALTER TABLE syncMeetings ADD COLUMN dirtyAt TEXT;
                CREATE TABLE syncDirtyPeople (
                    personID TEXT PRIMARY KEY NOT NULL,
                    dirtyAt TEXT NOT NULL
                ) STRICT;
                """)
        }
    }

    static func registerSyncArchiveMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v33-sync-archive") { db in
            try db.execute(sql: """
                ALTER TABLE syncMeetings ADD COLUMN archive INTEGER NOT NULL DEFAULT 0 CHECK(archive IN (0, 1));
                CREATE INDEX syncMeetings_archive_queue ON syncMeetings(archive, stage, sortTime DESC, noteID);
                """)
            // Backfill account bindings for meetings split before RecordingEdits propagated
            // syncMeetings rows so a split child from another account can never enter the archive queue (AC9).
            let splitRows = try Row.fetchAll(db, sql: """
                SELECT source, target FROM recordingEdits WHERE kind = 'split'
                """)
            var parentByChild: [String: String] = [:]
            for row in splitRows {
                let source: String = row["source"]
                let target: String = row["target"]
                parentByChild[target] = source
            }
            if !parentByChild.isEmpty {
                let mergedTargets = Set(try String.fetchAll(db, sql: "SELECT target FROM recordingEdits WHERE kind = 'merge'"))
                let candidates = try Row.fetchAll(db, sql: """
                    SELECT id, plaudID, start FROM notes
                    WHERE plaudID GLOB '\(RecordingNote.globPattern)'
                      AND id NOT IN (SELECT noteID FROM syncMeetings)
                      AND plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                    """)
                for row in candidates {
                    guard let rawNoteID: String = row["id"],
                          let plaudID: String = row["plaudID"],
                          let recID = RecordingNote.recordingID(plaudID),
                          !mergedTargets.contains(recID.uuidString) else { continue }
                    var cursor = recID.uuidString
                    var visited: Set<String> = [cursor]
                    while let parentRec = parentByChild[cursor], visited.insert(parentRec).inserted {
                        guard let parentUUID = UUID(uuidString: parentRec) else { break }
                        let parentNoteID = RecordingNote.id(parentUUID)
                        if let parentSync = try Self.syncMeeting(parentNoteID, in: db),
                           !parentSync.accountHash.isEmpty {
                            let sortTime: String = row["start"]
                            try db.execute(sql: """
                                INSERT OR IGNORE INTO syncMeetings (
                                    noteID, accountHash, origin, revision, writer,
                                    baseRevision, baseWriter, contentSHA256, format, minReader,
                                    stage, deletedAt, lastAccepted, sortTime, updatedAt, audioRefs,
                                    dirtySeq, dirtyAt, archive
                                ) VALUES (?, ?, 'own', 0, '', NULL, NULL, '', ?, ?, 'pending', NULL, NULL, ?, ?, '[]', 0, NULL, ?)
                                """, arguments: [
                                    rawNoteID,
                                    parentSync.accountHash,
                                    SyncMeetingFormat.current,
                                    SyncMeetingFormat.legacy,
                                    sortTime,
                                    parentSync.updatedAt,
                                    parentSync.archive ? 1 : 0
                                ])
                            break
                        }
                        cursor = parentRec
                    }
                }
            }
        }
    }

    public func syncMeeting(_ noteID: UUID) throws -> SyncMeetingRecord? {
        try writer.read { try Self.syncMeeting(noteID, in: $0) }
    }

    static func syncMeeting(_ noteID: UUID, in db: Database) throws -> SyncMeetingRecord? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM syncMeetings WHERE noteID = ?",
                                         arguments: [noteID.uuidString]) else { return nil }
        return Self.decodeSyncMeeting(row)
    }

    public func isReceivedSyncMeeting(_ noteID: UUID) throws -> Bool {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT origin FROM syncMeetings WHERE noteID = ?",
                                arguments: [noteID.uuidString]) == SyncMeetingOrigin.received.rawValue
        }
    }

    func isReceivedSyncMeeting(_ noteID: UUID) async throws -> Bool {
        try await writer.read { db in
            try String.fetchOne(db, sql: "SELECT origin FROM syncMeetings WHERE noteID = ?",
                                arguments: [noteID.uuidString]) == SyncMeetingOrigin.received.rawValue
        }
    }

    /// Recording IDs of synced meetings received from other Macs (excluded from continuation joins).
    func receivedSyncRecordingIDs() async throws -> Set<UUID> {
        try await writer.read { db in
            let sources = try String.fetchAll(db, sql: """
                SELECT n.plaudID FROM notes n
                JOIN syncMeetings s ON s.noteID = n.id
                WHERE s.origin = 'received' AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                """)
            return Set(sources.compactMap(RecordingNote.recordingID))
        }
    }

    /// Pending meetings ordered newest first (U8).
    public func pendingSyncMeetings(limit: Int = 100) throws -> [SyncMeetingRecord] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM syncMeetings
                WHERE stage = 'pending'
                ORDER BY sortTime DESC, noteID ASC
                LIMIT ?
                """, arguments: [limit]).compactMap(Self.decodeSyncMeeting)
        }
    }

    /// Own closed and processed meetings (plus dirty received meetings when `includeReceived` is true)
    /// ready to upload for the confirmed account: non-archive meetings first, plus already-migrated
    /// archive meetings marked dirty by late edits, ordered newest first (U8, U9, R2, U14, U1).
    /// Never matches rows with an empty/unknown or pending `accountHash`.
    public func pendingUploadSyncMeetings(
        accountHash: String,
        limit: Int = 100,
        includeReceived: Bool = ItemSync.enabled
    ) async throws -> [SyncMeetingRecord] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        let originFilter = includeReceived
            ? "(s.origin = 'own' OR (s.origin = 'received' AND s.revision > 0 AND s.dirtyAt IS NOT NULL))"
            : "s.origin = 'own'"
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.* FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE \(originFilter)
                  AND s.accountHash = ?
                  AND s.deletedAt IS NULL
                  AND (s.archive = 0 OR (s.archive = 1 AND s.revision > 0 AND s.dirtyAt IS NOT NULL))
                  AND s.stage IN ('pending', 'uploading', 'quotaWait')
                  AND (n.transcriptStatus = 'ready' OR (NOT (n.plaudID GLOB '\(RecordingNote.globPattern)') AND n.transcriptStatus = 'none'))
                  AND n.plaudID <> ''
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                ORDER BY s.archive ASC, s.sortTime DESC, s.noteID ASC
                LIMIT ?
                """, arguments: [accountHash, limit]).compactMap(Self.decodeSyncMeeting)
        }
    }

    /// True if any non-archive (`archive = 0`) meeting for `accountHash` is awaiting text or audio upload (U1, AC1).
    public func hasPendingNewSyncMeetings(
        accountHash: String,
        includeReceived: Bool = ItemSync.enabled
    ) async throws -> Bool {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return false }
        let originFilter = includeReceived
            ? "(s.origin = 'own' OR (s.origin = 'received' AND s.revision > 0 AND s.dirtyAt IS NOT NULL))"
            : "s.origin = 'own'"
        return try await writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE \(originFilter)
                      AND s.accountHash = ?
                      AND s.deletedAt IS NULL
                      AND s.archive = 0
                      AND s.stage IN ('pending', 'uploading', 'audioPending', 'quotaWait')
                      AND (n.transcriptStatus = 'ready' OR (NOT (n.plaudID GLOB '\(RecordingNote.globPattern)') AND n.transcriptStatus = 'none'))
                      AND n.plaudID <> ''
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                )
                """, arguments: [accountHash]) == true
        }
    }

    /// Returns eligible archive meetings (already-queued `archive = 1` rows plus un-enqueued ready `local:*` notes
    /// and audio-less PLAUD cards with `ready`/`none` transcript status) ordered newest-first (`sortTime DESC, noteID ASC`),
    /// excluding deleted, edit-locked, merge-target, and `excludedNoteIDs` entries (U1, U6, AC1, AC4).
    public func nextArchiveSyncCandidates(
        accountHash: String,
        excluding excludedNoteIDs: Set<UUID> = [],
        limit: Int = 50
    ) async throws -> [ArchiveSyncCandidate] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        return try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT noteID, plaudID, sortTime, isExisting FROM (
                    SELECT s.noteID AS noteID, n.plaudID AS plaudID, s.sortTime AS sortTime, 1 AS isExisting
                    FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE s.origin = 'own'
                      AND s.accountHash = ?
                      AND s.deletedAt IS NULL
                      AND s.archive = 1
                      AND NOT (s.revision > 0 AND s.dirtyAt IS NOT NULL)
                      AND s.stage IN ('pending', 'uploading', 'audioPending', 'quotaWait')
                      AND n.plaudID <> ''
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                      AND (
                          (
                              n.plaudID GLOB '\(RecordingNote.globPattern)'
                              AND n.transcriptStatus = 'ready'
                              AND n.id NOT IN (SELECT cardID FROM recordingEditLocks)
                              AND substr(n.plaudID, \(RecordingNote.uuidStartIndex)) NOT IN (SELECT target FROM recordingEdits WHERE kind = 'merge')
                          )
                          OR (
                              NOT (n.plaudID GLOB '\(RecordingNote.globPattern)')
                              AND n.transcriptStatus IN ('ready', 'none')
                          )
                      )
                    UNION ALL
                    SELECT n.id AS noteID, n.plaudID AS plaudID, n.start AS sortTime, 0 AS isExisting
                    FROM notes n
                    WHERE n.plaudID <> ''
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                      AND n.id NOT IN (SELECT noteID FROM syncMeetings)
                      AND (
                          (
                              n.plaudID GLOB '\(RecordingNote.globPattern)'
                              AND n.transcriptStatus = 'ready'
                              AND n.id NOT IN (SELECT cardID FROM recordingEditLocks)
                              AND substr(n.plaudID, \(RecordingNote.uuidStartIndex)) NOT IN (SELECT target FROM recordingEdits WHERE kind = 'merge')
                          )
                          OR (
                              NOT (n.plaudID GLOB '\(RecordingNote.globPattern)')
                              AND n.transcriptStatus IN ('ready', 'none')
                          )
                      )
                )
                ORDER BY sortTime DESC, noteID ASC
                """, arguments: [accountHash])
            // Defense-in-depth for any un-enqueued split child whose ancestor belongs to a different account (AC9).
            var parentByChild: [String: String]?
            var result: [ArchiveSyncCandidate] = []
            result.reserveCapacity(min(limit, rows.count))
            for row in rows {
                guard result.count < limit else { break }
                guard let rawNoteID: String = row["noteID"],
                      let noteID = UUID(uuidString: rawNoteID),
                      !excludedNoteIDs.contains(noteID),
                      let plaudID: String = row["plaudID"] else { continue }
                let recordingID = RecordingNote.recordingID(plaudID)
                if plaudID.hasPrefix(RecordingNote.prefix) {
                    guard recordingID != nil else { continue }
                } else {
                    guard AppDatabase.noteID(for: plaudID) == noteID else { continue }
                }
                let sortTime: String = row["sortTime"]
                let isExisting: Int = row["isExisting"]
                if isExisting == 0, let recordingID {
                    if parentByChild == nil {
                        let splitRows = try Row.fetchAll(db, sql: "SELECT source, target FROM recordingEdits WHERE kind = 'split'")
                        var map: [String: String] = [:]
                        for splitRow in splitRows {
                            let source: String = splitRow["source"]
                            let target: String = splitRow["target"]
                            map[target] = source
                        }
                        parentByChild = map
                    }
                    if let map = parentByChild, !map.isEmpty {
                        var cursor = recordingID.uuidString
                        var visited: Set<String> = [cursor]
                        var foreignAccount = false
                        while let parentRec = map[cursor], visited.insert(parentRec).inserted {
                            guard let parentUUID = UUID(uuidString: parentRec) else { break }
                            if let parentSync = try Self.syncMeeting(RecordingNote.id(parentUUID), in: db),
                               !parentSync.accountHash.isEmpty {
                                foreignAccount = parentSync.accountHash != accountHash
                                break
                            }
                            cursor = parentRec
                        }
                        if foreignAccount { continue }
                    }
                }
                let existing = isExisting == 1 ? try Self.syncMeeting(noteID, in: db) : nil
                result.append(ArchiveSyncCandidate(
                    noteID: noteID,
                    recordingID: recordingID,
                    sortTime: sortTime,
                    existing: existing
                ))
            }
            return result
        }
    }

    /// Inserts an archive row into `syncMeetings` (`archive = true`, `stage = .pending`) if absent,
    /// returning the current row for `noteID` (U1).
    public func enqueueArchiveSyncMeeting(
        noteID: UUID,
        accountHash: String,
        sortTime: String,
        now: Date = Date()
    ) async throws -> SyncMeetingRecord {
        try await writer.write { db in
            if let existing = try Self.syncMeeting(noteID, in: db) {
                return existing
            }
            let record = SyncMeetingRecord(
                noteID: noteID,
                accountHash: accountHash,
                origin: .own,
                revision: 0,
                writer: "",
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: "",
                format: SyncMeetingFormat.current,
                minReader: SyncMeetingFormat.legacy,
                stage: .pending,
                deletedAt: nil,
                lastAccepted: nil,
                sortTime: sortTime,
                updatedAt: Self.timestamp(now),
                audioRefs: [],
                archive: true
            )
            try Self.saveSyncMeeting(record, in: db)
            return record
        }
    }

    /// Lightweight row for `requeueModifiedOwnAudioMeetings`: joins `parts_digest` in one query
    /// and skips decoding the large `lastAccepted` and `audioRefs` JSON blobs on unchanged passes.
    public struct SyncedOwnAudioDigestEntry: Equatable, Sendable {
        public let noteID: UUID
        public let recordingID: UUID
        public let revision: Int64
        public let writer: String
        public let archive: Bool
        public let storedPartsDigest: String?
    }

    /// Lightweight row for `performAudioDownloads`: includes `recordingID` directly and skips
    /// decoding `lastAccepted` JSON when scanning already-downloaded pages.
    public struct SyncMeetingAudioDownloadEntry: Equatable, Sendable {
        public let noteID: UUID
        public let recordingID: UUID
        public let accountHash: String
        public let origin: SyncMeetingOrigin
        public let writer: String
        public let archive: Bool
        public let sortTime: String
        public let audioRefs: [SyncAudioRef]
    }

    /// Synced audio meetings for `accountHash` with their stored `parts_digest` values fetched
    /// in a single SQLite read (zero JSON decoding).
    public func syncedOwnAudioDigestEntries(
        accountHash: String,
        includeReceived: Bool = false
    ) async throws -> [SyncedOwnAudioDigestEntry] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        let originFilter = includeReceived
            ? "(s.origin = 'own' OR (s.origin = 'received' AND s.revision > 0))"
            : "s.origin = 'own'"
        return try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.noteID, n.plaudID AS notePlaudID, s.revision, s.writer, s.archive,
                       st.value AS partsDigest
                FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                LEFT JOIN syncState st ON st.key = 'parts_digest:' || s.noteID
                WHERE \(originFilter)
                  AND s.accountHash = ?
                  AND s.stage = 'synced'
                  AND s.deletedAt IS NULL
                  AND n.transcriptStatus = 'ready'
                  AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                  AND n.id NOT IN (SELECT cardID FROM recordingEditLocks)
                """, arguments: [accountHash])
            return rows.compactMap { row in
                guard let rawNoteID: String = row["noteID"],
                      let noteID = UUID(uuidString: rawNoteID),
                      let plaudID: String = row["notePlaudID"],
                      let recordingID = RecordingNote.recordingID(plaudID) else { return nil }
                let digestData: Data? = row["partsDigest"]
                let digest = digestData.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
                let archiveFlag: Int = row["archive"] ?? 0
                return SyncedOwnAudioDigestEntry(
                    noteID: noteID,
                    recordingID: recordingID,
                    revision: row["revision"],
                    writer: row["writer"],
                    archive: archiveFlag != 0,
                    storedPartsDigest: digest
                )
            }
        }
    }

    /// Recording IDs of synced own archive meetings (`origin = 'own'`, `archive = 1`, `stage = 'synced'`).
    public func syncedOwnArchiveRecordingIDs() async throws -> [UUID] {
        try await writer.read { db in
            let plaudIDs = try String.fetchAll(db, sql: """
                SELECT n.plaudID FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE s.origin = 'own'
                  AND s.archive = 1
                  AND s.stage = 'synced'
                  AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                """)
            return plaudIDs.compactMap(RecordingNote.recordingID)
        }
    }

    /// Single-transaction read for `recordingBecameReady`: fetches `syncMeetings`, `notes.plaudID`,
    /// `parts_digest`, and `recording_digest` together.
    public func syncMeetingWithReadyDigests(
        _ noteID: UUID
    ) throws -> (record: SyncMeetingRecord, recordingID: UUID?, partsDigest: String?, recordingDigest: String?)? {
        try writer.read { db in
            let key = noteID.uuidString
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.*, n.plaudID AS notePlaudID,
                       pd.value AS partsDigest,
                       rd.value AS recordingDigest
                FROM syncMeetings s
                LEFT JOIN notes n ON n.id = s.noteID
                LEFT JOIN syncState pd ON pd.key = ?
                LEFT JOIN syncState rd ON rd.key = ?
                WHERE s.noteID = ?
                """, arguments: ["parts_digest:\(key)", "recording_digest:\(key)", key]),
                  let record = Self.decodeSyncMeeting(row) else {
                return nil
            }
            let plaudID: String? = row["notePlaudID"]
            let recordingID = plaudID.flatMap(RecordingNote.recordingID)
            let partsData: Data? = row["partsDigest"]
            let partsDigest = partsData.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
            let recData: Data? = row["recordingDigest"]
            let recDigest = recData.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
            return (record, recordingID, partsDigest, recDigest)
        }
    }

    /// Synced audio meetings for `accountHash` (used for metadata-only detection of `parts` edits, U6, U9).
    public func syncedOwnAudioSyncMeetings(
        accountHash: String,
        includeReceived: Bool = false
    ) async throws -> [(record: SyncMeetingRecord, recordingID: UUID)] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        let originFilter = includeReceived
            ? "(s.origin = 'own' OR (s.origin = 'received' AND s.revision > 0))"
            : "s.origin = 'own'"
        return try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.*, n.plaudID AS notePlaudID FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE \(originFilter)
                  AND s.accountHash = ?
                  AND s.stage = 'synced'
                  AND s.deletedAt IS NULL
                  AND n.transcriptStatus = 'ready'
                  AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                  AND n.id NOT IN (SELECT cardID FROM recordingEditLocks)
                """, arguments: [accountHash])
            return rows.compactMap { row in
                guard let record = Self.decodeSyncMeeting(row),
                      let plaudID: String = row["notePlaudID"],
                      let recordingID = RecordingNote.recordingID(plaudID) else { return nil }
                return (record, recordingID)
            }
        }
    }

    /// Claims own recordings queued while the session account was not yet confirmed
    /// (`accountHash == pendingSyncAccountHash`) for the first confirmed account.
    /// Never modifies rows already bound to another account or legacy pre-update rows (`accountHash == ""`).
    @discardableResult
    public func claimPendingAccountSyncMeetings(
        for accountHash: String,
        now: Date = Date()
    ) async throws -> Int {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return 0 }
        return try await writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET accountHash = ?, updatedAt = ?
                WHERE origin = 'own' AND accountHash = ?
                """, arguments: [accountHash, Self.timestamp(now), Self.pendingSyncAccountHash])
            return db.changesCount
        }
    }

    /// Pending split-part retirement tombstones awaiting upload to iCloud (U9, AC2, AC3).
    public func pendingRetirementTombstones(
        accountHash: String,
        limit: Int = 100
    ) async throws -> [SyncMeetingRecord] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM syncMeetings
                WHERE origin = 'own'
                  AND accountHash = ?
                  AND deletedAt IS NOT NULL
                  AND minReader >= ?
                  AND stage IN ('pending', 'uploading', 'quotaWait')
                ORDER BY updatedAt ASC, noteID ASC
                LIMIT ?
                """, arguments: [accountHash, SyncMeetingFormat.receivedEditMinReader, limit]).compactMap(Self.decodeSyncMeeting)
        }
    }

    /// Own non-archive meetings (plus edited received meetings when `includeReceived` is true)
    /// for the confirmed account whose text is uploaded and whose audio tracks await
    /// packing/upload/readback (U10, U14, U1, U9). Ignores empty and `pending-account` rows.
    public func pendingAudioUploadSyncMeetings(
        accountHash: String,
        after cursor: (sortTime: String, noteID: UUID)? = nil,
        limit: Int = 100,
        includeReceived: Bool = ItemSync.enabled
    ) async throws -> [SyncMeetingRecord] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        let originFilter = includeReceived
            ? "(s.origin = 'own' OR (s.origin = 'received' AND s.revision > 0))"
            : "s.origin = 'own'"
        return try await writer.read { db in
            if let cursor {
                return try Row.fetchAll(db, sql: """
                    SELECT s.* FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE \(originFilter)
                      AND s.accountHash = ?
                      AND s.archive = 0
                      AND s.stage = 'audioPending'
                      AND n.transcriptStatus = 'ready'
                      AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                      AND (s.sortTime < ? OR (s.sortTime = ? AND s.noteID > ?))
                    ORDER BY s.sortTime DESC, s.noteID ASC
                    LIMIT ?
                    """, arguments: [accountHash, cursor.sortTime, cursor.sortTime, cursor.noteID.uuidString, limit]).compactMap(Self.decodeSyncMeeting)
            }
            return try Row.fetchAll(db, sql: """
                SELECT s.* FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE \(originFilter)
                  AND s.accountHash = ?
                  AND s.archive = 0
                  AND s.stage = 'audioPending'
                  AND n.transcriptStatus = 'ready'
                  AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                ORDER BY s.sortTime DESC, s.noteID ASC
                LIMIT ?
                """, arguments: [accountHash, limit]).compactMap(Self.decodeSyncMeeting)
        }
    }

    /// Lightweight page query for `performAudioDownloads`: avoids decoding `lastAccepted` JSON and
    /// includes `recordingID` directly.
    public func receivedSyncMeetingsWithAudioPage(
        accountHash: String,
        after cursor: (sortTime: String, noteID: UUID)? = nil,
        limit: Int = 100,
        includeOwnRemoteAudio: Bool = ItemSync.enabled
    ) async throws -> [SyncMeetingAudioDownloadEntry] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        let originFilter = includeOwnRemoteAudio
            ? "(s.origin = 'received' OR s.origin = 'own') AND s.stage = 'synced' AND s.dirtyAt IS NULL AND s.deletedAt IS NULL"
            : "s.origin = 'received' AND s.stage = 'synced' AND s.dirtyAt IS NULL AND s.deletedAt IS NULL"
        return try await writer.read { db in
            let rows: [Row]
            if let cursor {
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.noteID, s.accountHash, s.origin, s.writer, s.archive, s.sortTime, s.audioRefs,
                           n.plaudID AS notePlaudID
                    FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE \(originFilter)
                      AND s.accountHash = ?
                      AND s.audioRefs <> '[]'
                      AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                      AND (s.sortTime < ? OR (s.sortTime = ? AND s.noteID > ?))
                    ORDER BY s.sortTime DESC, s.noteID ASC
                    LIMIT ?
                    """, arguments: [accountHash, cursor.sortTime, cursor.sortTime, cursor.noteID.uuidString, limit])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT s.noteID, s.accountHash, s.origin, s.writer, s.archive, s.sortTime, s.audioRefs,
                           n.plaudID AS notePlaudID
                    FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE \(originFilter)
                      AND s.accountHash = ?
                      AND s.audioRefs <> '[]'
                      AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                    ORDER BY s.sortTime DESC, s.noteID ASC
                    LIMIT ?
                    """, arguments: [accountHash, limit])
            }
            return rows.compactMap { row in
                guard let rawNoteID: String = row["noteID"],
                      let noteID = UUID(uuidString: rawNoteID),
                      let plaudID: String = row["notePlaudID"],
                      let recordingID = RecordingNote.recordingID(plaudID),
                      let origin = SyncMeetingOrigin(rawValue: row["origin"]) else { return nil }
                let audioText: String? = row["audioRefs"]
                let audioRefs = audioText.flatMap { text in
                    try? JSONDecoder().decode([SyncAudioRef].self, from: Data(text.utf8))
                } ?? []
                let archiveFlag: Int = row["archive"] ?? 0
                return SyncMeetingAudioDownloadEntry(
                    noteID: noteID,
                    recordingID: recordingID,
                    accountHash: row["accountHash"],
                    origin: origin,
                    writer: row["writer"],
                    archive: archiveFlag != 0,
                    sortTime: row["sortTime"],
                    audioRefs: audioRefs
                )
            }
        }
    }

    /// Meetings for the confirmed account with advertised remote `Audio` records, ordered newest first (R4, U10, U14, U9).
    /// When `includeOwnRemoteAudio` is true (K2), also includes synced `.own` meetings so the origin Mac downloads
    /// updated audio after a peer Mac trims or splits its recording (AC1).
    public func receivedSyncMeetingsWithAudio(
        accountHash: String,
        after cursor: (sortTime: String, noteID: UUID)? = nil,
        limit: Int = 100,
        includeOwnRemoteAudio: Bool = ItemSync.enabled
    ) async throws -> [SyncMeetingRecord] {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return [] }
        // Only download audio for meetings whose local edits are already synced (never overwrite
        // locally trimmed/split audio waiting in the coalesce/upload queue, P1 #1).
        let originFilter = includeOwnRemoteAudio
            ? "(s.origin = 'received' OR s.origin = 'own') AND s.stage = 'synced' AND s.dirtyAt IS NULL AND s.deletedAt IS NULL"
            : "s.origin = 'received' AND s.stage = 'synced' AND s.dirtyAt IS NULL AND s.deletedAt IS NULL"
        return try await writer.read { db in
            if let cursor {
                return try Row.fetchAll(db, sql: """
                    SELECT s.* FROM syncMeetings s
                    JOIN notes n ON n.id = s.noteID
                    WHERE \(originFilter)
                      AND s.accountHash = ?
                      AND s.audioRefs <> '[]'
                      AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                      AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                      AND (s.sortTime < ? OR (s.sortTime = ? AND s.noteID > ?))
                    ORDER BY s.sortTime DESC, s.noteID ASC
                    LIMIT ?
                    """, arguments: [accountHash, cursor.sortTime, cursor.sortTime, cursor.noteID.uuidString, limit]).compactMap(Self.decodeSyncMeeting)
            }
            return try Row.fetchAll(db, sql: """
                SELECT s.* FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE \(originFilter)
                  AND s.accountHash = ?
                  AND s.audioRefs <> '[]'
                  AND n.plaudID GLOB '\(RecordingNote.globPattern)'
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                ORDER BY s.sortTime DESC, s.noteID ASC
                LIMIT ?
                """, arguments: [accountHash, limit]).compactMap(Self.decodeSyncMeeting)
        }
    }

    /// Marks a split second part for tombstone retirement (U9, AC2, AC3, P2 #9):
    /// if the part was already published (`revision > 0`) or its first upload is currently in flight
    /// (`stage == .uploading`), converts its `syncMeetings` row into a pending retirement tombstone;
    /// otherwise deletes the never-uploaded `syncMeetings` row cleanly.
    @discardableResult
    static func markSplitPartRetired(
        _ noteID: UUID,
        stamp: String,
        receivedMeetingEditsEnabled: Bool,
        in db: Database
    ) throws -> Bool {
        if receivedMeetingEditsEnabled,
           let existing = try Self.syncMeeting(noteID, in: db),
           (existing.revision > 0 || existing.stage == .uploading),
           !existing.accountHash.isEmpty {
            let retired = SyncMeetingRecord(
                noteID: noteID,
                accountHash: existing.accountHash,
                origin: .own,
                revision: existing.revision,
                writer: existing.writer,
                baseRevision: existing.baseRevision,
                baseWriter: existing.baseWriter,
                contentSHA256: "",
                format: SyncMeetingFormat.current,
                minReader: max(SyncMeetingFormat.receivedEditMinReader, existing.minReader),
                stage: .pending,
                deletedAt: stamp,
                lastAccepted: existing.lastAccepted,
                sortTime: existing.sortTime,
                updatedAt: stamp,
                audioRefs: existing.audioRefs,
                archive: false,
                dirtySeq: existing.dirtySeq + 1,
                dirtyAt: nil
            )
            try Self.saveSyncMeeting(retired, in: db)
            return true
        }
        try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID = ?", arguments: [noteID.uuidString])
        try Self.updatePreservedPeopleIndex(noteID: noteID.uuidString, personIDs: [], in: db)
        try Self.removePendingImportPeopleStates(forNoteIDs: [noteID.uuidString], in: db)
        return false
    }

    /// Persists the updated sync record and atomically enqueues any superseded `Audio` records for deletion (U10).
    /// When `startingDirtySeq` is supplied, preserves `.pending` and the latest `dirtySeq`/`dirtyAt` if new edits
    /// arrived concurrently while this upload was in flight. Returns `true` when newer dirty edits remain pending.
    @discardableResult
    public func saveSyncMeetingAfterUpload(
        _ record: SyncMeetingRecord,
        startingDirtySeq: Int64,
        enqueueAudioDeletions recordNames: [String],
        now: Date = Date()
    ) async throws -> Bool {
        let timestamp = Self.timestamp(now)
        return try await writer.write { db in
            let current = try Self.syncMeeting(record.noteID, in: db)
            // P2 #9: If the split second part was retired/undone while its first upload was in flight,
            // preserve the retirement tombstone (`deletedAt != nil`, `stage = .pending`, `minReader >= 2`)
            // while recording the just-saved server revision so the next pass immediately retires it in cloud.
            if let current, let retiredAt = current.deletedAt, !retiredAt.isEmpty {
                let tombstone = SyncMeetingRecord(
                    noteID: record.noteID,
                    accountHash: record.accountHash,
                    origin: .own,
                    revision: record.revision,
                    writer: record.writer,
                    baseRevision: record.baseRevision,
                    baseWriter: record.baseWriter,
                    contentSHA256: "",
                    format: SyncMeetingFormat.current,
                    minReader: max(SyncMeetingFormat.receivedEditMinReader, current.minReader, record.minReader),
                    stage: .pending,
                    deletedAt: retiredAt,
                    lastAccepted: current.lastAccepted ?? record.lastAccepted,
                    sortTime: current.sortTime.isEmpty ? record.sortTime : current.sortTime,
                    updatedAt: timestamp,
                    audioRefs: record.audioRefs,
                    archive: false,
                    dirtySeq: max(current.dirtySeq, startingDirtySeq + 1),
                    dirtyAt: nil
                )
                try Self.saveSyncMeeting(tombstone, in: db)
                let kept = Set(tombstone.audioRefs.map(\.recordName))
                for name in recordNames where !name.isEmpty && !kept.contains(name) {
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO syncAudioDeletions(recordName, createdAt)
                        VALUES (?, ?)
                        """, arguments: [name, timestamp])
                }
                return true
            }
            let hasConcurrentEdit = (current?.dirtySeq ?? startingDirtySeq) > startingDirtySeq
            var effectiveLastAccepted = record.lastAccepted
            if var accepted = effectiveLastAccepted {
                var adjusted = false
                if var preserved = accepted.preservedPeopleNames, !preserved.isEmpty {
                    var names = accepted.peopleNames ?? [:]
                    var preservedAdjusted = false
                    for (personID, pair) in preserved {
                        if let currentPair = current?.lastAccepted?.preservedPeopleNames?[personID] {
                            if currentPair.local != pair.local {
                                preserved[personID] = SyncLastAccepted.PreservedPersonName(
                                    local: currentPair.local,
                                    incoming: pair.incoming
                                )
                                preservedAdjusted = true
                            }
                        } else {
                            preserved.removeValue(forKey: personID)
                            names[personID] = pair.incoming
                            preservedAdjusted = true
                        }
                    }
                    if preservedAdjusted {
                        accepted.preservedPeopleNames = preserved.isEmpty ? nil : preserved
                        accepted.peopleNames = names
                        adjusted = true
                    }
                }
                // Clear per-meeting unsent manual marks covered by this upload (`seq <= startingDirtySeq`);
                // preserve only marks recorded concurrently while the upload was in flight.
                var nextPendingManual: [String: Int64]? = nil
                if hasConcurrentEdit, let currentPending = current?.lastAccepted?.pendingManualPeople {
                    let remaining = currentPending.filter { $0.value > startingDirtySeq }
                    if !remaining.isEmpty {
                        nextPendingManual = remaining
                    }
                }
                if accepted.pendingManualPeople != nextPendingManual {
                    accepted.pendingManualPeople = nextPendingManual
                    adjusted = true
                }
                // Retain settled dirty-people versions only for entries still queued at `<= settled`.
                var nextSettled: [String: Int64]? = nil
                if let currentSettled = current?.lastAccepted?.settledDirtyPeopleVersions, !currentSettled.isEmpty {
                    let activeDirtyVersions = try Self.manualDirtyPersonVersions(in: db)
                    let retained = currentSettled.filter { personID, settledVer in
                        guard let activeVer = activeDirtyVersions[personID] else { return false }
                        return activeVer <= settledVer
                    }
                    if !retained.isEmpty {
                        nextSettled = retained
                    }
                }
                if accepted.settledDirtyPeopleVersions != nextSettled {
                    accepted.settledDirtyPeopleVersions = nextSettled
                    adjusted = true
                }
                if adjusted {
                    effectiveLastAccepted = accepted
                }
            }
            let stage: SyncMeetingStage = (hasConcurrentEdit && record.stage != .needsUpdate) ? .pending : record.stage
            let dirtySeq = current?.dirtySeq ?? startingDirtySeq
            let dirtyAt: String? = hasConcurrentEdit ? (current?.dirtyAt ?? timestamp) : nil
            let nextRecord = SyncMeetingRecord(
                noteID: record.noteID,
                accountHash: record.accountHash,
                origin: record.origin,
                revision: record.revision,
                writer: record.writer,
                baseRevision: record.baseRevision,
                baseWriter: record.baseWriter,
                contentSHA256: record.contentSHA256,
                format: record.format,
                minReader: record.minReader,
                stage: stage,
                deletedAt: record.deletedAt,
                lastAccepted: effectiveLastAccepted,
                sortTime: record.sortTime,
                updatedAt: timestamp,
                audioRefs: record.audioRefs,
                archive: record.archive,
                dirtySeq: dirtySeq,
                dirtyAt: dirtyAt
            )
            try Self.saveSyncMeeting(nextRecord, in: db)
            let kept = nextRecord.deletedAt == nil ? Set(nextRecord.audioRefs.map(\.recordName)) : []
            for name in recordNames where !name.isEmpty && !kept.contains(name) {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO syncAudioDeletions(recordName, createdAt)
                    VALUES (?, ?)
                    """, arguments: [name, timestamp])
            }
            return hasConcurrentEdit
        }
    }

    /// Persists the updated sync record and atomically enqueues any superseded `Audio` records for deletion (U10).
    public func saveSyncMeeting(
        _ record: SyncMeetingRecord,
        enqueueAudioDeletions recordNames: [String],
        now: Date = Date()
    ) async throws {
        let timestamp = Self.timestamp(now)
        try await writer.write { db in
            try Self.saveSyncMeeting(record, in: db)
            let kept = record.deletedAt == nil ? Set(record.audioRefs.map(\.recordName)) : []
            for name in recordNames where !name.isEmpty && !kept.contains(name) {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO syncAudioDeletions(recordName, createdAt)
                    VALUES (?, ?)
                    """, arguments: [name, timestamp])
            }
        }
    }

    /// Shared dirty update for synced meetings matching `whereClause`, keeping the earliest `dirtyAt`.
    /// When `includeReceived` is false (default when `ItemSync.enabled == false`), only `origin = 'own'`
    /// meetings are marked dirty (K1/U15). When true, received meetings with `revision > 0` are also
    /// marked dirty so speaker/name edits propagate with raised `minReader` (U9).
    @discardableResult
    private static func markSyncMeetingsDirty(
        whereClause: String,
        filterArgument: String,
        dirtyAt dirtyAtTimestamp: String,
        now: Date,
        includeReceived: Bool = false,
        manualPersonID: String? = nil,
        in db: Database
    ) throws -> Bool {
        let stamp = Self.timestamp(now)
        let originClause = includeReceived
            ? "(origin = 'own' OR (origin = 'received' AND revision > 0))"
            : "origin = 'own'"
        try db.execute(sql: """
            UPDATE syncMeetings
            SET stage = CASE
                    WHEN revision > 0 AND stage IN ('synced', 'audioPending', 'failed', 'quotaWait') THEN 'pending'
                    ELSE stage
                END,
                dirtySeq = dirtySeq + 1,
                dirtyAt = CASE
                    WHEN revision > 0 THEN CASE
                        WHEN dirtyAt IS NULL OR ? < dirtyAt THEN ?
                        ELSE dirtyAt
                    END
                    ELSE dirtyAt
                END,
                updatedAt = ?
            WHERE \(originClause)
              AND accountHash <> ''
              AND deletedAt IS NULL
              AND stage <> 'needsUpdate'
              AND NOT (
                  archive = 1
                  AND writer <> ''
                  AND EXISTS (
                      SELECT 1 FROM syncState
                      WHERE key = 'sync_writer_id'
                        AND CAST(value AS TEXT) <> ''
                        AND CAST(value AS TEXT) <> writer
                  )
              )
              AND \(whereClause)
            """, arguments: [dirtyAtTimestamp, dirtyAtTimestamp, stamp, filterArgument])
        let changed = db.changesCount > 0
        if changed, includeReceived, let manualPersonID {
            let rows = try Row.fetchAll(db, sql: """
                SELECT noteID, dirtySeq, lastAccepted
                FROM syncMeetings
                WHERE origin = 'received'
                  AND revision > 0
                  AND accountHash <> ''
                  AND deletedAt IS NULL
                  AND stage <> 'needsUpdate'
                  AND NOT (
                      archive = 1
                      AND writer <> ''
                      AND EXISTS (
                          SELECT 1 FROM syncState
                          WHERE key = 'sync_writer_id'
                            AND CAST(value AS TEXT) <> ''
                            AND CAST(value AS TEXT) <> writer
                      )
                  )
                  AND \(whereClause)
                """, arguments: [filterArgument])
            if !rows.isEmpty {
                let decoder = JSONDecoder()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                for row in rows {
                    guard let noteID: String = row["noteID"],
                          let dirtySeq: Int64 = row["dirtySeq"],
                          let text: String = row["lastAccepted"],
                          var accepted = try? decoder.decode(SyncLastAccepted.self, from: Data(text.utf8)) else {
                        continue
                    }
                    var pendingManual = accepted.pendingManualPeople ?? [:]
                    pendingManual[manualPersonID] = dirtySeq
                    accepted.pendingManualPeople = pendingManual
                    let updatedJSON = String(decoding: try encoder.encode(accepted), as: UTF8.self)
                    try db.execute(
                        sql: "UPDATE syncMeetings SET lastAccepted = ? WHERE noteID = ?",
                        arguments: [updatedJSON, noteID]
                    )
                }
            }
        }
        return changed
    }

    /// Marks an existing own synced meeting dirty so edits coalesce and re-upload (R5, U6).
    /// Pre-sync meetings (absent from `syncMeetings`) and received meetings are never marked.
    @discardableResult
    static func markOwnSyncMeetingDirty(_ noteID: UUID, at date: Date, in db: Database) throws -> Bool {
        try markSyncMeetingsDirty(
            whereClause: "noteID = ?",
            filterArgument: noteID.uuidString,
            dirtyAt: Self.timestamp(date),
            now: date,
            includeReceived: false,
            in: db
        )
    }

    @discardableResult
    static func markSyncMeetingDirty(_ noteID: UUID, at date: Date, includeReceived: Bool, in db: Database) throws -> Bool {
        try markSyncMeetingsDirty(
            whereClause: "noteID = ?",
            filterArgument: noteID.uuidString,
            dirtyAt: Self.timestamp(date),
            now: date,
            includeReceived: includeReceived,
            in: db
        )
    }

    /// Marks an existing own synced meeting dirty using the earliest of its current `dirtyAt` and `dirtyAtTimestamp`.
    @discardableResult
    static func markOwnSyncMeetingDirty(_ noteID: UUID, dirtyAt dirtyAtTimestamp: String, now: Date, in db: Database) throws -> Bool {
        try markSyncMeetingsDirty(
            whereClause: "noteID = ?",
            filterArgument: noteID.uuidString,
            dirtyAt: dirtyAtTimestamp,
            now: now,
            includeReceived: false,
            in: db
        )
    }

    /// Marks an existing own synced meeting dirty and notifies `CloudSyncService` after commit.
    @discardableResult
    public func markOwnSyncMeetingDirty(_ noteID: UUID, at date: Date? = nil) async throws -> Bool {
        try await markSyncMeetingDirty(noteID, at: date, includeReceived: false)
    }

    /// Marks an existing synced meeting dirty (optionally including received meetings when `includeReceived`
    /// is true, U9/U15) and notifies `CloudSyncService` after commit.
    @discardableResult
    public func markSyncMeetingDirty(_ noteID: UUID, at date: Date? = nil, includeReceived: Bool = ItemSync.enabled) async throws -> Bool {
        let effectiveDate = date ?? syncClock()
        let changed = try await writer.write { db in
            try Self.markSyncMeetingsDirty(
                whereClause: "noteID = ?",
                filterArgument: noteID.uuidString,
                dirtyAt: Self.timestamp(effectiveDate),
                now: effectiveDate,
                includeReceived: includeReceived,
                in: db
            )
        }
        if changed { notifySyncDirty() }
        return changed
    }

    @discardableResult
    func markOwnSyncMeetingDirty(_ noteID: UUID, dirtyAt dirtyAtTimestamp: String, now: Date? = nil) async throws -> Bool {
        try await markSyncMeetingDirty(noteID, dirtyAt: dirtyAtTimestamp, now: now, includeReceived: false)
    }

    @discardableResult
    func markSyncMeetingDirty(
        _ noteID: UUID,
        dirtyAt dirtyAtTimestamp: String,
        now: Date? = nil,
        includeReceived: Bool = ItemSync.enabled,
        manualPersonID: String? = nil
    ) async throws -> Bool {
        let effectiveDate = now ?? syncClock()
        return try await writer.write { db in
            try Self.markSyncMeetingsDirty(
                whereClause: "noteID = ?",
                filterArgument: noteID.uuidString,
                dirtyAt: dirtyAtTimestamp,
                now: effectiveDate,
                includeReceived: includeReceived,
                manualPersonID: manualPersonID,
                in: db
            )
        }
    }

    /// Atomically verifies `expectedVersion`, marks all eligible recording and calendar-linked
    /// sync meetings dirty for `personID`, clears settled dirty versions on skipped received meetings,
    /// and removes `personID` from `syncDirtyPeople` in ONE SQLite transaction.
    /// Returns `.versionChanged` (without mutating meetings or removing the queue entry) if a
    /// concurrent write bumped `syncDirtyPeople`'s version after it was read.
    enum DirtyPersonDrainCommitResult: Equatable, Sendable {
        case removed
        case versionChanged
    }

    func completeDirtyPersonDrain(
        personID: UUID,
        expectedVersion: Int64,
        manualVersion: Int64?,
        dirtyAt dirtyAtTimestamp: String,
        recordingNoteIDs: [UUID],
        receivedMeetingEditsEnabled: Bool,
        localWriter: String?,
        excludedForeignHomeAccount: String? = nil,
        now: Date? = nil
    ) async throws -> DirtyPersonDrainCommitResult {
        let effectiveDate = now ?? syncClock()
        let personKey = personID.uuidString
        return try await writer.write { db in
            var queueState = try Self.loadDirtyPeopleQueueState(in: db)
            let currentVersion = queueState.entries[personKey]?.version ?? 0
            guard currentVersion == expectedVersion else {
                return .versionChanged
            }
            let allowReceivedForEntry = receivedMeetingEditsEnabled && manualVersion != nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            func clearSettledVersion(on noteID: UUID, record existing: SyncMeetingRecord) throws {
                guard var accepted = existing.lastAccepted,
                      var settled = accepted.settledDirtyPeopleVersions,
                      settled.removeValue(forKey: personKey) != nil else {
                    return
                }
                accepted.settledDirtyPeopleVersions = settled.isEmpty ? nil : settled
                let updatedJSON = String(decoding: try encoder.encode(accepted), as: UTF8.self)
                try db.execute(
                    sql: "UPDATE syncMeetings SET lastAccepted = ? WHERE noteID = ?",
                    arguments: [updatedJSON, noteID.uuidString]
                )
            }

            var processedNoteIDs = Set<UUID>()
            for noteID in recordingNoteIDs where processedNoteIDs.insert(noteID).inserted {
                guard let sync = try Self.syncMeeting(noteID, in: db),
                      !sync.accountHash.isEmpty,
                      !Self.isForeignMeetingAccount(sync.accountHash, homeAccount: excludedForeignHomeAccount),
                      sync.stage != .needsUpdate,
                      !(sync.archive && !sync.writer.isEmpty && sync.writer != localWriter) else {
                    continue
                }
                let isSettledForEntry: Bool
                if sync.origin == .received, let manualVersion {
                    isSettledForEntry = (sync.lastAccepted?.settledDirtyPeopleVersions?[personKey] ?? -1) >= manualVersion
                } else {
                    isSettledForEntry = false
                }
                let allowReceivedForSync = allowReceivedForEntry && !isSettledForEntry
                if sync.origin == .own || (allowReceivedForSync && sync.origin == .received && sync.revision > 0) {
                    _ = try Self.markSyncMeetingsDirty(
                        whereClause: "noteID = ?",
                        filterArgument: noteID.uuidString,
                        dirtyAt: dirtyAtTimestamp,
                        now: effectiveDate,
                        includeReceived: allowReceivedForSync,
                        manualPersonID: allowReceivedForSync ? personKey : nil,
                        in: db
                    )
                }
                if isSettledForEntry {
                    try clearSettledVersion(on: noteID, record: sync)
                }
            }

            if allowReceivedForEntry {
                let calendarNoteIDs = try String.fetchAll(db, sql: """
                    SELECT DISTINCT nm.noteID
                    FROM noteMeetings nm
                    JOIN meetingPeople mp ON mp.meetingID = nm.meetingID
                    WHERE mp.personID = ?
                    """, arguments: [personKey])
                for rawNoteID in calendarNoteIDs {
                    guard let noteUUID = UUID(uuidString: rawNoteID),
                          processedNoteIDs.insert(noteUUID).inserted,
                          let existing = try Self.syncMeeting(noteUUID, in: db),
                          !existing.accountHash.isEmpty,
                          !Self.isForeignMeetingAccount(existing.accountHash, homeAccount: excludedForeignHomeAccount),
                          existing.stage != .needsUpdate,
                          !(existing.archive && !existing.writer.isEmpty && existing.writer != localWriter) else {
                        continue
                    }
                    let isSettledForEntry: Bool
                    if existing.origin == .received, let manualVersion {
                        isSettledForEntry = (existing.lastAccepted?.settledDirtyPeopleVersions?[personKey] ?? -1) >= manualVersion
                    } else {
                        isSettledForEntry = false
                    }
                    let includeReceivedForRow = !isSettledForEntry
                    if existing.origin == .own || (includeReceivedForRow && existing.origin == .received && existing.revision > 0) {
                        _ = try Self.markSyncMeetingsDirty(
                            whereClause: "noteID = ?",
                            filterArgument: rawNoteID,
                            dirtyAt: dirtyAtTimestamp,
                            now: effectiveDate,
                            includeReceived: includeReceivedForRow,
                            manualPersonID: includeReceivedForRow ? personKey : nil,
                            in: db
                        )
                    }
                    if isSettledForEntry {
                        try clearSettledVersion(on: noteUUID, record: existing)
                    }
                }
            }

            try db.execute(sql: "DELETE FROM syncDirtyPeople WHERE personID = ?", arguments: [personKey])
            if queueState.entries.removeValue(forKey: personKey) != nil {
                try Self.saveDirtyPeopleQueueState(queueState, in: db)
            }
            return .removed
        }
    }

    /// Marks all own synced meetings linked to a calendar meeting dirty.
    @discardableResult
    static func markOwnSyncMeetingsDirty(forMeeting meetingID: UUID, at date: Date, in db: Database) throws -> Bool {
        try markSyncMeetingsDirty(
            whereClause: "noteID IN (SELECT noteID FROM noteMeetings WHERE meetingID = ?)",
            filterArgument: meetingID.uuidString,
            dirtyAt: Self.timestamp(date),
            now: date,
            includeReceived: false,
            in: db
        )
    }

    private static let emptyJSONObjectData = Data("{}".utf8)

    private static func loadPreservedPeopleIndex(in db: Database) throws -> [String: [String]] {
        if let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [preservedPeopleNotesIndexKey]
        ) {
            if raw == emptyJSONObjectData { return [:] }
            if let decoded = try? JSONDecoder().decode([String: [String]].self, from: raw) {
                return decoded
            }
        }
        // Backfill once for databases created before the index existed.
        let rows = try Row.fetchAll(db, sql: """
            SELECT noteID, lastAccepted FROM syncMeetings
            WHERE origin = 'received'
              AND lastAccepted IS NOT NULL
              AND instr(lastAccepted, 'preservedPeopleNames') > 0
            """)
        let decoder = JSONDecoder()
        var index: [String: [String]] = [:]
        for row in rows {
            guard let noteID: String = row["noteID"],
                  let text: String = row["lastAccepted"],
                  let accepted = try? decoder.decode(SyncLastAccepted.self, from: Data(text.utf8)),
                  let preservedMap = accepted.preservedPeopleNames,
                  !preservedMap.isEmpty else {
                continue
            }
            index[noteID] = preservedMap.keys.sorted()
        }
        try savePreservedPeopleIndex(index, in: db)
        return index
    }

    private static func savePreservedPeopleIndex(_ index: [String: [String]], in db: Database) throws {
        let data: Data
        if index.isEmpty {
            data = emptyJSONObjectData
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            data = try encoder.encode(index)
        }
        try db.execute(
            sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
            arguments: [preservedPeopleNotesIndexKey, data]
        )
    }

    private static func updatePreservedPeopleIndex(
        noteID: String,
        personIDs: [String],
        in db: Database
    ) throws {
        if personIDs.isEmpty {
            guard let raw = try Data.fetchOne(
                db,
                sql: "SELECT value FROM syncState WHERE key = ?",
                arguments: [preservedPeopleNotesIndexKey]
            ) else {
                return
            }
            if raw == emptyJSONObjectData { return }
            guard var index = try? JSONDecoder().decode([String: [String]].self, from: raw),
                  index.removeValue(forKey: noteID) != nil else {
                return
            }
            try savePreservedPeopleIndex(index, in: db)
            return
        }
        var index = try loadPreservedPeopleIndex(in: db)
        if index[noteID] != personIDs {
            index[noteID] = personIDs
            try savePreservedPeopleIndex(index, in: db)
        }
    }

    private static func loadPendingImportPeopleMap(in db: Database) throws -> [String: PendingImportPeopleState] {
        guard let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [pendingImportPeopleKey]
        ), raw != emptyJSONObjectData else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: PendingImportPeopleState].self, from: raw)) ?? [:]
    }

    private static func savePendingImportPeopleMap(
        _ map: [String: PendingImportPeopleState],
        in db: Database
    ) throws {
        if map.isEmpty {
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [pendingImportPeopleKey])
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(map)
        try db.execute(
            sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
            arguments: [pendingImportPeopleKey, data]
        )
    }

    static func pendingImportPeopleState(forNoteID noteID: String, in db: Database) throws -> PendingImportPeopleState? {
        let map = try loadPendingImportPeopleMap(in: db)
        return map[noteID]
    }

    static func savePendingImportPeopleState(
        _ state: PendingImportPeopleState,
        forNoteID noteID: String,
        in db: Database
    ) throws {
        var map = try loadPendingImportPeopleMap(in: db)
        map[noteID] = state
        try savePendingImportPeopleMap(map, in: db)
    }

    static func consumePendingImportPeopleState(
        forNoteID noteID: String,
        in db: Database
    ) throws -> PendingImportPeopleState? {
        var map = try loadPendingImportPeopleMap(in: db)
        guard let state = map.removeValue(forKey: noteID) else { return nil }
        try savePendingImportPeopleMap(map, in: db)
        return state
    }

    static func removePendingImportPeopleStates(
        forNoteIDs noteIDs: some Collection<String>,
        in db: Database
    ) throws {
        guard !noteIDs.isEmpty else { return }
        var map = try loadPendingImportPeopleMap(in: db)
        guard !map.isEmpty else { return }
        var changed = false
        for noteID in noteIDs {
            if map.removeValue(forKey: noteID) != nil {
                changed = true
            }
        }
        if changed {
            try savePendingImportPeopleMap(map, in: db)
        }
    }

    static func removePreservedPeopleIndexEntries(
        forNoteIDs noteIDs: some Collection<String>,
        in db: Database
    ) throws {
        guard !noteIDs.isEmpty else { return }
        try removePendingImportPeopleStates(forNoteIDs: noteIDs, in: db)
        guard let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [preservedPeopleNotesIndexKey]
        ), raw != emptyJSONObjectData else {
            return
        }
        guard var index = try? JSONDecoder().decode([String: [String]].self, from: raw) else {
            return
        }
        var changed = false
        for noteID in noteIDs {
            if index.removeValue(forKey: noteID) != nil {
                changed = true
            }
        }
        if changed {
            try savePreservedPeopleIndex(index, in: db)
        }
    }

    static func loadExternalPersonNames(in db: Database) throws -> [String: String] {
        guard let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [externalPersonNamesKey]
        ), raw != emptyJSONObjectData else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: String].self, from: raw)) ?? [:]
    }

    private static func saveExternalPersonNames(_ map: [String: String], in db: Database) throws {
        if map.isEmpty {
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [externalPersonNamesKey])
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(map)
        try db.execute(
            sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
            arguments: [externalPersonNamesKey, data]
        )
    }

    /// Maintains `preservedPeopleNames` across both in-flight pending imports (`sync_pending_import_people`)
    /// and completed received meetings (`syncMeetings`) in a single batched pass whenever `people.name`
    /// changes (in the same SQLite transaction), applying changes for the same person ID in chronological order:
    /// - `.manual(newName)`: forget any pair, promote `incoming` into `peopleNames`, clear external-write
    ///   marker for `personID`, and on an in-flight import record `personID` in `manualEditPersonIDs` and
    ///   mark `manualEditDetected = true` whenever `newName` differs from the incoming/accepted name.
    /// - `.manualDelete` / `.externalDelete`: forget any pair, promote `incoming` into `peopleNames`, and
    ///   clear external-write marker.
    /// - `.external(newName)`: record external-write marker `externalPersonNames[id] = newName`; if
    ///   `newName == incoming`, forget any pair and accept `incoming`; otherwise update `local` to `newName`
    ///   while keeping the pair untouched.
    static func reconcilePreservedPeopleNames(
        _ changes: [(personID: String, source: PersonNameChangeSource)],
        excludingNoteID: String? = nil,
        in db: Database
    ) throws {
        guard !changes.isEmpty else { return }

        // 0. Record whether each person's current `people.name` came from a non-manual source (O(1) per batch).
        // Unsent manual edits are tracked per-meeting on `syncMeetings.lastAccepted.pendingManualPeople` and
        // `syncDirtyPeople` (where `ownOnly == false`), never in a global person set.
        var externalNames = try loadExternalPersonNames(in: db)
        var externalNamesChanged = false
        for (personID, source) in changes {
            switch source {
            case .manual, .manualDelete, .externalDelete:
                if externalNames.removeValue(forKey: personID) != nil {
                    externalNamesChanged = true
                }
            case .external(let newName):
                if externalNames[personID] != newName {
                    externalNames[personID] = newName
                    externalNamesChanged = true
                }
            }
        }
        if externalNamesChanged {
            try saveExternalPersonNames(externalNames, in: db)
        }

        // 1. Reconcile any in-flight pending imports between Step 2 and Step 3 (O(1) fast-skip when empty).
        var pendingMap = try loadPendingImportPeopleMap(in: db)
        if !pendingMap.isEmpty {
            var pendingMutated = false
            for noteID in pendingMap.keys.sorted() {
                if let excludingNoteID, noteID == excludingNoteID { continue }
                guard var state = pendingMap[noteID] else { continue }
                var stateChanged = false
                var preservedMap = state.preservedPeopleNames ?? [:]
                var manualIDs = Set(state.manualEditPersonIDs ?? [])
                var settledVersions = state.settledDirtyPeopleVersions ?? [:]
                for (personID, source) in changes {
                    switch source {
                    case .manual(let newName):
                        if settledVersions.removeValue(forKey: personID) != nil {
                            stateChanged = true
                        }
                        if let preserved = preservedMap.removeValue(forKey: personID) {
                            state.peopleNames[personID] = preserved.incoming
                            if newName != preserved.incoming {
                                manualIDs.insert(personID)
                            } else {
                                manualIDs.remove(personID)
                            }
                            stateChanged = true
                        } else if let acceptedName = state.peopleNames[personID] {
                            if newName != acceptedName {
                                if manualIDs.insert(personID).inserted {
                                    stateChanged = true
                                }
                            } else if manualIDs.remove(personID) != nil {
                                stateChanged = true
                            }
                        }
                    case .manualDelete, .externalDelete:
                        if settledVersions.removeValue(forKey: personID) != nil {
                            stateChanged = true
                        }
                        if let preserved = preservedMap.removeValue(forKey: personID) {
                            state.peopleNames[personID] = preserved.incoming
                            stateChanged = true
                        }
                        if manualIDs.remove(personID) != nil {
                            stateChanged = true
                        }
                    case .external(let newName):
                        if let preserved = preservedMap[personID] {
                            if newName == preserved.incoming {
                                preservedMap.removeValue(forKey: personID)
                                state.peopleNames[personID] = preserved.incoming
                                stateChanged = true
                            } else if preserved.local != newName {
                                preservedMap[personID] = SyncLastAccepted.PreservedPersonName(
                                    local: newName,
                                    incoming: preserved.incoming
                                )
                                stateChanged = true
                            }
                        }
                    }
                }
                if stateChanged {
                    state.preservedPeopleNames = preservedMap.isEmpty ? nil : preservedMap
                    state.manualEditPersonIDs = manualIDs.isEmpty ? nil : manualIDs.sorted()
                    state.manualEditDetected = !manualIDs.isEmpty
                    state.settledDirtyPeopleVersions = settledVersions.isEmpty ? nil : settledVersions
                    pendingMap[noteID] = state
                    pendingMutated = true
                }
            }
            if pendingMutated {
                try savePendingImportPeopleMap(pendingMap, in: db)
            }
        }

        // 2. Fast skip completed `syncMeetings` when no received meetings hold any preserved pairs: zero reads.
        if let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [preservedPeopleNotesIndexKey]
        ), raw == emptyJSONObjectData {
            return
        }
        var index = try loadPreservedPeopleIndex(in: db)
        guard !index.isEmpty else { return }

        let changedPersonIDs = Set(changes.map(\.personID))
        var affectedNoteIDs: [String] = []
        for (noteID, personIDs) in index {
            if let excludingNoteID, noteID == excludingNoteID { continue }
            if personIDs.contains(where: { changedPersonIDs.contains($0) }) {
                affectedNoteIDs.append(noteID)
            }
        }
        guard !affectedNoteIDs.isEmpty else { return }
        affectedNoteIDs.sort()

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var foundNoteIDs = Set<String>()
        var indexChanged = false

        for start in stride(from: 0, to: affectedNoteIDs.count, by: 500) {
            let batch = Array(affectedNoteIDs[start..<min(start + 500, affectedNoteIDs.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: """
                SELECT noteID, origin, lastAccepted FROM syncMeetings
                WHERE noteID IN (\(placeholders))
                """, arguments: StatementArguments(batch))
            for row in rows {
                guard let noteID: String = row["noteID"] else { continue }
                foundNoteIDs.insert(noteID)
                guard (row["origin"] as String?) == SyncMeetingOrigin.received.rawValue,
                      let text: String = row["lastAccepted"],
                      var accepted = try? decoder.decode(SyncLastAccepted.self, from: Data(text.utf8)),
                      var preservedMap = accepted.preservedPeopleNames,
                      !preservedMap.isEmpty else {
                    if index.removeValue(forKey: noteID) != nil { indexChanged = true }
                    continue
                }
                var mutated = false
                var names = accepted.peopleNames ?? [:]
                for (personID, source) in changes {
                    guard let preserved = preservedMap[personID] else { continue }
                    switch source {
                    case .manual, .manualDelete, .externalDelete:
                        preservedMap.removeValue(forKey: personID)
                        names[personID] = preserved.incoming
                        mutated = true
                    case .external(let newName):
                        if newName == preserved.incoming {
                            preservedMap.removeValue(forKey: personID)
                            names[personID] = preserved.incoming
                            mutated = true
                        } else if preserved.local != newName {
                            preservedMap[personID] = SyncLastAccepted.PreservedPersonName(
                                local: newName,
                                incoming: preserved.incoming
                            )
                            mutated = true
                        }
                    }
                }
                guard mutated else { continue }
                accepted.preservedPeopleNames = preservedMap.isEmpty ? nil : preservedMap
                accepted.peopleNames = names
                let updatedJSON = String(decoding: try encoder.encode(accepted), as: UTF8.self)
                try db.execute(
                    sql: "UPDATE syncMeetings SET lastAccepted = ? WHERE noteID = ?",
                    arguments: [updatedJSON, noteID]
                )
                let nextKeys = preservedMap.keys.sorted()
                if nextKeys.isEmpty {
                    if index.removeValue(forKey: noteID) != nil { indexChanged = true }
                } else if index[noteID] != nextKeys {
                    index[noteID] = nextKeys
                    indexChanged = true
                }
            }
        }
        for noteID in affectedNoteIDs where !foundNoteIDs.contains(noteID) {
            if index.removeValue(forKey: noteID) != nil { indexChanged = true }
        }
        if indexChanged {
            try savePreservedPeopleIndex(index, in: db)
        }
    }

    private static func loadDirtyPeopleQueueState(in db: Database) throws -> DirtyPeopleQueueState {
        guard let raw = try Data.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [dirtyPeopleMetaKey]
        ) else {
            return DirtyPeopleQueueState()
        }
        return (try? JSONDecoder().decode(DirtyPeopleQueueState.self, from: raw)) ?? DirtyPeopleQueueState()
    }

    private static func saveDirtyPeopleQueueState(_ state: DirtyPeopleQueueState, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(state)
        try db.execute(
            sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
            arguments: [dirtyPeopleMetaKey, data]
        )
    }

    /// Marks synced meetings mentioning `personID` via calendar participants dirty,
    /// and durably records `personID` in `syncDirtyPeople` so `CloudSyncService` can also
    /// mark synced meetings referencing `personID` in `recordings.sqlite`.
    /// Non-manual callers (e.g. calendar backfill) pass `includeReceived: false` so received
    /// meetings are never marked dirty or re-uploaded due to automatic fills.
    @discardableResult
    static func markOwnSyncMeetingsDirty(
        forPerson personID: UUID,
        at date: Date,
        includeReceived: Bool = true,
        in db: Database
    ) throws -> Bool {
        let hasEligible: Bool
        if includeReceived {
            hasEligible = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM syncMeetings
                    WHERE (origin = 'own' OR (origin = 'received' AND revision > 0))
                      AND accountHash <> ''
                )
                """) == true
        } else {
            hasEligible = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM syncMeetings
                    WHERE accountHash <> ''
                      AND (
                          origin = 'own'
                          OR (origin = 'received' AND stage = 'pending' AND lastAccepted IS NOT NULL AND instr(lastAccepted, 'pendingManualPeople') > 0)
                      )
                )
                """) == true
        }
        guard hasEligible else { return false }
        let stamp = Self.timestamp(date)
        let markReceived = includeReceived && ItemSync.enabled
        try markSyncMeetingsDirty(
            whereClause: """
                noteID IN (
                    SELECT nm.noteID
                    FROM noteMeetings nm
                    JOIN meetingPeople mp ON mp.meetingID = nm.meetingID
                    WHERE mp.personID = ?
                )
                AND NOT EXISTS (
                    SELECT 1 FROM syncState h
                    WHERE h.key = '\(Self.itemSyncHomeAccountHashKey)'
                      AND CAST(h.value AS TEXT) <> ''
                      AND syncMeetings.accountHash <> ''
                      AND syncMeetings.accountHash <> '\(Self.pendingSyncAccountHash)'
                      AND syncMeetings.accountHash <> CAST(h.value AS TEXT)
                )
                """,
            filterArgument: personID.uuidString,
            dirtyAt: stamp,
            now: date,
            includeReceived: markReceived,
            manualPersonID: markReceived ? personID.uuidString : nil,
            in: db
        )
        let pidKey = personID.uuidString
        let alreadyDirty = try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM syncDirtyPeople WHERE personID = ?)",
            arguments: [pidKey]
        ) == true
        try db.execute(sql: """
            INSERT OR IGNORE INTO syncDirtyPeople(personID, dirtyAt)
            VALUES (?, ?)
            """, arguments: [pidKey, stamp])
        var queueState = try loadDirtyPeopleQueueState(in: db)
        let nextVersion = queueState.nextVersion + 1
        queueState.nextVersion = nextVersion
        let existingEntry = alreadyDirty ? queueState.entries[pidKey] : nil
        let nextOwnOnly: Bool
        let nextManualVersion: Int64?
        if includeReceived {
            nextOwnOnly = false
            nextManualVersion = nextVersion
        } else if alreadyDirty {
            nextOwnOnly = existingEntry?.ownOnly ?? false
            if nextOwnOnly {
                nextManualVersion = nil
            } else if let existingEntry {
                nextManualVersion = existingEntry.manualVersion ?? existingEntry.version
            } else {
                // Legacy queue row without metadata defaults to manual version 0.
                nextManualVersion = 0
            }
        } else {
            nextOwnOnly = true
            nextManualVersion = nil
        }
        queueState.entries[pidKey] = DirtyPersonQueueEntry(
            version: nextVersion,
            ownOnly: nextOwnOnly,
            manualVersion: nextManualVersion
        )
        try saveDirtyPeopleQueueState(queueState, in: db)
        return true
    }

    public func pendingDirtyPeople(limit: Int = 100) async throws -> [(personID: UUID, dirtyAt: String)] {
        try await pendingDirtyPeopleWithScope(limit: limit).map { ($0.personID, $0.dirtyAt) }
    }

    func pendingDirtyPeopleWithScope(limit: Int? = 100) async throws -> [(personID: UUID, dirtyAt: String, ownOnly: Bool, version: Int64, manualVersion: Int64?)] {
        try await writer.read { db in
            let queueState = try Self.loadDirtyPeopleQueueState(in: db)
            let rows: [Row]
            if let limit {
                rows = try Row.fetchAll(db, sql: """
                    SELECT personID, dirtyAt FROM syncDirtyPeople
                    ORDER BY dirtyAt ASC, personID ASC
                    LIMIT ?
                    """, arguments: [limit])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT personID, dirtyAt FROM syncDirtyPeople
                    ORDER BY dirtyAt ASC, personID ASC
                    """)
            }
            return rows.compactMap { row in
                guard let raw: String = row["personID"],
                      let id = UUID(uuidString: raw) else { return nil }
                let meta = queueState.entries[raw]
                let ownOnly = meta?.ownOnly ?? false
                let version = meta?.version ?? 0
                let manualVersion: Int64?
                if ownOnly {
                    manualVersion = nil
                } else if let meta {
                    manualVersion = meta.manualVersion ?? meta.version
                } else {
                    manualVersion = 0
                }
                return (
                    personID: id,
                    dirtyAt: row["dirtyAt"],
                    ownOnly: ownOnly,
                    version: version,
                    manualVersion: manualVersion
                )
            }
        }
    }

    public func removeDirtyPerson(_ personID: UUID) async throws {
        try await writer.write { db in
            let raw = personID.uuidString
            try db.execute(sql: "DELETE FROM syncDirtyPeople WHERE personID = ?", arguments: [raw])
            var queueState = try Self.loadDirtyPeopleQueueState(in: db)
            if queueState.entries.removeValue(forKey: raw) != nil {
                try Self.saveDirtyPeopleQueueState(queueState, in: db)
            }
        }
    }

    static func manualDirtyPersonVersions(in db: Database) throws -> [String: Int64] {
        let queueState = try loadDirtyPeopleQueueState(in: db)
        let queued = try String.fetchAll(db, sql: "SELECT personID FROM syncDirtyPeople")
        var result: [String: Int64] = [:]
        for pid in queued {
            if let meta = queueState.entries[pid] {
                if !meta.ownOnly {
                    result[pid] = meta.manualVersion ?? meta.version
                }
            } else {
                // Legacy queue row without metadata defaults to manual version 0.
                result[pid] = 0
            }
        }
        return result
    }

    func calendarSyncNoteIDs(forPerson personID: UUID) async throws -> [UUID] {
        try await writer.read { db in
            let rawIDs = try String.fetchAll(db, sql: """
                SELECT DISTINCT nm.noteID
                FROM noteMeetings nm
                JOIN meetingPeople mp ON mp.meetingID = nm.meetingID
                WHERE mp.personID = ?
                """, arguments: [personID.uuidString])
            return rawIDs.compactMap(UUID.init(uuidString:))
        }
    }

    func pendingManualPeopleByNote() async throws -> [UUID: [String: Int64]] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT noteID, lastAccepted FROM syncMeetings
                WHERE lastAccepted IS NOT NULL
                  AND instr(lastAccepted, 'pendingManualPeople') > 0
                """)
            let decoder = JSONDecoder()
            var result: [UUID: [String: Int64]] = [:]
            for row in rows {
                guard let rawID: String = row["noteID"],
                      let noteID = UUID(uuidString: rawID),
                      let text: String = row["lastAccepted"],
                      let accepted = try? decoder.decode(SyncLastAccepted.self, from: Data(text.utf8)),
                      let pending = accepted.pendingManualPeople,
                      !pending.isEmpty else {
                    continue
                }
                result[noteID] = pending
            }
            return result
        }
    }

    public func pendingAudioDeletions(limit: Int = 100) async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT recordName FROM syncAudioDeletions
                ORDER BY createdAt ASC, recordName ASC
                LIMIT ?
                """, arguments: [limit])
        }
    }

    public func removeAudioDeletion(_ recordName: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM syncAudioDeletions WHERE recordName = ?", arguments: [recordName])
        }
    }

    /// True if any active row in `syncMeetings` currently references `recordName` in its `audioRefs`.
    public func isAudioRecordReferenced(_ recordName: String) async throws -> Bool {
        try await writer.read { db in
            let rows = try String.fetchAll(db, sql: "SELECT audioRefs FROM syncMeetings WHERE audioRefs <> '[]'")
            for raw in rows {
                guard let refs = try? JSONDecoder().decode([SyncAudioRef].self, from: Data(raw.utf8)) else { continue }
                if refs.contains(where: { $0.recordName == recordName }) { return true }
            }
            return false
        }
    }

    /// Enqueues a newly started (or split-created) own recording for cloud sync once processing finishes (R2, U8, U14).
    /// Binds only the explicitly confirmed in-session `accountHash` (never a stale hash from a prior session).
    static func enqueueOwnSyncMeeting(
        noteID: UUID,
        accountHash: String,
        sortTime: String,
        now: Date,
        dirtyAt: String? = nil,
        archive: Bool = false,
        minReader: Int = SyncMeetingFormat.legacy,
        in db: Database
    ) throws {
        guard try syncMeeting(noteID, in: db) == nil else { return }
        let record = SyncMeetingRecord(
            noteID: noteID,
            accountHash: accountHash,
            origin: .own,
            revision: 0,
            writer: "",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "",
            format: SyncMeetingFormat.current,
            minReader: minReader,
            stage: .pending,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: sortTime,
            updatedAt: Self.timestamp(now),
            audioRefs: [],
            archive: archive,
            dirtySeq: 0,
            dirtyAt: dirtyAt
        )
        try saveSyncMeeting(record, in: db)
    }

    /// Re-queues all own meetings for `accountHash` after an iCloud encrypted data key reset (U14, AC5)
    /// and clears their stale archived `CKRecord` system fields without deleting any local meeting data.
    public func requeueOwnSyncMeetingsAfterKeyReset(
        accountHash: String,
        now: Date = Date()
    ) async throws -> (noteIDs: [UUID], recordingIDs: [UUID]) {
        guard !accountHash.isEmpty, accountHash != Self.pendingSyncAccountHash else { return ([], []) }
        return try await writer.write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.noteID, n.plaudID FROM syncMeetings s
                JOIN notes n ON n.id = s.noteID
                WHERE s.origin = 'own'
                  AND s.accountHash = ?
                  AND s.deletedAt IS NULL
                  AND n.plaudID <> ''
                  AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                """, arguments: [accountHash])
            let updatedAt = Self.timestamp(now)
            var noteIDs: [UUID] = []
            var recordingIDs: [UUID] = []
            for row in rows {
                guard let rawNoteID: String = row["noteID"],
                      let noteID = UUID(uuidString: rawNoteID) else { continue }
                noteIDs.append(noteID)
                if let plaudID: String = row["plaudID"],
                   let recordingID = RecordingNote.recordingID(plaudID) {
                    recordingIDs.append(recordingID)
                }
                try db.execute(sql: """
                    UPDATE syncMeetings
                    SET stage = 'pending', contentSHA256 = '', audioRefs = '[]', dirtyAt = NULL, updatedAt = ?
                    WHERE noteID = ? AND origin = 'own' AND accountHash = ?
                    """, arguments: [updatedAt, rawNoteID, accountHash])
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: ["server_record:\(rawNoteID)"]
                )
            }
            return (noteIDs, recordingIDs)
        }
    }

    /// Resets any rows left in `.uploading` after an unexpected termination back to `.pending`.
    public func recoverUploadingSyncMeetings(now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = 'pending', updatedAt = ?
                WHERE stage = 'uploading'
                """, arguments: [Self.timestamp(now)])
        }
    }

    public func saveSyncMeeting(_ record: SyncMeetingRecord) async throws {
        try await writer.write { db in
            try Self.saveSyncMeeting(record, in: db)
        }
    }

    public func updateSyncMeetingStage(_ noteID: UUID, stage: SyncMeetingStage, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = ?, updatedAt = ?
                WHERE noteID = ?
                """, arguments: [stage.rawValue, Self.timestamp(now), noteID.uuidString])
        }
    }

    func clearDirtyAndMarkSynced(_ noteID: UUID, now: Date = Date()) async throws {
        try await writer.write { db in
            if let existing = try Self.syncMeeting(noteID, in: db),
               var accepted = existing.lastAccepted,
               (accepted.pendingManualPeople != nil || accepted.settledDirtyPeopleVersions != nil) {
                accepted.pendingManualPeople = nil
                accepted.settledDirtyPeopleVersions = nil
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let updatedJSON = String(decoding: try encoder.encode(accepted), as: UTF8.self)
                try db.execute(sql: """
                    UPDATE syncMeetings
                    SET stage = 'synced', dirtyAt = NULL, lastAccepted = ?, updatedAt = ?
                    WHERE noteID = ?
                    """, arguments: [updatedJSON, Self.timestamp(now), noteID.uuidString])
                return
            }
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = 'synced', dirtyAt = NULL, updatedAt = ?
                WHERE noteID = ?
                """, arguments: [Self.timestamp(now), noteID.uuidString])
        }
    }

    public func markSyncMeetingNeedsUpdate(_ noteID: UUID, minReader: Int, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE syncMeetings
                SET stage = 'needsUpdate',
                    minReader = MAX(minReader, ?),
                    updatedAt = ?
                WHERE noteID = ?
                """, arguments: [minReader, Self.timestamp(now), noteID.uuidString])
        }
    }

    public func syncStateValue(forKey key: String) throws -> Data? {
        try writer.read { db in
            try Data.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key])
        }
    }

    public func setSyncStateValue(_ value: Data?, forKey key: String) throws {
        try writer.write { db in
            if let value {
                try db.execute(sql: """
                    INSERT INTO syncState(key, value) VALUES (?, ?)
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value
                    """, arguments: [key, value])
            } else {
                try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
            }
        }
    }

    public func setSyncStateValues(_ entries: [(key: String, value: Data?)]) throws {
        guard !entries.isEmpty else { return }
        try writer.write { db in
            for (key, value) in entries {
                if let value {
                    try db.execute(sql: """
                        INSERT INTO syncState(key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """, arguments: [key, value])
                } else {
                    try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
                }
            }
        }
    }

    public func syncStateValues(withPrefix prefix: String) throws -> [(key: String, value: Data)] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT key, value FROM syncState WHERE key LIKE ? ORDER BY key ASC",
                arguments: ["\(prefix)%"]
            )
            return rows.compactMap { row in
                guard let key: String = row["key"],
                      key.hasPrefix(prefix),
                      let value: Data = row["value"] else { return nil }
                return (key: key, value: value)
            }
        }
    }

    static func decodeSyncMeeting(_ row: Row) -> SyncMeetingRecord? {
        guard let noteID = UUID(uuidString: row["noteID"]),
              let origin = SyncMeetingOrigin(rawValue: row["origin"]),
              let stage = SyncMeetingStage(rawValue: row["stage"]) else { return nil }
        let acceptedText: String? = row["lastAccepted"]
        let lastAccepted = acceptedText.flatMap { text in
            try? JSONDecoder().decode(SyncLastAccepted.self, from: Data(text.utf8))
        }
        let audioText: String? = row["audioRefs"]
        let audioRefs = audioText.flatMap { text in
            try? JSONDecoder().decode([SyncAudioRef].self, from: Data(text.utf8))
        } ?? []
        let archiveFlag: Int = row["archive"] ?? 0
        return SyncMeetingRecord(
            noteID: noteID,
            accountHash: row["accountHash"],
            origin: origin,
            revision: row["revision"],
            writer: row["writer"],
            baseRevision: row["baseRevision"],
            baseWriter: row["baseWriter"],
            contentSHA256: row["contentSHA256"],
            format: row["format"],
            minReader: row["minReader"],
            stage: stage,
            deletedAt: row["deletedAt"],
            lastAccepted: lastAccepted,
            sortTime: row["sortTime"],
            updatedAt: row["updatedAt"],
            audioRefs: audioRefs,
            archive: archiveFlag != 0,
            dirtySeq: row["dirtySeq"] ?? 0,
            dirtyAt: row["dirtyAt"]
        )
    }

    static func saveSyncMeeting(_ record: SyncMeetingRecord, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let acceptedText: String?
        if let lastAccepted = record.lastAccepted {
            acceptedText = String(decoding: try encoder.encode(lastAccepted), as: UTF8.self)
        } else {
            acceptedText = nil
        }
        let audioText = String(decoding: try encoder.encode(record.audioRefs), as: UTF8.self)
        try db.execute(sql: """
            INSERT INTO syncMeetings(
                noteID, accountHash, origin, revision, writer, baseRevision, baseWriter,
                contentSHA256, format, minReader, stage, deletedAt, lastAccepted, sortTime, updatedAt, audioRefs,
                dirtySeq, dirtyAt, archive
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(noteID) DO UPDATE SET
                accountHash = excluded.accountHash,
                origin = excluded.origin,
                revision = excluded.revision,
                writer = excluded.writer,
                baseRevision = excluded.baseRevision,
                baseWriter = excluded.baseWriter,
                contentSHA256 = excluded.contentSHA256,
                format = excluded.format,
                minReader = excluded.minReader,
                stage = excluded.stage,
                deletedAt = excluded.deletedAt,
                lastAccepted = excluded.lastAccepted,
                sortTime = excluded.sortTime,
                updatedAt = excluded.updatedAt,
                audioRefs = excluded.audioRefs,
                dirtySeq = excluded.dirtySeq,
                dirtyAt = excluded.dirtyAt,
                archive = excluded.archive
            """, arguments: [
                record.noteID.uuidString,
                record.accountHash,
                record.origin.rawValue,
                record.revision,
                record.writer,
                record.baseRevision,
                record.baseWriter,
                record.contentSHA256,
                record.format,
                record.minReader,
                record.stage.rawValue,
                record.deletedAt,
                acceptedText,
                record.sortTime,
                record.updatedAt,
                audioText,
                record.dirtySeq,
                record.dirtyAt,
                record.archive ? 1 : 0
            ])
        let isLiveReceived = record.origin == .received && (record.deletedAt == nil || record.deletedAt?.isEmpty == true)
        let preservedKeys: [String] = isLiveReceived
            ? (record.lastAccepted?.preservedPeopleNames.map { Array($0.keys).sorted() } ?? [])
            : []
        try Self.updatePreservedPeopleIndex(noteID: record.noteID.uuidString, personIDs: preservedKeys, in: db)
        // If a live meeting references an audio record that was previously queued for deletion
        // (e.g. restored or re-referenced by another Mac), cancel the stale deletion immediately.
        if record.deletedAt == nil {
            for ref in record.audioRefs where !ref.recordName.isEmpty {
                try db.execute(sql: "DELETE FROM syncAudioDeletions WHERE recordName = ?", arguments: [ref.recordName])
            }
        }
    }
}
