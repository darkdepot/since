import Darwin
import Foundation
import GRDB
import os
import SinceCore

/// One recovery/writer per data root. Readers share its catalog and immutable parts.
final class MeetingDatabase: Sendable {
    static let pendingAppSplitState = "pending-meet"
    let root: URL
    let db: DatabaseQueue
    struct ExpirySchedule {
        var id = UUID()
        var task: Task<Void, Never>?
        var retryAt: SuspendingClock.Instant?
        var closed = false
    }

    final class CatalogLease: Sendable {
        private let handle: OSAllocatedUnfairLock<FileHandle?>
        private let release: @Sendable (Int32) -> Void

        init(handle: FileHandle, release: @escaping @Sendable (Int32) -> Void) {
            self.handle = OSAllocatedUnfairLock(initialState: handle)
            self.release = release
        }

        func close() throws {
            guard let file = handle.withLock({ file -> FileHandle? in
                defer { file = nil }
                return file
            }) else { return }
            release(file.fileDescriptor)
            try file.close()
        }

        deinit { try? close() }
    }

    private struct LeaseState: Sendable {
        var locked = false
        var closed = false
        var duplicates = 0
    }

    let deletionLock = NSLock()
    let expiryTask = OSAllocatedUnfairLock(initialState: ExpirySchedule())
    // Serializes catalog lifecycle SQLite work (`create`, `finishRecording`, `beginDeletion`, `close`).
    // Never hold this lock in `duplicateLease()`: capture callbacks must not wait on SQLite I/O.
    private let catalogLock = NSLock()
    private let catalogClosed = OSAllocatedUnfairLock(initialState: false)
    // Memory-only state for the flock lease; never held across SQLite I/O.
    private let leaseState = OSAllocatedUnfairLock(initialState: LeaseState())
    private let lease: FileHandle
    struct ActivePackTemporary: Hashable, Sendable {
        let meeting: UUID
        let name: String
    }

    let recoveredOnOpen = OSAllocatedUnfairLock(initialState: [StoredRecording]())
    /// Interrupted recordings whose files recovery couldn't read. They stay `recording` until a later open.
    let skippedOnOpen = OSAllocatedUnfairLock(initialState: Set<UUID>())
    let activePackTemporaries = OSAllocatedUnfairLock(initialState: Set<ActivePackTemporary>())
    private let queuedDeadline = OSAllocatedUnfairLock<SuspendingClock.Instant?>(initialState: nil)
    private let busy = OSAllocatedUnfairLock(initialState: false)
    private let registering = OSAllocatedUnfairLock(initialState: Set<Channel>())

    func waitingOnBusyDatabase(_ ch: Channel) -> Bool {
        busy.withLock { $0 } && registering.withLock { $0.contains(ch) }
    }

    let clock: any RecordingDeadlineClock
    let probe: WriteProbe

