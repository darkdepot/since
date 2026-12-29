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

    public struct Continuation: Codable, Equatable, Hashable, Sendable {
        public var recordingID: String
        public var offsetUS: Int64
        public var gapUS: Int64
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
    public var recordingGroupAssignmentDigests: [String: String]?
    public var recordingLineEditDigests: [String]?
    public var recordingVoiceRejectionDigests: [String]?
    /// Highest accepted revision per writer (including ancestor baseWriter watermarks)
    /// so stale files from prior writers cannot roll back newer versions.
    public var seenRevisions: [String: Int64]
}

extension MeetDatabase {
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
                WHERE s.origin = 'received' AND n.plaudID GLOB 'whispr:*'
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

    static func decodeSyncMeeting(_ row: Row) -> SyncMeetingRecord? {
        guard let noteID = UUID(uuidString: row["noteID"]),
              let origin = SyncMeetingOrigin(rawValue: row["origin"]),
              let stage = SyncMeetingStage(rawValue: row["stage"]) else { return nil }
        let acceptedText: String? = row["lastAccepted"]
        let lastAccepted = acceptedText.flatMap { text in
            try? JSONDecoder().decode(SyncLastAccepted.self, from: Data(text.utf8))
        }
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
            updatedAt: row["updatedAt"]
        )
    }

    static func saveSyncMeeting(_ record: SyncMeetingRecord, in db: Database) throws {
        let acceptedText: String?
        if let lastAccepted = record.lastAccepted {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            acceptedText = String(decoding: try encoder.encode(lastAccepted), as: UTF8.self)
        } else {
            acceptedText = nil
        }
        try db.execute(sql: """
            INSERT INTO syncMeetings(
                noteID, accountHash, origin, revision, writer, baseRevision, baseWriter,
                contentSHA256, format, minReader, stage, deletedAt, lastAccepted, sortTime, updatedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
                updatedAt = excluded.updatedAt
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
                record.updatedAt
            ])
    }
}
