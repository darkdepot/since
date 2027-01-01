import Foundation
import GRDB

enum RecordingNote {
    static func callTitle(_ app: String?) -> String {
        guard let name = app?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return "Call" }
        return name + " call"
    }
    static let prefix = "local:"
    static let globPattern = prefix + "*"
    /// 1-based SQLite `substr` start index for the UUID following `prefix`.
    static let uuidStartIndex = prefix.count + 1
    static func source(_ id: UUID) -> String { prefix + id.uuidString }
    static func id(_ recording: UUID) -> UUID { AppDatabase.noteID(for: source(recording)) }
    static func recordingID(_ source: String) -> UUID? {
        guard source.hasPrefix(prefix),
              let id = UUID(uuidString: String(source.dropFirst(prefix.count))),
              Self.source(id) == source else { return nil }
        return id
    }
}

extension NoteRow {
    var recordingID: UUID? { RecordingNote.recordingID(plaudID) }
}

extension AppDatabase {
    static let markerMigration = "v21-database-markers"

    static func registerRecordingMigration(_ migrator: inout DatabaseMigrator) {
        // v21 writers silently ignore unknown migrations. GRDB's merged step
        // retires v21 so that old writers refuse the existing markers table.
        migrator.registerMigration("v22-recording-intents", merging: [markerMigration]) { db, applied in
            if !applied.contains(markerMigration) { try createDatabaseMarkers(in: db) }
            try db.execute(sql: """
                CREATE TABLE recordingIntents (
                    recordingID TEXT PRIMARY KEY NOT NULL,
                    meetingID TEXT NOT NULL REFERENCES meetings(id),
                    startedAt TEXT NOT NULL
                ) STRICT
                """)
        }
        migrator.registerMigration("v23-call-notes") { db in
            try db.execute(sql: """
                ALTER TABLE notes ADD COLUMN callApp TEXT;
                ALTER TABLE recordingIntents RENAME TO previousIntents;
                CREATE TABLE recordingIntents (
                    recordingID TEXT PRIMARY KEY NOT NULL,
                    meetingID TEXT REFERENCES meetings(id),
                    startedAt TEXT NOT NULL,
                    callTitle TEXT,
                    callApp TEXT,
                    CHECK ((meetingID IS NULL AND callTitle IS NOT NULL)
                        OR (meetingID IS NOT NULL AND callTitle IS NULL AND callApp IS NULL))
                ) STRICT;
                INSERT INTO recordingIntents(recordingID, meetingID, startedAt)
                    SELECT recordingID, meetingID, startedAt FROM previousIntents;
                DROP TABLE previousIntents;
                """)
        }
        migrator.registerMigration("v24-recording-continuations") { db in
            try db.execute(sql: """
                CREATE TABLE recordingContinuations (
                    recordingID TEXT PRIMARY KEY NOT NULL,
                    noteID TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                    offsetUS INTEGER NOT NULL CHECK (offsetUS >= 0),
                    gapUS INTEGER NOT NULL CHECK (gapUS >= 0),
                    completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0,1))
                ) STRICT;
                CREATE INDEX pendingContinuation ON recordingContinuations(noteID) WHERE completed=0;
                """)
        }
    }

