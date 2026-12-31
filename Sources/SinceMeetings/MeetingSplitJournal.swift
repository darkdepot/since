import Darwin
import Foundation
import GRDB
import SinceCore

/// The Since transaction is retried by operation ID. Only an explicit rejection rolls back the engine.
public struct PendingSplit: Sendable {
    public enum Kind: String, Sendable { case split, before, after, restore, expire, merge }
    public let kind: Kind
    public let operation: UUID
    public let source: UUID
    /// Second meeting for a split or merge, piece ID for trim, restore and expiry.
    public let meetingID: UUID
    public let cutUS: Int64
    public let people: [String: String]
    /// The engine has already rolled back. Only file cleanup needs a retry.
    public let appRejected: Bool
    /// Since has already committed. Only file and shadow-table cleanup needs a retry.
    public let appCommitted: Bool

    public init(kind: Kind, operation: UUID, source: UUID, meetingID: UUID, cutUS: Int64,
                people: [String: String], appRejected: Bool, appCommitted: Bool = false) {
        self.kind = kind
        self.operation = operation
        self.source = source
        self.meetingID = meetingID
        self.cutUS = cutUS
        self.people = people
        self.appRejected = appRejected
        self.appCommitted = appCommitted
    }
}

extension MeetingStore {
    /// The caller excludes both IDs until it resolves the Since transaction.
    public func splitRecording(_ meeting: UUID, at cut: Int64, into target: UUID, operation: UUID,
                               editedAt: Int64? = nil, writer: String? = nil) async throws -> PendingSplit {
        try await cutRecording(meeting, at: cut, target: target, operation: operation, trim: nil, now: Date(),
                               editedAt: editedAt, writer: writer)
    }

    /// Use the selected line's start for .before and its end for .after, or the waveform time.
    public func trimRecording(_ meeting: UUID, _ edge: TrimEdge, at cut: Int64, operation: UUID,
                              now: Date = Date(), editedAt: Int64? = nil, writer: String? = nil) async throws -> PendingSplit {
        try await cutRecording(meeting, at: cut, target: UUID(), operation: operation, trim: edge, now: now,
                               editedAt: editedAt, writer: writer)
    }