    init(root: URL, continuations: Set<UUID> = [], clock: any RecordingDeadlineClock = SuspendingClock(), probe: @escaping WriteProbe) throws {
        self.clock = clock
        self.root = root
        self.probe = probe
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(root.appending(path: EngineDirectory.lockFileName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MeetingAudioError.unavailable }
        lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw MeetingAudioError.busy }
        leaseState.withLock { $0.locked = true }
        var config = Configuration()
        config.journalMode = .wal
        // SQLite's stock timeout counts requested sleeps. On the utility queue
        // macOS may coalesce those sleeps past the writer's four-second deadline.
        let busyDeadline = OSAllocatedUnfairLock(initialState: clock.now)
        config.busyMode = .callback { [queuedDeadline, busy] attempt in
            if queuedDeadline.withLock({ $0 != nil }) { busy.withLock { $0 = true } }
            let deadline = busyDeadline.withLock { deadline in
                if attempt == 0 { deadline = queuedDeadline.withLock { $0 } ?? clock.deadline(for: .database(nil)) }
                return deadline
            }
            if clock.now >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.02)
            return clock.now < deadline
        }
        db = try DatabaseQueue(path: root.appending(path: EngineDirectory.databaseFileName).path, configuration: config)
        // GRDB sets synchronous=NORMAL when it enables WAL on the main connection.
        try db.writeWithoutTransaction(Self.configureDurability)
        try cleanIncompleteBackups()
        try migrate()
        try resumeDeletions()
        let scratch = root.appending(path: "AnalysisScratch")
        if fm.fileExists(atPath: scratch.path) { try fm.removeItem(at: scratch) }
        let recovered = try recover(continuations: continuations)
        do { try expireCutPieces(now: Date()) }
        catch {
            // A failed cleanup is retryable via expireCutPieces or on the next open.
            // Only defer a failure that has a durable expiry decision.
            let pending = try db.read { try Int.fetchOne($0, sql: "SELECT 1 FROM splitJournal WHERE kind='expire'") }
            if pending == nil { throw error }
        }
        recoveredOnOpen.withLock { $0 = recovered }
        try db.write { db in
            try db.execute(sql: """
                UPDATE runs SET status='failed'
                WHERE status='running' OR (kind='trial' AND status='queued' AND publication IS NULL)
                """)
            try db.execute(sql: "UPDATE attempts SET outcome='interrupted' WHERE outcome IS NULL")
        }
    }

    static func configureDurability(_ db: Database) throws {
        try db.execute(sql: "PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA secure_delete=ON")
    }

    private func migrate() throws {
        let migrations = [Self.recordingSchema, Self.analysisSchema, """
            ALTER TABLE gaps ADD COLUMN kind TEXT NOT NULL DEFAULT 'loss'
                CHECK(kind IN ('loss','macAccessDenied','macNoData','stopEdge'));
            """, Self.reviewSchema, """
            CREATE TABLE gaps_v5(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
              kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge')),
              PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
              FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
            INSERT INTO gaps_v5(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
            DROP TABLE gaps;
            ALTER TABLE gaps_v5 RENAME TO gaps;
            """, """
            CREATE TABLE gaps_v6(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
              kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge','sleep','wakeEdge')),
              reason TEXT CHECK(reason IN ('overflow','diskDelay','databaseBusy','noPackets','unreadable')),
              unreadablePart INTEGER,
              PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
              FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
            INSERT INTO gaps_v6(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
            DROP TABLE gaps;
            ALTER TABLE gaps_v6 RENAME TO gaps;
            CREATE INDEX unreadable_parts ON gaps(meeting,channel,unreadablePart) WHERE unreadablePart IS NOT NULL;
            """, Self.versionedRunsSchema, """
            ALTER TABLE assignments ADD COLUMN transferred INTEGER NOT NULL DEFAULT 0 CHECK(transferred IN (0,1));
            ALTER TABLE runs ADD COLUMN untransferred INTEGER NOT NULL DEFAULT 0 CHECK(untransferred >= 0);
            """, """
            ALTER TABLE turns ADD COLUMN guessed INTEGER
                CHECK(guessed IS NULL OR (channel='remote' AND guessed IN (0,1)));
            """, """
            ALTER TABLE runs ADD COLUMN echo TEXT;
            ALTER TABLE runs ADD COLUMN rawMicSaved INTEGER NOT NULL DEFAULT 0 CHECK(rawMicSaved IN (0,1));
            UPDATE runs SET rawMicSaved=1 WHERE nextStep>1;
            """, Self.referenceSchema, """
            CREATE TABLE meetingDevices(
              meeting TEXT NOT NULL REFERENCES meetings(id), role TEXT NOT NULL CHECK(role IN ('microphone','output')),
              startUS INTEGER NOT NULL CHECK(startUS >= 0 AND (role='output' OR startUS=0)),
              name TEXT NOT NULL, connection TEXT NOT NULL CHECK(connection IN ('builtIn','usb','bluetooth','monitor','other')),
              latencyUS INTEGER NOT NULL CHECK(latencyUS >= 0));
            CREATE INDEX meetingDeviceTimeline ON meetingDevices(meeting,role,startUS);
            CREATE UNIQUE INDEX meetingMicrophone ON meetingDevices(meeting) WHERE role='microphone';
            """, "ALTER TABLE assignments ADD COLUMN lastWord INTEGER", """
            CREATE TABLE echoParts(
              run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
              startUS INTEGER NOT NULL CHECK(startUS >= 0),
              leadUS INTEGER NOT NULL CHECK(leadUS BETWEEN -1000000 AND 1000000),
              measured INTEGER NOT NULL CHECK(measured IN (0,1)),
              PRIMARY KEY(run,startUS));
            """, """
            ALTER TABLE people ADD COLUMN externalID TEXT;
            ALTER TABLE people ADD COLUMN linkedAtAssignment INTEGER;
            ALTER TABLE assignments ADD COLUMN selectedWords BLOB;
            CREATE INDEX assignmentPerson ON assignments(person);
            """, """
            CREATE TABLE deletedMeetings(id TEXT PRIMARY KEY NOT NULL,
              pending INTEGER NOT NULL DEFAULT 1 CHECK(pending IN (0,1)));
            """, """
            CREATE TABLE recordingJoins(
              part TEXT PRIMARY KEY NOT NULL,
              run TEXT NOT NULL UNIQUE REFERENCES runs(id) ON DELETE CASCADE,
              offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
            """, """
            CREATE TABLE splitJournal(
              id TEXT PRIMARY KEY NOT NULL, source TEXT NOT NULL, target TEXT NOT NULL,
              cutUS INTEGER NOT NULL, outcome TEXT NOT NULL, files BLOB NOT NULL, people BLOB, unreadable BLOB,
              state TEXT NOT NULL CHECK(state IN ('prepared','pending-meet','done')));
            """, Self.cutSchema, Self.voiceMemorySchema, Self.voiceNamesSchema, Self.voiceRejectionsSchema, """
            CREATE TABLE recordingJoins_v23(
              part TEXT PRIMARY KEY NOT NULL,
              run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
              offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
            INSERT INTO recordingJoins_v23(part, run, offsetUS) SELECT part, run, offsetUS FROM recordingJoins;
            DROP TABLE recordingJoins;
            ALTER TABLE recordingJoins_v23 RENAME TO recordingJoins;
            CREATE INDEX recordingJoinsRun ON recordingJoins(run);
            """, Self.packedAudioSchema, "", Self.timelineEditSchema] // Index 24 executed via applySpeakerEditStampMigration.
        let version = try db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
        guard migrations.indices.contains(version) || version == migrations.count else {
            throw MeetingAudioError.incompatibleSchema
        }
        for index in version..<migrations.count {
            try backupBeforeMigration(step: index + 1)
            try db.write { db in
                // Complete pre-release v11 catalogs only after backing up their original schema.
                if index == 11, try !db.tableExists("syntheticVoiceMeetings") {
                    try db.execute(sql: Self.syntheticMeetingSchema)
                }
                if index == 24 {
                    try Self.applySpeakerEditStampMigration(db)
                } else {
                    try db.execute(sql: migrations[index])
                }
                if index == 3 {
                    let older = try String.fetchAll(db, sql: """
                        SELECT id FROM meetings WHERE outcome != 'recording'
                        AND NOT EXISTS (SELECT 1 FROM runs WHERE meeting=meetings.id)
                        """)
                    for id in older {
                        // The original Stop time was not recorded by the earlier schema.
                        try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt) VALUES (?,?,0)",
                                       arguments: [UUID().uuidString, id])
                    }
                }
                try db.execute(sql: "PRAGMA user_version=\(index + 1)")
            }
        }
        // A catalog restored from a stripped migration backup lacks the voiceFingerprints table.
        try db.write { db in
            if try !db.tableExists("voiceFingerprints") {
                try db.execute(sql: Self.voiceMemorySchema)
            }
        }
    }

    static let voiceMemorySchema = """
        CREATE TABLE IF NOT EXISTS voiceFingerprints(
          run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
          voice INTEGER NOT NULL,
          modelVersion TEXT NOT NULL,
          inputHash TEXT NOT NULL,
          mixed INTEGER NOT NULL CHECK(mixed IN (0,1)),
          vector BLOB NOT NULL,
          PRIMARY KEY(run, voice));
        """

    static let voiceNamesSchema = """
        CREATE TABLE voiceNames(
          run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
          voice INTEGER NOT NULL,
          externalID TEXT NOT NULL,
          PRIMARY KEY(run, voice));
        CREATE INDEX voiceNamesPerson ON voiceNames(externalID);
        """

    static let voiceRejectionsSchema = """
        CREATE TABLE voiceRejections(
          id INTEGER PRIMARY KEY,
          run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
          voice INTEGER NOT NULL,
          externalID TEXT NOT NULL,
          transferred INTEGER NOT NULL DEFAULT 0 CHECK(transferred IN (0,1)),
          UNIQUE(run, voice, externalID));
        CREATE INDEX voiceRejectionsRun ON voiceRejections(run, id);
        CREATE INDEX voiceRejectionsPerson ON voiceRejections(externalID);
        """

    static let packedAudioSchema = """
        CREATE TABLE packedAudio(
          meeting TEXT NOT NULL,
          channel TEXT NOT NULL CHECK(channel IN ('mic','remote')),
          sha256 TEXT NOT NULL,
          frames INTEGER NOT NULL CHECK(frames >= 0),
          verifiedAt REAL,
          state TEXT NOT NULL CHECK(state IN ('remote','ready','removing','removed')),
          keepOriginal INTEGER NOT NULL DEFAULT 0 CHECK(keepOriginal IN (0,1)),
          unreadableParts TEXT,
          PRIMARY KEY(meeting, channel),
          FOREIGN KEY(meeting, channel) REFERENCES tracks(meeting, channel));
        """

    static let timelineEditSchema = """
        CREATE TABLE IF NOT EXISTS meetingTimeline(
          meeting TEXT PRIMARY KEY NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
          editedAt INTEGER,
          writer TEXT,
          editID TEXT,
          history TEXT NOT NULL DEFAULT '[]');
        CREATE TABLE IF NOT EXISTS cut_packedAudio(
          piece TEXT NOT NULL,
          meeting TEXT NOT NULL,
          channel TEXT NOT NULL CHECK(channel IN ('mic','remote')),
          sha256 TEXT NOT NULL,
          frames INTEGER NOT NULL CHECK(frames >= 0),
          unreadableParts TEXT,
          PRIMARY KEY(piece, channel));
        CREATE INDEX IF NOT EXISTS piece_packedAudio ON cut_packedAudio(piece);
        """

    struct CutPackedAudio: Equatable, Sendable {
        let piece: UUID
        let meeting: UUID
        let channel: Channel
        let file: URL
        let sha256: String
        let frames: Int64
        let unreadableParts: Set<Int>
    }

    static func nextTimelineEditTimestamp(_ db: Database, meeting: String, supplied: Int64?, now: Date) throws -> Int64 {
        if let supplied { return supplied }
        let nowUS = Int64((now.timeIntervalSince1970 * 1_000_000).rounded())
        let prev = (try? Int64.fetchOne(db, sql: "SELECT editedAt FROM meetingTimeline WHERE meeting=?", arguments: [meeting])) ?? 0
        return max(nowUS, prev + 1)
    }

    static func recordTimelineEdit(
        _ db: Database,
        meeting: UUID,
        operation: UUID,
        copyTo target: UUID? = nil,
        editedAt: Int64?,
        writer: String?,
        now: Date
    ) throws {
        guard try db.tableExists("meetingTimeline") else { return }
        let id = meeting.uuidString
        let stamp = try nextTimelineEditTimestamp(db, meeting: id, supplied: editedAt, now: now)
        let normalizedWriter = writer?.isEmpty == false ? writer : nil
        var history: [String] = []
        if let raw = try String.fetchOne(db, sql: "SELECT history FROM meetingTimeline WHERE meeting=?", arguments: [id]),
           let decoded = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
            history = decoded
        }
        let opString = operation.uuidString
        if !history.contains(opString) {
            history.append(opString)
        }
        let historyJSON = String(decoding: try JSONEncoder().encode(history), as: UTF8.self)
        try db.execute(sql: """
            INSERT OR REPLACE INTO meetingTimeline(meeting, editedAt, writer, editID, history)
            VALUES (?, ?, ?, ?, ?)
            """, arguments: [id, stamp, normalizedWriter, opString, historyJSON])
        if let target {
            try db.execute(sql: """
                INSERT OR REPLACE INTO meetingTimeline(meeting, editedAt, writer, editID, history)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [target.uuidString, stamp, normalizedWriter, opString, historyJSON])
        }
    }

    private static func applySpeakerEditStampMigration(_ db: Database) throws {
        for table in ["assignments", "cut_assignments", "voiceRejections"] where try db.tableExists(table) {
            let columns = Set(try db.columns(in: table).map(\.name))
            if !columns.contains("editedAt") {
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN editedAt INTEGER")
            }
            if !columns.contains("writer") {
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN writer TEXT")
            }
        }
    }

    func cleanIncompleteBackups() throws {
        let dir = root.appending(path: "Backups")
        guard try Self.hasDirectory(dir) else { return }
        let fm = FileManager.default
        var removed = false
        for url in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix("creating-") {
            try fm.removeItem(at: url)
            removed = true
        }
        if removed { try PartFile.syncDirectory(dir) }
    }

    func backupBeforeMigration(step: Int) throws {
        let fm = FileManager.default
        let dir = root.appending(path: "Backups")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "before-\(step)-\(UUID().uuidString).sqlite"
        let temporary = dir.appending(path: "creating-" + name)
        let backup = dir.appending(path: name)
        let copy = try DatabaseQueue(path: temporary.path)
        do {
            try db.backup(to: copy)
            try probe(.mic, .beforeBackupStrip)
            try copy.writeWithoutTransaction(Self.configureDurability)
            try copy.write { backupDB in
                if try backupDB.tableExists("voiceFingerprints") {
                    try backupDB.execute(sql: "DROP TABLE voiceFingerprints")
                }
            }
            try copy.writeWithoutTransaction { backupDB in
                _ = try backupDB.checkpoint(.truncate)
                try backupDB.execute(sql: "PRAGMA journal_mode=DELETE")
            }
            try copy.close()
        } catch {
            try? copy.close()
            throw error
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(filePath: temporary.path + suffix)
            if fm.fileExists(atPath: sidecar.path) { try? fm.removeItem(at: sidecar) }
        }
        let handle = try FileHandle(forWritingTo: temporary)
        guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 else {
            try? handle.close()
            throw MeetingAudioError.unavailable
        }
        try handle.close()
        try probe(.mic, .beforeBackupRename)
        guard renamex_np(temporary.path, backup.path, UInt32(RENAME_EXCL)) == 0 else {
            throw MeetingAudioError.unavailable
        }
        try PartFile.syncDirectory(dir)
        try PartFile.syncDirectory(root)
    }

    static let recordingSchema = """
        CREATE TABLE meetings(id TEXT PRIMARY KEY NOT NULL, outcome TEXT NOT NULL);
        CREATE TABLE tracks(meeting TEXT NOT NULL REFERENCES meetings(id), channel TEXT NOT NULL,
          confirmed INTEGER NOT NULL DEFAULT 0, closed INTEGER NOT NULL DEFAULT 0,
          unknownTail INTEGER NOT NULL DEFAULT 0, finished INTEGER NOT NULL DEFAULT 0,
          stopConfirmed INTEGER, stopped INTEGER, notified INTEGER,
          PRIMARY KEY(meeting, channel));
        CREATE TABLE parts(meeting TEXT NOT NULL, channel TEXT NOT NULL, number INTEGER NOT NULL,
          startUS INTEGER NOT NULL, samples INTEGER NOT NULL, sha256 TEXT NOT NULL,
          PRIMARY KEY(meeting, channel, number), FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
        CREATE TABLE gaps(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
          PRIMARY KEY(meeting, channel, startUS), CHECK(endUS > startUS),
          FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
        """

    func folder(_ id: UUID) -> URL { root.appending(path: "Meetings").appending(path: id.uuidString) }
    func folder(_ id: UUID, _ ch: Channel) -> URL { folder(id).appending(path: ch.rawValue) }
    func packedFile(_ id: UUID, _ ch: Channel) -> URL { Self.packedFile(root: root, meeting: id, channel: ch) }

    /// Compares two folder URLs by standardized path so differing `directoryHint` trailing slashes match.
    package static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    static func packedFile(root: URL, meeting: UUID, channel: Channel) -> URL {
        root.appending(path: "Meetings").appending(path: meeting.uuidString).appending(path: "\(channel.rawValue).m4a")
    }

    static func packedAudio(_ db: Database, meeting: UUID, channel: Channel, root: URL) throws -> PackedAudio? {
        guard try db.tableExists("packedAudio") else { return nil }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT sha256, frames, verifiedAt, state, keepOriginal, unreadableParts
            FROM packedAudio WHERE meeting=? AND channel=?
            """, arguments: [meeting.uuidString, channel.rawValue]) else { return nil }
        guard let state = PackedAudioState(rawValue: row["state"]) else { throw MeetingAudioError.unavailable }
        let unreadable: Set<Int>
        if let raw: String = row["unreadableParts"], !raw.isEmpty {
            unreadable = Set(try JSONDecoder().decode([Int].self, from: Data(raw.utf8)))
        } else {
            unreadable = []
        }
        var file = packedFile(root: root, meeting: meeting, channel: channel)
        // During pending-meet / done cleanup, a newly packed m4a lives in `stage-<op>/<ch>.m4a`
        // until `cleanSplit` atomically renames it into place.
        if try db.tableExists("splitJournal"),
           let opString = try String.fetchOne(db, sql: """
               SELECT id FROM splitJournal WHERE source=? AND kind!='expire' AND state!='prepared' LIMIT 1
               """, arguments: [meeting.uuidString]) {
            let staged = root.appending(path: "Meetings").appending(path: meeting.uuidString)
                .appending(path: "stage-" + opString).appending(path: "\(channel.rawValue).m4a")
            if FileManager.default.fileExists(atPath: staged.path) {
                file = staged
            }
        }
        return PackedAudio(
            meeting: meeting,
            channel: channel,
            file: file,
            sha256: row["sha256"],
            frames: row["frames"],
            verifiedAt: row["verifiedAt"],
            state: state,
            keepOriginal: row["keepOriginal"],
            unreadableParts: unreadable
        )
    }

    static func cutPackedAudio(_ db: Database, piece: UUID, channel: Channel, root: URL) throws -> CutPackedAudio? {
        guard try db.tableExists("cut_packedAudio") else { return nil }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT meeting, sha256, frames, unreadableParts FROM cut_packedAudio WHERE piece=? AND channel=?
            """, arguments: [piece.uuidString, channel.rawValue]),
              let meeting = UUID(uuidString: row["meeting"]) else { return nil }
        let unreadable: Set<Int>
        if let raw: String = row["unreadableParts"], !raw.isEmpty {
            unreadable = Set(try JSONDecoder().decode([Int].self, from: Data(raw.utf8)))
        } else {
            unreadable = []
        }
        let file = root.appending(path: "Meetings").appending(path: meeting.uuidString)
            .appending(path: "cut").appending(path: piece.uuidString).appending(path: "\(channel.rawValue).m4a")
        return CutPackedAudio(
            piece: piece,
            meeting: meeting,
            channel: channel,
            file: file,
            sha256: row["sha256"],
            frames: row["frames"],
            unreadableParts: unreadable
        )
    }

    func packedAudio(_ id: UUID, _ ch: Channel) throws -> PackedAudio? {
        try db.read { try Self.packedAudio($0, meeting: id, channel: ch, root: root) }
    }

    /// Atomically moves staged packed `.m4a` tracks into `Meetings/<source>/` and removes stale
    /// `.m4a` files for channels that no longer have a `packedAudio` row. Idempotent on crash retry.
    func finalizePackedAudioFiles(_ db: Database, source: UUID, operation: UUID) throws {
        let fm = FileManager.default
        let stage = staging(source, operation)
        var touched = false
        for ch in [Channel.mic, .remote] {
            let staged = stage.appending(path: "\(ch.rawValue).m4a")
            let destination = packedFile(source, ch)
            if fm.fileExists(atPath: staged.path) {
                try probe(ch, .splitFileRemoved)
                guard rename(staged.path, destination.path) == 0 else {
                    throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
                }
                touched = true
            } else if try Self.packedAudio(db, meeting: source, channel: ch, root: root) == nil {
                do {
                    try fm.removeItem(at: destination)
                    touched = true
                } catch CocoaError.fileNoSuchFile {}
            }
        }
        if touched, try Self.hasDirectory(folder(source)) {
            try PartFile.syncDirectory(folder(source))
        }
    }

    func removePackedAudioFiles(_ id: UUID) throws {
        let fm = FileManager.default
        var removed = false
        for ch in [Channel.mic, .remote] {
            let file = packedFile(id, ch)
            do {
                try fm.removeItem(at: file)
                removed = true
            } catch CocoaError.fileNoSuchFile {}
        }
        if removed, try Self.hasDirectory(folder(id)) {
            try PartFile.syncDirectory(folder(id))
        }
    }

    /// Matches only hidden temporary m4a files created by `packTrack` for `channel`.
    static func isTemporaryPackedFile(_ name: String, channel: Channel) -> Bool {
        let prefix = ".\(channel.rawValue)-"
        let suffix = ".tmp.m4a"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        guard start < end else { return false }
        return UUID(uuidString: String(name[start..<end])) != nil
    }

    /// Removes leftover temporary `.tmp.m4a` files from interrupted compressions of `channel` in `meetingDir`.
    /// Leaves active in-flight temporaries, symlinks, directories, WAVs, other channels, and final `.m4a` files untouched.
    func cleanStalePackedTemporaries(in meetingDir: URL, meeting: UUID, channel: Channel) throws {
        let entries = try FileManager.default.contentsOfDirectory(
            at: meetingDir,
            includingPropertiesForKeys: nil,
            options: []
        )
        let active = activePackTemporaries.withLock { $0 }
        var removed = false
        for url in entries {
            let name = url.lastPathComponent
            guard Self.isTemporaryPackedFile(name, channel: channel) else { continue }
            guard !active.contains(ActivePackTemporary(meeting: meeting, name: name)) else { continue }
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            if unlink(url.path) == 0 {
                removed = true
            } else if errno != ENOENT {
                throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
            }
        }
        if removed { try PartFile.syncDirectory(meetingDir) }
    }

    /// A duplicate shares the flock until the last catalog connection closes.
    func duplicateLease() -> CatalogLease? {
        leaseState.withLock { state in
            guard !state.closed else { return nil }
            let fd = fcntl(lease.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { return nil }
            state.duplicates += 1
            let leaseState = self.leaseState
            return CatalogLease(handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true)) { fd in
                leaseState.withLock { state in
                    state.duplicates -= 1
                    if state.locked && state.closed && state.duplicates == 0 {
                        flock(fd, LOCK_UN)
                    }
                }
            }
        }
    }

    static func hasConflictingJournal(_ db: Database, meetings: [String]) throws -> Bool {
        if try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE kind!='expire'") != nil { return true }
        for id in meetings {
            if try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE ? IN (source,target)", arguments: [id]) != nil {
                return true
            }
        }
        return false
    }

    // Never acquire `catalogLock` here: callers already run inside GRDB's DatabaseQueue,
    // while `create`, `finishRecording`, `beginDeletion`, and `close` acquire `catalogLock` before `db`.
    func updateExpiryTask(_ update: @Sendable (inout ExpirySchedule) -> Void) {
        expiryTask.withLock { state in
            guard !state.closed else { return }
            update(&state)
        }
    }

    func close() throws {
        try catalogLock.withLock {
            guard !catalogClosed.withLock({ $0 }) else { return }
            let skipped = skippedOnOpen.withLock { $0 }
            guard try ids("outcome = 'recording'").allSatisfy(skipped.contains) else { throw MeetingAudioError.busy }
            expiryTask.withLock { state in
                state.closed = true
                state.task?.cancel()
                state.task = nil
                state.retryAt = nil
            }
            try db.close()
            catalogClosed.withLock { $0 = true }
            try leaseState.withLock { state in
                guard !state.closed else { return }
                state.closed = true
                // Unlock only when no duplicate lease remains alive so a concurrent posix_spawn
                // cannot keep meetings.lock held until exec, while an active device writer keeps
                // the catalog locked until its last write closes.
                if state.locked && state.duplicates == 0 {
                    flock(lease.fileDescriptor, LOCK_UN)
                }
                try lease.close()
            }
        }
    }

    deinit {
        leaseState.withLock { state in
            guard state.locked && !state.closed else { return }
            state.closed = true
            if state.duplicates == 0 {
                flock(lease.fileDescriptor, LOCK_UN)
            }
        }
    }

    // Serialize with Stop through its final snapshot, but leave backup I/O outside this lock.
    func beginDeletion(_ id: UUID) throws -> Bool {
        try? retryDoneSplitCleanup()
        return try catalogLock.withLock {
            guard !catalogClosed.withLock({ $0 }) else { throw MeetingAudioError.closed }
            return try db.write { db in
                let key: StatementArguments = [id.uuidString]
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE ? IN (source,target)", arguments: key) == nil
                else { throw MeetingAudioError.busy }
                let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: key)
                guard let outcome else {
                    return try Bool.fetchOne(db, sql: "SELECT pending FROM deletedMeetings WHERE id=?", arguments: key) == true
                }
                guard outcome != "recording" else { throw MeetingAudioError.recordingInProgress }
                let ranges = try Self.deletionRanges(db, id)
                try db.execute(sql: "INSERT INTO deletedMeetings(id,ranges) VALUES (?,?)",
                               arguments: [id.uuidString, try JSONEncoder().encode(ranges)])
                try Self.eraseRows(in: db, meeting: id)
                return true
            }
        }
    }

    func finishRecording(_ id: UUID, end: Int64, stoppedAt: TimeInterval) throws -> StoredRecording {
        try catalogLock.withLock {
            guard !catalogClosed.withLock({ $0 }) else { throw MeetingAudioError.closed }
            try finalize(id, end: end, stoppedAt: stoppedAt)
            return try snapshot(id)
        }
    }

    func create(_ id: UUID) throws {
        try catalogLock.withLock {
            guard !catalogClosed.withLock({ $0 }) else { throw MeetingAudioError.closed }
            let used = try db.read { db in
                try Int.fetchOne(db, sql: """
                    SELECT 1 FROM meetings WHERE id=? UNION ALL SELECT 1 FROM deletedMeetings WHERE id=?
                    UNION ALL SELECT 1 FROM splitJournal WHERE target=?
                    """, arguments: [id.uuidString, id.uuidString, id.uuidString]) != nil
            }
            guard !used else { throw MeetingAudioError.unavailable }
            try createFilesAndRows(id)
        }
    }

    private func createFilesAndRows(_ id: UUID) throws {
        let fm = FileManager.default
        let dir = folder(id)
        try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        for ch in [Channel.mic, .remote] {
            try fm.createDirectory(at: folder(id, ch), withIntermediateDirectories: false)
        }
        // Allocated bytes, released before Stop or recovery so SQLite can record a partial close.
        let reserve = dir.appending(path: "close.reserve")
        try Data(repeating: 0xA5, count: 512 * 1024).write(to: reserve)
        let file = try FileHandle(forWritingTo: reserve)
        guard fcntl(file.fileDescriptor, F_FULLFSYNC) == 0 else { throw MeetingAudioError.unavailable }
        try file.close()
        try PartFile.syncDirectory(dir)
        try PartFile.syncDirectory(dir.deletingLastPathComponent())
        try PartFile.syncDirectory(root)
        try db.write { db in
            try db.execute(sql: "INSERT INTO meetings VALUES (?, 'recording')", arguments: [id.uuidString])
            for ch in [Channel.mic, .remote] {
                try db.execute(sql: "INSERT INTO tracks(meeting,channel) VALUES (?,?)", arguments: [id.uuidString, ch.rawValue])
            }
        }
    }

    func releaseReserve(_ id: UUID) throws {
        let file = folder(id).appending(path: "close.reserve")
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    static func nextPartNumber(_ db: Database, _ id: UUID, _ ch: Channel) throws -> Int {
        // A deleted unreadable part still owns its sequence number.
        try Int.fetchOne(db, sql: """
            SELECT COALESCE(MAX(n),-1)+1 FROM (
              SELECT MAX(number) AS n FROM parts WHERE meeting=? AND channel=?
              UNION ALL
              SELECT MAX(unreadablePart) FROM gaps WHERE meeting=? AND channel=? AND unreadablePart IS NOT NULL)
            """, arguments: [id.uuidString, ch.rawValue, id.uuidString, ch.rawValue])!
    }

    // Set the deadline before entering the shared queue. Both tracks' waits then
    // run concurrently even though only one can enter BEGIN IMMEDIATE at a time.
    private func recordingWrite(_ id: UUID, _ ch: Channel, replay: Bool,
                                write: RecordingWrite? = nil, afterCommit: (() -> Void)? = nil,
                                _ update: (Database) throws -> Void) throws {
        let deadline = clock.deadline(for: .database(ch))
        _ = registering.withLock { $0.insert(ch) }
        defer { _ = registering.withLock { $0.remove(ch) } }
        try db.writeWithoutTransaction { db in
            guard write?.isRetired != true else { throw MeetingAudioError.closed }
            let pending = replay ? try deferredGaps(id, ch) : []
            queuedDeadline.withLock { $0 = deadline }
            defer { queuedDeadline.withLock { $0 = nil }; busy.withLock { $0 = false } }
            try db.inTransaction(.immediate) {
                guard write?.isRetired != true else { throw MeetingAudioError.closed }
                try Self.applyDeferredGaps(pending, db, id, ch)
                try update(db)
                return .commit
            }
            afterCommit?()
            for entry in pending {
                if let marker = entry.marker { try? FileManager.default.removeItem(at: marker) }
            }
        }
    }

    func register(_ part: AudioPart, _ id: UUID, _ ch: Channel, replay: Bool = false,
                  write: RecordingWrite? = nil) throws {
        try recordingWrite(id, ch, replay: replay, write: write) { db in
            let key: StatementArguments = [id.uuidString, ch.rawValue]
            guard let previous = try Int64.fetchOne(db, sql: "SELECT confirmed FROM tracks WHERE meeting=? AND channel=? AND finished=0", arguments: key),
                  previous <= part.startUS,
                  try Self.nextPartNumber(db, id, ch) == part.number
            else { throw MeetingAudioError.invalidBuffer }
            try Self.addGap(db, id, ch, previous, part.startUS)
            try db.execute(sql: "INSERT INTO parts VALUES (?,?,?,?,?,?)",
                           arguments: [id.uuidString, ch.rawValue, part.number, part.startUS, part.sampleCount, part.sha256])
            let end = PCMClock.time(try PCMClock.frame(part.startUS) + Int64(part.sampleCount))
            try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=? AND channel=?",
                           arguments: [end, id.uuidString, ch.rawValue])
        }
    }

    static func addGap(_ db: Database, _ id: UUID, _ ch: Channel, _ start: Int64, _ end: Int64,
                       kind: AudioGap.Kind = .loss, reason: AudioGap.Reason? = nil) throws {
        guard start < end else { return }
        try db.execute(sql: "INSERT INTO gaps(meeting,channel,startUS,endUS,kind,reason) VALUES (?,?,?,?,?,?)",
                       arguments: [id.uuidString, ch.rawValue, start, end, kind.rawValue, reason?.rawValue])
    }

    @discardableResult
    func markUnreadable(_ part: AudioPart, _ id: UUID, _ ch: Channel) throws -> Bool {
        // Staged split prefixes and trim/restore tracks live outside the active channel folder
        // and can move while a reader still holds an earlier snapshot.
        guard Self.sameFolder(part.file.deletingLastPathComponent(), folder(id, ch)) else {
            return false
        }
        return try db.write { db in
            // A pending trim/restore cleanup may temporarily swap out the active channel folder.
            guard try Int.fetchOne(db, sql: """
                SELECT 1 FROM splitJournal WHERE source=? AND kind IN ('before','after','restore','merge') AND state!='prepared'
                """, arguments: [id.uuidString]) == nil else { return false }
            return try Self.markUnreadable(db, part, id, ch)
        }
    }

    @discardableResult
    static func markUnreadable(_ db: Database, _ part: AudioPart, _ id: UUID, _ ch: Channel) throws -> Bool {
        // A shorter prefix can now occupy the same number, timestamp and path.
        try db.execute(sql: "DELETE FROM parts WHERE meeting=? AND channel=? AND number=? AND startUS=? AND sha256=?",
                       arguments: [id.uuidString, ch.rawValue, part.number, part.startUS, part.sha256])
        guard db.changesCount == 1 else { return false }
        let end = PCMClock.time(try PCMClock.frame(part.startUS) + Int64(part.sampleCount))
        try Self.overlayLoss(db, id, ch, start: part.startUS, end: end, reason: .unreadable)
        try db.execute(sql: "UPDATE gaps SET unreadablePart=? WHERE meeting=? AND channel=? AND startUS=?",
                       arguments: [part.number, id.uuidString, ch.rawValue, part.startUS])
        try db.execute(sql: "UPDATE meetings SET outcome='partial' WHERE id=? AND outcome='saved'",
                       arguments: [id.uuidString])
        return true
    }

    // A route overlap can already cover some of the recorded PCM. Preserve the
    // pieces outside the replacement and the exact boundaries of reasoned losses.
    static func overlayLoss(_ db: Database, _ id: UUID, _ ch: Channel,
                                    start: Int64, end: Int64, reason: AudioGap.Reason?) throws {
        var start = start, end = end
        let rows = try Row.fetchAll(db, sql: """
            SELECT startUS,endUS,kind,reason FROM gaps WHERE meeting=? AND channel=?
              AND startUS <= ? AND endUS >= ? ORDER BY startUS
            """, arguments: [id.uuidString, ch.rawValue, end, start])
        for row in rows {
            let lo: Int64 = row["startUS"], hi: Int64 = row["endUS"]
            guard let kind = AudioGap.Kind(rawValue: row["kind"]) else { throw MeetingAudioError.unavailable }
            let oldReason = (row["reason"] as String?).flatMap(AudioGap.Reason.init)
            if reason == nil && oldReason != nil && kind == .loss {
                try Self.addGap(db, id, ch, start, min(end, lo))
                start = max(start, hi)
                continue
            }
            let merge = reason == nil && oldReason == nil && kind == .loss
            if !merge && (hi <= start || lo >= end) { continue }
            try db.execute(sql: "DELETE FROM gaps WHERE meeting=? AND channel=? AND startUS=?",
                           arguments: [id.uuidString, ch.rawValue, lo])
            if merge {
                start = min(lo, start)
                end = max(hi, end)
            } else {
                try Self.addGap(db, id, ch, lo, start, kind: kind, reason: oldReason)
                try Self.addGap(db, id, ch, end, hi, kind: kind, reason: oldReason)
            }
        }
        try Self.addGap(db, id, ch, start, end, reason: reason)
    }

    func recordMacOverlapLoss(_ id: UUID, _ overlap: Span, replay: Bool, write: RecordingWrite) throws {
        try probe(.remote, .beforeOverlap)
        try recordingWrite(id, .remote, replay: replay, write: write, afterCommit: write.didPersistOverlap) { db in
            guard try Bool.fetchOne(db, sql: "SELECT finished=0 FROM tracks WHERE meeting=? AND channel=?",
                                    arguments: [id.uuidString, Channel.remote.rawValue]) == true else { throw MeetingAudioError.closed }
            try Self.overlayLoss(db, id, .remote, start: overlap.startUS, end: overlap.endUS, reason: nil)
        }
        try probe(.remote, .overlapRegistered)
    }

    func registerGap(_ id: UUID, _ ch: Channel, _ gap: AudioGap, replay: Bool,
                     write: RecordingWrite? = nil) throws {
        try recordingWrite(id, ch, replay: replay, write: write) { db in
            guard let previous = try Int64.fetchOne(db, sql: """
                SELECT confirmed FROM tracks WHERE meeting=? AND channel=? AND finished=0
                """, arguments: [id.uuidString, ch.rawValue]), previous <= gap.span.startUS else {
                throw MeetingAudioError.invalidBuffer
            }
            try Self.addGap(db, id, ch, previous, gap.span.startUS)
            try Self.addGap(db, id, ch, gap.span.startUS, gap.span.endUS, kind: gap.kind, reason: gap.reason)
            try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=? AND channel=?",
                           arguments: [gap.span.endUS, id.uuidString, ch.rawValue])
        }
    }

    func replayBusyGaps(_ id: UUID, _ ch: Channel) throws {
        try recordingWrite(id, ch, replay: true) { _ in }
    }

    func deferWriterGap(_ gap: AudioGap, _ id: UUID, _ ch: Channel, part: URL? = nil, overlap: Bool = false,
                        write: RecordingWrite) throws {
        try probe(ch, .beforeDeferredGap)
        guard let gapWrite = write.beginGapWrite() else {
            if let part { try quarantine(part, id) }
            throw MeetingAudioError.closed
        }
        do {
            defer { gapWrite.leave() }
            try deferGap(gap, id, ch, part: part, overlap: overlap)
            if overlap { write.didPersistOverlap() }
        }
        try probe(ch, .afterDeferredGap)
    }

    private static func writeStop(_ db: Database, _ event: AdmissionStop, _ id: UUID) throws {
        try db.execute(sql: """
            UPDATE tracks SET stopConfirmed=?, stopped=?, notified=?
            WHERE meeting=? AND channel=? AND finished=0
            """, arguments: [event.confirmedUS, event.stoppedUS, event.notifiedUS, id.uuidString, event.channel.rawValue])
    }

    func recordStop(_ event: AdmissionStop, id: UUID) throws {
        try probe(event.channel, .beforeAdmissionStop)
        try db.write { db in try Self.writeStop(db, event, id) }
        try probe(event.channel, .admissionStopped)
    }

    func recordSourceStop(_ event: AdmissionStop, id: UUID, gap: AudioGap, writerReason: AudioGap.Reason?,
                          overlaps: [RecordingWrite]) throws {
        let ch = event.channel
        let key: StatementArguments = [id.uuidString, ch.rawValue]
        func confirmed(_ db: Database) throws -> Int64 {
            guard let end = try Int64.fetchOne(db, sql: "SELECT confirmed FROM tracks WHERE meeting=? AND channel=? AND finished=0",
                                               arguments: key) else { throw MeetingAudioError.closed }
            return end
        }
        func losses(after end: Int64) -> [AudioGap] {
            var losses: [AudioGap] = []
            if let span = Span(end, gap.span.startUS) {
                losses.append(AudioGap(span: span, kind: .loss, reason: writerReason))
            }
            if let span = Span(max(end, gap.span.startUS), gap.span.endUS) {
                losses.append(AudioGap(span: span, kind: .loss, reason: gap.reason))
            }
            return losses
        }
        do {
            try recordingWrite(id, ch, replay: true, afterCommit: {
                for write in overlaps { write.didPersistOverlap() }
            }) { db in
                let end = try confirmed(db)
                for loss in losses(after: end) {
                    try Self.addGap(db, id, ch, loss.span.startUS, loss.span.endUS, reason: loss.reason)
                }
                try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=? AND channel=?",
                               arguments: [max(end, gap.span.endUS), id.uuidString, ch.rawValue])
                for write in overlaps {
                    guard let span = write.pendingOverlap else { continue }
                    try Self.overlayLoss(db, id, ch, start: span.startUS, end: span.endUS, reason: nil)
                }
                try Self.writeStop(db, event, id)
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY {
            // WAL still allows a read. Existing durable markers will replay before these.
            try db.read { db in
                let pending = try deferredGaps(id, ch).filter { !$0.overlap }.map { $0.gap.span.endUS }
                let end = max(try confirmed(db), pending.max() ?? 0)
                for loss in losses(after: end) { try deferGap(loss, id, ch) }
                for write in overlaps {
                    guard let span = write.pendingOverlap else { continue }
                    try deferGap(AudioGap(span: span, kind: .loss), id, ch, overlap: true)
                    write.didPersistOverlap()
                }
            }
            // Both ranges are durable. If this short write also fails, Stop repeats the metadata.
            try? recordStop(event, id: id)
            return
        }
        try probe(ch, .admissionStopped)
    }

    func finishTrack(_ id: UUID, _ ch: Channel, end: Int64, stop: AdmissionStop?, closed: Bool,
                     tailReason: AudioGap.Reason? = nil) throws {
        try db.write { db in
            let key: StatementArguments = [id.uuidString, ch.rawValue]
            guard let row = try Row.fetchOne(db, sql: "SELECT confirmed, finished FROM tracks WHERE meeting=? AND channel=?", arguments: key)
            else { throw MeetingAudioError.missingMeeting }
            if row["finished"] as Bool { return }
            let confirmed: Int64 = row["confirmed"]
            try Self.addGap(db, id, ch, confirmed, end, reason: tailReason)
            try db.execute(sql: """
                UPDATE tracks SET closed=?, unknownTail=0, finished=1, stopConfirmed=?, stopped=?, notified=?
                WHERE meeting=? AND channel=?
                """, arguments: [closed, stop?.confirmedUS, stop?.stoppedUS, stop?.notifiedUS, id.uuidString, ch.rawValue])
        }
    }

    func finalize(_ id: UUID, end: Int64? = nil, stoppedAt: TimeInterval = Date().timeIntervalSince1970) throws {
        try db.write { db in
            let key: StatementArguments = [id.uuidString]
            // Until both writers finish, every unacknowledged tail is conservatively a loss.
            // Only an explicit Stop may certify the exact outstanding suffix on each clean track.
            if let end {
                for ch in [Channel.mic, .remote] {
                    let trackKey: StatementArguments = [id.uuidString, ch.rawValue]
                    guard let confirmed = try Int64.fetchOne(db, sql: """
                        SELECT confirmed FROM tracks
                        WHERE meeting=? AND channel=? AND closed=1 AND unknownTail=0 AND finished=1 AND stopped IS NULL
                        """, arguments: trackKey), confirmed > 0, confirmed < end else { continue }
                    let otherLoss = try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM gaps
                          WHERE meeting=? AND channel=? AND kind='loss' AND
                            (reason IS NOT NULL OR startUS != ? OR endUS != ?))
                        """, arguments: [id.uuidString, ch.rawValue, confirmed, end])
                    if otherLoss == false {
                        try db.execute(sql: """
                            UPDATE gaps SET kind='stopEdge'
                            WHERE meeting=? AND channel=? AND kind='loss' AND reason IS NULL AND startUS=? AND endUS=?
                            """, arguments: [id.uuidString, ch.rawValue, confirmed, end])
                        if db.changesCount == 1 {
                            try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=? AND channel=?",
                                           arguments: [end, id.uuidString, ch.rawValue])
                        }
                    }
                }
            }
            let clean = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM tracks
                WHERE meeting=? AND closed=1 AND unknownTail=0 AND finished=1 AND stopped IS NULL
                """, arguments: key)
            let gaps = try Int.fetchOne(db, sql: "SELECT count(*) FROM gaps WHERE meeting=? AND kind='loss'", arguments: key)
            try db.execute(sql: "UPDATE meetings SET outcome=? WHERE id=?",
                           arguments: [end != nil && clean == 2 && gaps == 0 ? "saved" : "partial", id.uuidString])
            try db.execute(sql: """
                INSERT INTO runs(id,meeting,stoppedAt,mode,publication) SELECT ?,?,?,?,1
                WHERE NOT EXISTS (SELECT 1 FROM visibleRuns WHERE meeting=?)
                """, arguments: [UUID().uuidString, id.uuidString, stoppedAt, DiarizationMode.recordingDefault.rawValue, id.uuidString])
        }
    }

    func ids(_ condition: String) throws -> [UUID] {
        try db.read { try String.fetchAll($0, sql: "SELECT id FROM meetings WHERE " + condition + " ORDER BY rowid DESC").map {
            guard let id = UUID(uuidString: $0) else { throw MeetingAudioError.unavailable }
            return id
        } }
    }

    func snapshot(_ id: UUID) throws -> StoredRecording {
        try db.read { try snapshot(id, in: $0) }
    }

    func snapshot(_ id: UUID, in db: Database) throws -> StoredRecording {
        guard let value = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [id.uuidString]),
              let outcome = RecordingOutcome(rawValue: value) else { throw MeetingAudioError.missingMeeting }
        // The old boundary file keeps its original name until Since confirms.
        let prefix = try String.fetchOne(db, sql: """
            SELECT target FROM splitJournal WHERE kind='split' AND source=? AND state!='prepared'
            """, arguments: [id.uuidString]).flatMap(UUID.init(uuidString:)).map { folder($0).appending(path: "prefix") }
        let stage = try String.fetchOne(db, sql: """
            SELECT id FROM splitJournal WHERE source=? AND kind IN ('before','after','restore','merge') AND state!='prepared'
            """, arguments: [id.uuidString]).flatMap(UUID.init(uuidString:)).map { staging(id, $0) }
        var tracks: [AudioTrack] = []
        var positions: [TrackPosition] = []
        for ch in [Channel.mic, .remote] {
            let key: StatementArguments = [id.uuidString, ch.rawValue]
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM parts WHERE meeting=? AND channel=? ORDER BY number", arguments: key)
            let directory = folder(id, ch)
            let stagedTrack = stage?.appending(path: ch.rawValue)
            let track = stagedTrack.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? directory
            let parts = rows.map { row -> AudioPart in
                let n: Int = row["number"], us: Int64 = row["startUS"]
                let name = PartFile.name(ch, n, us)
                var file = track.appending(path: name)
                if let staged = prefix?.appending(path: name), FileManager.default.fileExists(atPath: staged.path) {
                    file = staged
                }
                return AudioPart(number: n, startUS: us, sampleCount: row["samples"], file: file, sha256: row["sha256"])
            }
            let gaps = try Row.fetchAll(db, sql: "SELECT * FROM gaps WHERE meeting=? AND channel=? ORDER BY startUS", arguments: key)
            let audioGaps = try gaps.map { row in
                guard let span = Span(row["startUS"], row["endUS"]), let kind = AudioGap.Kind(rawValue: row["kind"])
                else { throw MeetingAudioError.unavailable }
                return AudioGap(span: span, kind: kind, reason: (row["reason"] as String?).flatMap(AudioGap.Reason.init))
            }
            tracks.append(AudioTrack(channel: ch, parts: parts, audioGaps: audioGaps))
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM tracks WHERE meeting=? AND channel=?", arguments: key)
            else { throw MeetingAudioError.unavailable }
            let stop = (row["stopped"] as Int64?).map { AdmissionStop(channel: ch, confirmedUS: row["stopConfirmed"],
                                                                       stoppedUS: $0, notifiedUS: row["notified"]) }
            positions.append(TrackPosition(channel: ch, confirmedUS: row["confirmed"], closed: row["closed"],
                                           unknownTail: row["unknownTail"], stop: stop))
        }
        return StoredRecording(id: id, outcome: outcome, tracks: tracks, positions: positions)
    }

    func checkTrackDirectory(_ id: UUID, _ channel: Channel) throws {
        for url in [folder(id).deletingLastPathComponent(), folder(id), folder(id, channel)] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw MeetingAudioError.unavailable
            }
        }
    }
}