    static func backUpBeforeMigration(_ writer: any DatabaseWriter, at url: URL, migrator: DatabaseMigrator) throws {
        let applied = try writer.read { try migrator.appliedIdentifiers($0) }
        guard applied.subtracting([markerMigration]).isSubset(of: migrator.migrations) else { throw CardReadError.updateHelper }
        guard applied != Set(migrator.migrations) else { return }

        // Include committed WAL frames. Publish a standalone file only after close.
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        let staging = folder.appending(path: ".migration-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let file = staging.appending(path: "copy.sqlite")
        let backup = try DatabaseQueue(path: file.path)
        try writer.backup(to: backup)
        try backup.close()
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let name = url.lastPathComponent + ".before-" + latestMigration + "-" + UUID().uuidString
        try fm.moveItem(at: file, to: folder.appending(path: name))
    }
}

extension AppDatabase {
    static func clearPlaudAccount(in db: Database, texts: CardTextTransaction) throws {
        // Recheck inside the card transaction. A start may have committed
        // between flushing the editor and acquiring the database writer.
        // After the last local recording is deleted, Notes belong to the
        // calendar meeting itself, even when no recording link remains.
        let localGlob = RecordingNote.globPattern
        let keptMeetings = """
            SELECT meetingID FROM noteMeetings JOIN notes ON notes.id = noteID WHERE plaudID GLOB '\(localGlob)'
            UNION SELECT meetingID FROM recordingIntents WHERE meetingID IS NOT NULL
            UNION SELECT meetings.id FROM meetings JOIN noteBodies ON noteBodies.id = meetings.id
                WHERE noteBodies.body <> '' AND meetings.id NOT IN (SELECT id FROM notes)
            """
        let keep = try String.fetchSet(db, sql: """
            SELECT id FROM notes WHERE plaudID GLOB '\(localGlob)'
            UNION \(keptMeetings)
            """)
        if keep.isEmpty {
            try texts.eraseAll()
        } else {
            let cards = try String.fetchSet(db, sql: "SELECT id FROM notes UNION SELECT id FROM meetings")
            for raw in cards.subtracting(keep) {
                if let id = UUID(uuidString: raw) { try texts.erase(id) }
            }
        }
        let removedSyncNoteIDs = try String.fetchAll(db, sql: """
            SELECT noteID FROM syncMeetings WHERE noteID NOT IN (SELECT id FROM notes WHERE plaudID GLOB '\(localGlob)')
            """)
        try db.execute(sql: """
            DELETE FROM syncMeetings WHERE noteID NOT IN (SELECT id FROM notes WHERE plaudID GLOB '\(localGlob)');
            DELETE FROM noteMeetings WHERE noteID NOT IN (SELECT id FROM notes WHERE plaudID GLOB '\(localGlob)');
            DELETE FROM meetings WHERE id NOT IN (\(keptMeetings));
            DELETE FROM noteTitles WHERE id NOT IN (SELECT id FROM meetings UNION SELECT id FROM notes WHERE plaudID GLOB '\(localGlob)');
            DELETE FROM notes WHERE plaudID NOT GLOB '\(localGlob)';
            DELETE FROM deletedPlaudIDs WHERE plaudID NOT GLOB '\(localGlob)';
            """)
        try Self.removePreservedPeopleIndexEntries(forNoteIDs: removedSyncNoteIDs, in: db)
    }

    func deletedRecordingIDs() async throws -> Set<UUID> {
        let localGlob = RecordingNote.globPattern
        return try await writer.read { db in
            let sources = try String.fetchAll(db, sql: "SELECT plaudID FROM deletedPlaudIDs WHERE plaudID GLOB '\(localGlob)'")
            return Set(sources.compactMap(RecordingNote.recordingID))
        }
    }