    private func cutRecording(_ meeting: UUID, at cut: Int64, target: UUID, operation: UUID,
                              trim: TrimEdge?, now: Date, editedAt: Int64?, writer: String?) async throws -> PendingSplit {
        await closePlayback(for: meeting)
        return try await Self.io {
            // Keep the catalog lease while WAV work runs off the recording writer's queue.
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try? disk.retryDoneSplitCleanup()
            let plan = try disk.db.write { db in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [meeting.uuidString, target.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let duration = try Self.validateSplit(db, meeting, at: cut, trimming: trim != nil)
                let recording = try disk.snapshot(meeting, in: db)
                if trim != nil && !recording.hasAudio { throw MeetingAudioError.invalidRange }
                return try disk.prepareSplit(db, recording, cut, target, operation, duration: duration, trim: trim)
            }
            try disk.probe(.mic, .splitPrepared)
            do {
                let staged = try disk.stageSplit(plan, target, source: meeting, operation: operation, trim: trim)
                return try disk.db.write { db in
                    let duration = try Self.validateSplit(db, meeting, at: cut, trimming: trim != nil)
                    // Abort before mutating the catalog if a damaged WAV's only intact audio lives in packed m4a.
                    for (ch, part) in staged.lost {
                        if let packed = try MeetingDatabase.packedAudio(db, meeting: meeting, channel: ch, root: disk.root),
                           packed.state != .remote,
                           !packed.unreadableParts.contains(part.number),
                           let partStart = try? PCMClock.frame(part.startUS),
                           partStart + Int64(part.sampleCount) <= packed.frames,
                           (try? PackedAudioCodec.verifyIntegrity(
                               file: packed.file,
                               expectedSHA256: packed.sha256,
                               expectedFrames: packed.frames
                           )) != nil {
                            throw MeetingAudioError.invalidWAV
                        }
                    }
                    try MeetingDatabase.saveSplitRows(db, meeting)
                    for (ch, part) in staged.lost {
                        try MeetingDatabase.markUnreadable(db, part, meeting, ch)
                    }
                    let split = try Self.splitAnalysis(db, source: meeting.uuidString, dest: target.uuidString,
                                                       cut: cut, duration: duration, trim: trim)
                    try staged.commit(db, meeting, target)
                    try MeetingDatabase.divideRanges(db, meeting, target, at: cut, duration: duration, trim: trim, runs: split.runs)
                    if let trim {
                        try MeetingDatabase.storePiece(db, meeting, target, trim, now: now, runs: split.runs)
                    }
                    try staged.commitPacked(db, meeting, target, trim: trim)
                    try MeetingDatabase.recordTimelineEdit(
                        db, meeting: meeting, operation: operation,
                        copyTo: trim == nil ? target : nil,
                        editedAt: editedAt, writer: writer, now: now
                    )
                    let unreadable = staged.lost.map { $0.1.file.lastPathComponent }
                    let people = trim == nil ? split.people : [:]
                    try db.execute(sql: "UPDATE splitJournal SET people=?,unreadable=?,runMap=?,state=? WHERE id=?",
                                   arguments: [try JSONEncoder().encode(people), try JSONEncoder().encode(unreadable),
                                               try JSONEncoder().encode(split.runs), MeetingDatabase.pendingAppSplitState, operation.uuidString])
                    return PendingSplit(kind: trim == nil ? .split : (trim == .before ? .before : .after),
                                        operation: operation, source: meeting, meetingID: target, cutUS: cut,
                                        people: people, appRejected: false)
                }
            } catch {
                try disk.db.writeWithoutTransaction {
                    try disk.cleanSplit($0)
                    try? disk.scheduleExpiry($0)
                }
                throw error
            }
        }
    }

    public func pendingSplit() async throws -> PendingSplit? {
        try await Self.io {
            try disk.db.read { db in
                // The engine commit writes a people map, even if empty. Both confirmed ('done')
                // and rolled-back ('prepared') rows keep it so pending cleanup stays visible
                // without exposing active file preparation before commit.
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM splitJournal WHERE kind!='expire'"),
                      let people: Data = row["people"] else { return nil }
                guard let operation = UUID(uuidString: row["id"]), let source = UUID(uuidString: row["source"]),
                      let target = UUID(uuidString: row["target"]), let kind = PendingSplit.Kind(rawValue: row["kind"])
                else { throw MeetingAudioError.unavailable }
                let state: String = row["state"]
                return PendingSplit(kind: kind, operation: operation, source: source, meetingID: target, cutUS: row["cutUS"],
                                    people: try JSONDecoder().decode([String: String].self, from: people),
                                    appRejected: state == "prepared",
                                    appCommitted: state == "done")
            }
        }
    }

    public func finishSplit(_ operation: UUID, appCommitted: Bool) async throws {
        try await Self.io {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try disk.db.writeWithoutTransaction { db in
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM splitJournal WHERE id=? AND kind!='expire'",
                                                 arguments: [operation.uuidString]) else { return }
                guard row["people"] as Data? != nil else { throw MeetingAudioError.busy }
                let state: String = row["state"]
                if state == MeetingDatabase.pendingAppSplitState {
                    try db.inTransaction {
                        if !appCommitted { try MeetingDatabase.undoSplit(db, row) }
                        // Persist the decision before touching either set of files.
                        try db.execute(sql: "UPDATE splitJournal SET state=? WHERE id=?",
                                       arguments: [appCommitted ? "done" : "prepared", operation.uuidString])
                        return .commit
                    }
                } else if (state == "done") != appCommitted {
                    throw MeetingAudioError.busy
                }
                do {
                    try disk.cleanSplit(db)
                    try disk.scheduleExpiry(db)
                } catch {
                    try? disk.scheduleExpiry(db)
                    throw error
                }
            }
        }
    }
}

extension MeetingDatabase {
    // Keep only the source rows changed by splitAnalysis, separately from the text-free journal.
    // One outstanding operation per catalog. The shadow tables live only until the decision.
    static let splitTables = ["packedAudio", "meetingTimeline", "parts", "gaps", "tracks", "meetingDevices", "words", "activity",
                              "echoParts", "turns", "assignments", "recordingRanges", "cutPieces", "clippedWords",
                              "voiceGroups", "voiceNames", "voiceRejections"]

    /// Tables from `splitTables` carried in meeting sync content (U5: without `cutPieces` or local `packedAudio`).
    static let syncTables = splitTables.filter { $0 != "cutPieces" && $0 != "packedAudio" }

    static func splitFilter(_ table: String) -> String {
        ["packedAudio", "meetingTimeline", "parts", "gaps", "tracks", "meetingDevices", "cutPieces", "recordingRanges"].contains(table)
            ? "meeting=?" : "run IN (SELECT id FROM runs WHERE meeting=?)"
    }

    static func saveSplitRows(_ db: Database, _ source: UUID) throws {
        for table in splitTables {
            try db.execute(sql: "CREATE TABLE original_\(table) AS SELECT * FROM \(table) WHERE \(splitFilter(table)) ORDER BY rowid",
                           arguments: [source.uuidString])
        }
        // Any timeline edit invalidates the old packed m4a; original_packedAudio keeps it for rollback.
        try db.execute(sql: "DELETE FROM packedAudio WHERE meeting=?", arguments: [source.uuidString])
    }

    fileprivate static func undoSplit(_ db: Database, _ row: Row) throws {
        guard let target = UUID(uuidString: row["target"]) else { throw MeetingAudioError.unavailable }
        if row["kind"] as String == "split" {
            try db.execute(sql: "DELETE FROM recordingRanges WHERE meeting=?", arguments: [target.uuidString])
            try db.execute(sql: "DELETE FROM cutPieces WHERE meeting=?", arguments: [target.uuidString])
            try eraseRows(in: db, meeting: target)
        } else if row["kind"] as String == "merge" {
            try undoMerge(db, row)
        } else if row["kind"] as String != "restore" {
            try erasePieceRows(db, target.uuidString)
        }
        let source: String = row["source"]
        // Fingerprints are not saved in shadow tables; erase any stale ones so the pass recomputes.
        try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run IN (SELECT id FROM runs WHERE meeting=?)", arguments: [source])
        // A pending split from the previous schema has no saved voiceGroups.
        let saved = try splitTables.filter { try db.tableExists("original_\($0)") }
        for table in saved {
            try db.execute(sql: "DELETE FROM \(table) WHERE \(splitFilter(table))", arguments: [source])
        }
        for table in saved.reversed() {
            try db.execute(sql: "INSERT INTO \(table) SELECT * FROM original_\(table) ORDER BY rowid")
            try db.execute(sql: "DROP TABLE original_\(table)")
        }
        try db.execute(sql: "UPDATE meetings SET outcome=? WHERE id=?", arguments: [row["outcome"] as String, source])
    }

    /// Retries cleanup for a confirmed ('done') edit in the current session without touching
    /// uncommitted preparations, pending Since decisions, or per-piece expiry rows.
    func retryDoneSplitCleanup() throws {
        guard let lease = duplicateLease() else { throw MeetingAudioError.closed }
        defer { try? lease.close() }
        let hasDone = try db.read { db in
            try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE state='done' AND kind!='expire'") != nil
        }
        guard hasDone else { return }
        do {
            try db.writeWithoutTransaction { db in
                try cleanSplit(db, onlyDone: true)
                try scheduleExpiry(db)
            }
        } catch {
            try? db.read { try scheduleExpiry($0) }
            throw error
        }
    }