    func beginRecording(_ id: UUID, for meeting: CalendarMeeting?, at start: Date, callApp: String? = nil,
                        continuation: RecordingContinuation? = nil,
                        syncEligible: Bool = false,
                        syncAccountHash: String? = nil) async throws {
        try await writer.write { db in
            if let meeting { try Self.store(meeting, in: db, profileColor: self.profileColor()) }
            let app = meeting == nil ? callApp?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let name = app?.isEmpty == true ? nil : app
            let title = meeting == nil ? RecordingNote.callTitle(name) : nil
            let startTimestamp = Self.timestamp(start)
            try db.execute(sql: """
                INSERT INTO recordingIntents(recordingID, meetingID, startedAt, callTitle, callApp)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [id.uuidString, meeting?.id.uuidString, startTimestamp, title, name])
            if let link = continuation {
                guard id == link.id, id != link.original, try !Self.isDeleted(RecordingNote.source(link.original), in: db)
                else { throw CardReadError.notFound }
                // A split or its undo may delete or replace the original before Stop.
                guard try !Self.editLocked(RecordingNote.id(link.original), in: db)
                else { throw CardReadError.invalid(Self.editInProgress) }
                try db.execute(sql: """
                    INSERT INTO recordingContinuations(recordingID,noteID,offsetUS,gapUS) VALUES (?,?,?,?)
                    """, arguments: [id.uuidString, RecordingNote.id(link.original).uuidString, link.offsetUS, link.gapUS])
            } else if syncEligible {
                let resolvedHash: String
                if let hash = syncAccountHash, !hash.isEmpty {
                    resolvedHash = hash
                } else {
                    resolvedHash = Self.pendingSyncAccountHash
                }
                try Self.enqueueOwnSyncMeeting(
                    noteID: RecordingNote.id(id),
                    accountHash: resolvedHash,
                    sortTime: startTimestamp,
                    now: start,
                    in: db
                )
            }
        }
    }

    private static func cancelRecordingIntent(_ raw: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM recordingContinuations WHERE recordingID=? AND completed=0", arguments: [raw])
        try db.execute(sql: "DELETE FROM recordingIntents WHERE recordingID=?", arguments: [raw])
        if let id = UUID(uuidString: raw) {
            let noteKey = RecordingNote.id(id).uuidString
            try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID=? AND origin='own' AND revision=0",
                           arguments: [noteKey])
            try Self.removePreservedPeopleIndexEntries(forNoteIDs: [noteKey], in: db)
        }
    }

    func cancelRecordingIntent(_ id: UUID) async throws {
        try await writer.write { db in
            try Self.cancelRecordingIntent(id.uuidString, in: db)
        }
    }

    /// Only at launch, after the engine has finalized all interrupted calls.
    func discardUnstartedIntents(keeping recordings: Set<UUID>) async throws {
        try await writer.write { db in
            for raw in try String.fetchAll(db, sql: "SELECT recordingID FROM recordingIntents") {
                guard let id = UUID(uuidString: raw), !recordings.contains(id) else { continue }
                try Self.cancelRecordingIntent(raw, in: db)
            }
        }
    }

    /// Use the editor boundary only on insertion. The link and any calendar
    /// drafts move in the same transaction as the new note and intent removal.
    @MainActor func attachRecording(_ id: UUID, recoveredStart: Date? = nil) async throws {
        let source = RecordingNote.source(id), note = RecordingNote.id(id)
        try await notesModel.changeCards { db, texts in
            guard try !Self.editLocked(note, in: db) else { return }
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM recordingContinuations WHERE recordingID=?",
                                   arguments: [id.uuidString]) == nil else { return }
            let intent = try Row.fetchOne(db, sql: """
                SELECT i.meetingID, i.startedAt, coalesce(m.title, i.callTitle) AS title, i.callApp
                FROM recordingIntents i LEFT JOIN meetings m ON i.meetingID = m.id WHERE i.recordingID = ?
                """, arguments: [id.uuidString])
            if try !Self.isDeleted(source, in: db), try !Self.noteExists(note, db) {
                guard intent != nil || recoveredStart != nil else { return }
                let title: String = intent?["title"] ?? "Recording"
                let callApp: String? = intent?["callApp"]
                let start: String = intent?["startedAt"] ?? Self.timestamp(recoveredStart ?? .distantPast)
                let status: TranscriptStatus = recoveredStart == nil ? .recording : .processing
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, transcriptStatus, callApp)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [note.uuidString, source, title, start, status.rawValue, callApp])
                try Self.ensureProfile(note, color: self.profileColor(), in: db)
                if let raw: String = intent?["meetingID"], let meeting = UUID(uuidString: raw) {
                    try Self.store(NoteMeeting(noteID: note, meetingID: meeting, link: .manual), in: db, texts: texts)
                }
            }
            try db.execute(sql: "DELETE FROM recordingIntents WHERE recordingID=?", arguments: [id.uuidString])
        }
    }

    func updateRecording(_ id: UUID, status: TranscriptStatus, seconds: Int, text: String = "", revision: Int64? = nil) async throws {
        let hash = status == .ready ? Self.hash(text) : ""
        let noteID = RecordingNote.id(id)
        let dirty = try await writer.write { db -> Bool in
            let source = RecordingNote.source(id)
            guard try !Self.isDeleted(source, in: db), try !Self.editLocked(noteID, in: db) else { return false }
            if let revision, try Self.recordingRevision(id, in: db) != revision { return false }
            try db.execute(sql: """
                UPDATE notes SET transcriptStatus=?, durationSeconds=?, transcript=?, transcriptSHA256=?
                WHERE id=? AND plaudID=? AND
                    (transcriptStatus<>? OR durationSeconds<>? OR transcript<>? OR transcriptSHA256<>?)
                """, arguments: [status.rawValue, seconds, text, hash, noteID.uuidString, source,
                                 status.rawValue, seconds, text, hash])
            if status == .ready && db.changesCount > 0 {
                return try Self.markOwnSyncMeetingDirty(noteID, at: syncClock(), in: db)
            }
            return false
        }
        if dirty { notifySyncDirty() }
    }
}