    func cleanSplit(_ db: Database, onlyDone: Bool = false) throws {
        let sql = onlyDone
            ? "SELECT * FROM splitJournal WHERE state='done' AND kind!='expire'"
            : "SELECT * FROM splitJournal WHERE state!='\(MeetingDatabase.pendingAppSplitState)' AND kind!='expire'"
        guard let row = try Row.fetchOne(db, sql: sql) else { return }
        guard let source = UUID(uuidString: row["source"]), let target = UUID(uuidString: row["target"]),
              let operation = UUID(uuidString: row["id"]) else {
            throw MeetingAudioError.unavailable
        }
        let fm = FileManager.default
        let done = row["state"] as String == "done"
        try probe(.mic, .splitCleanup)
        if row["kind"] as String == "merge" {
            try cleanMerge(db, row, source, target, done: done)
        } else if row["kind"] as String != "split" {
            try cleanTrim(db, row, source, target, done: done)
        } else if done {
            try finishPieceMove(db, row, source, target)
            let prefix = folder(target).appending(path: "prefix")
            let unreadable = try JSONDecoder().decode(Set<String>.self, from: row["unreadable"])
            let replaced = try Row.fetchAll(db, sql: """
                SELECT o.*,p.sha256 AS kept FROM original_parts o
                LEFT JOIN parts p USING(meeting,channel,number)
                WHERE p.number IS NULL OR p.samples!=o.samples
                """)
            for part in replaced {
                guard let ch = Channel(rawValue: part["channel"]) else { throw MeetingAudioError.unavailable }
                let name = PartFile.name(ch, part["number"], part["startUS"])
                let original = folder(source, ch).appending(path: name)
                if let digest: String = part["kept"] {
                    let slice = prefix.appending(path: name)
                    if fm.fileExists(atPath: slice.path) {
                        if rename(slice.path, original.path) != 0 {
                            guard errno == ENOENT, try PartFile.inspect(original, channel: ch).sha256 == digest else {
                                throw MeetingAudioError.unavailable
                            }
                        }
                    } else if fm.fileExists(atPath: original.path) {
                        guard try PartFile.inspect(original, channel: ch).sha256 == digest else {
                            throw MeetingAudioError.unavailable
                        }
                    }
                } else if unreadable.contains(name) {
                    // Preserve the bytes once, with the meeting where this damaged WAV starts.
                    let owner = (part["startUS"] as Int64) < (row["cutUS"] as Int64) ? source : target
                    try quarantine(original, owner)
                } else {
                    do { try fm.removeItem(at: original) }
                    catch CocoaError.fileNoSuchFile {}
                }
                try probe(ch, .splitFileRemoved)
            }
            for ch in [Channel.mic, .remote] where replaced.contains(where: { $0["channel"] as String == ch.rawValue }) {
                let directory = folder(source, ch)
                if try Self.hasDirectory(directory) { try PartFile.syncDirectory(directory) }
            }
            do { try fm.removeItem(at: prefix) }
            catch CocoaError.fileNoSuchFile {}
            try finalizePackedAudioFiles(db, source: source, operation: operation)
            let stage = staging(source, operation)
            if try Self.hasDirectory(stage) {
                try fm.removeItem(at: stage)
                try PartFile.syncDirectory(folder(source))
            }
            try PartFile.syncDirectory(folder(target))
        } else {
            // The entire new directory belongs to this operation, including interrupted seal temporaries.
            do { try fm.removeItem(at: folder(target)) }
            catch CocoaError.fileNoSuchFile {}
            let stage = staging(source, operation)
            if try Self.hasDirectory(stage) {
                try fm.removeItem(at: stage)
                try PartFile.syncDirectory(folder(source))
            }
            let directory = folder(target).deletingLastPathComponent()
            if try Self.hasDirectory(directory) { try PartFile.syncDirectory(directory) }
        }
        try db.inTransaction {
            if done {
                for table in Self.splitTables { try db.execute(sql: "DROP TABLE IF EXISTS original_\(table)") }
                // The joined first part now holds every row the second part needs.
                if row["kind"] as String == "merge" { try Self.eraseRows(in: db, meeting: target) }
            }
            try db.execute(sql: "DELETE FROM splitJournal WHERE id=?", arguments: [row["id"] as String])
            return .commit
        }
        // Truncate WAL so deleted voiceFingerprint page images from split/trim/restore/merge do not linger.
        _ = try db.checkpoint(.truncate)
    }
}
