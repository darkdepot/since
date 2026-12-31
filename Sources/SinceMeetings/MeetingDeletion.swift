import Foundation
import GRDB

extension MeetingStore {
    /// ProcessingScheduler has already excluded this meeting and joined its attempt.
    package func deleteMeeting(_ id: UUID) async throws {
        let pending = try await Self.io { try disk.beginDeletion(id) }
        guard pending else { return }
        disk.recoveredOnOpen.withLock { $0.removeAll { $0.id == id } }
        await closePlayback(for: id)
        // Disappearing views may cancel the caller as soon as the transaction commits.
        try await Task.detached(priority: .utility) { [disk] in
            try await Self.io { try disk.finishDeletion(id) }
        }.value
    }

    /// Removes a retired/losing split second part from `recordings.sqlite` and disk (U9, AC2, AC3).
    public func deleteRetiredSplitMeeting(_ id: UUID) async throws {
        try await deleteMeeting(id)
    }

    /// Retry through ProcessingScheduler if cleanup still failed during catalog open.
    public func pendingMeetingDeletions() async throws -> [UUID] {
        try await Self.io { try disk.pendingDeletions() }
    }
}

extension MeetingDatabase {
    // Before-migration copies may have no runs, or even no recording schema yet.
    static func eraseRows(in db: Database, meeting: UUID) throws {
        let key: StatementArguments = [meeting.uuidString]
        guard try db.tableExists("meetings"),
              try Int.fetchOne(db, sql: "SELECT 1 FROM meetings WHERE id=?", arguments: key) != nil else { return }
        if try db.tableExists("cutPieces") {
            let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: key)
            for piece in pieces { try erasePieceRows(db, piece) }
            try db.execute(sql: "DELETE FROM recordingRanges WHERE meeting=?", arguments: key)
        }
        if try db.tableExists("runs") {
            for table in ["assignments", "reviewEvents", "attempts", "words", "activity", "voiceGroups", "turns", "echoParts", "voiceFingerprints", "voiceNames", "voiceRejections"]
                where try db.tableExists(table) {
                try db.execute(sql: "DELETE FROM \(table) WHERE run IN (SELECT id FROM runs WHERE meeting=?)", arguments: key)
            }
        }
        for table in ["runs", "people", "referenceTurns", "referencePeople", "referenceWindows", "voiceReferences",
                      "syntheticVoiceMeetings", "meetingDevices", "meetingNumbers", "meetingTimeline", "packedAudio", "gaps", "parts", "tracks"]
            where try db.tableExists(table) {
            try db.execute(sql: "DELETE FROM \(table) WHERE meeting=?", arguments: key)
        }
        try db.execute(sql: "DELETE FROM meetings WHERE id=?", arguments: key)
    }

    func pendingDeletions() throws -> [UUID] {
        try db.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM deletedMeetings WHERE pending=1 ORDER BY rowid").map {
                guard let id = UUID(uuidString: $0) else { throw MeetingAudioError.unavailable }
                return id
            }
        }
    }

    func resumeDeletions() throws {
        for id in try pendingDeletions() {
            do { try finishDeletion(id) }
            catch {
                // Keep the pending marker visible without blocking recovery of unrelated recordings.
                continue
            }
        }
    }

    func finishDeletion(_ id: UUID) throws {
        // Different deletions share the same backup files. Keep them off the recording writer.
        try deletionLock.withLock {
            guard let lease = duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            let audio = folder(id)
            let directory = audio.deletingLastPathComponent()
            if try Self.hasDirectory(directory) {
                do { try FileManager.default.removeItem(at: audio) }
                catch CocoaError.fileNoSuchFile {
                    // Only an absent meeting directory counts as an already completed removal.
                    if try Self.hasDirectory(audio) { throw MeetingAudioError.unavailable }
                }
                try PartFile.syncDirectory(directory)
            }
            // secure_delete clears affected cells. Truncate the WAL to remove older page images.
            try db.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            let data = try db.read {
                try Data.fetchOne($0, sql: "SELECT ranges FROM deletedMeetings WHERE id=?", arguments: [id.uuidString])
            }
            let ranges = try data.map { try JSONDecoder().decode([SourceRange].self, from: $0) } ?? []
            try eraseFromBackups(id, ranges: ranges, deletingMeeting: true)
            try db.write { db in
                try db.execute(sql: "UPDATE deletedMeetings SET pending=0,ranges=NULL WHERE id=?", arguments: [id.uuidString])
            }
        }
    }

    static func hasDirectory(_ url: URL) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw MeetingAudioError.unavailable }
            return true
        } catch CocoaError.fileReadNoSuchFile { return false }
    }

    private func updateBackups(_ body: (Database) throws -> Void) throws {
        let directory = root.appending(path: "Backups")
        guard try Self.hasDirectory(directory) else { return }
        let fm = FileManager.default
        let copies = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var firstError: Error?
        for url in copies where url.lastPathComponent.hasPrefix("before-") && url.pathExtension == "sqlite" {
            do {
                let attributes = try fm.attributesOfItem(atPath: url.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      attributes[.referenceCount] as? Int == 1 else { throw MeetingAudioError.unavailable }
                let copy = try DatabaseQueue(path: url.path)
                try copy.writeWithoutTransaction(Self.configureDurability)
                try copy.write(body)
                try copy.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
                try copy.close()
            } catch {
                // A damaged copy must not prevent erasure in the healthy ones.
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    func eraseFromBackups(_ id: UUID, ranges: [SourceRange], deletingMeeting: Bool) throws {
        guard try Self.hasDirectory(root.appending(path: "Backups")) else { return }
        let origin = ranges.first?.origin ?? id.uuidString
        let remaining: [Range<Int64>] = deletingMeeting ? try db.read { db in
            try Row.fetchAll(db, sql: "SELECT startUS,endUS FROM recordingRanges WHERE origin=?",
                             arguments: [origin]).map { $0["startUS"]..<$0["endUS"] }
        } : []
        try updateBackups { db in
            if deletingMeeting {
                // A pre-split copy may still hold a surviving sibling under
                // the deleted ID. Drop only meetings with no live interval.
                let rows = try db.tableExists("recordingRanges") ? Row.fetchAll(db, sql: """
                    SELECT meeting,startUS,endUS FROM recordingRanges WHERE origin=?
                    """, arguments: [origin]) : []
                if rows.isEmpty, remaining.isEmpty, let original = UUID(uuidString: origin) {
                    try Self.eraseRows(in: db, meeting: original)
                }
                for (key, spans) in Dictionary(grouping: rows, by: { $0["meeting"] as String }) {
                    let shared = spans.contains { row in
                        remaining.contains { $0.overlaps(row["startUS"]..<row["endUS"]) }
                    }
                    if !shared, let meeting = UUID(uuidString: key) {
                        try Self.eraseRows(in: db, meeting: meeting)
                    }
                }
            }
            if !ranges.isEmpty { try Self.eraseRanges(db, ranges) }
        }
    }

    func forgetFromBackups(externalID: String) throws {
        try deletionLock.withLock {
            guard let lease = duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try updateBackups { db in
                for table in ["voiceRejections", "original_voiceRejections", "voiceNames", "original_voiceNames"]
                    where try db.tableExists(table) {
                    try db.execute(sql: "DELETE FROM \(table) WHERE externalID=?", arguments: [externalID])
                }
                if try db.tableExists("voiceFingerprints") {
                    try db.execute(sql: "DELETE FROM voiceFingerprints")
                }
            }
        }
    }
}

extension MeetingStore {
    /// Also run on open. Since can drive the same sweep at the next restore deadline.
    public func expireCutPieces(now: Date = Date()) async throws {
        try await Self.io { try disk.expireCutPieces(now: now) }
    }

    /// Pieces whose expiry decision is durably journaled and still waiting for cleanup retry.
    public func pendingExpiredPieces() async throws -> Set<UUID> {
        try await Self.io {
            try disk.db.read { db in
                Set(try String.fetchAll(db, sql: "SELECT target FROM splitJournal WHERE kind='expire'")
                    .compactMap(UUID.init(uuidString:)))
            }
        }
    }

    /// Pieces that still exist in the engine catalog or expiry journal and must not be marked erased in Since yet.
    public func remainingCutPieces() async throws -> Set<UUID> {
        try await Self.io {
            try disk.db.read { db in
                Set(try String.fetchAll(db, sql: """
                    SELECT id FROM cutPieces
                    UNION
                    SELECT target FROM splitJournal WHERE kind='expire'
                    """).compactMap(UUID.init(uuidString:)))
            }
        }
    }
}

extension MeetingDatabase {
    static func deletionRanges(_ db: Database, _ meeting: UUID) throws -> [SourceRange] {
        var result = try ranges(db, meeting)
        let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: [meeting.uuidString])
        for piece in pieces {
            guard let id = UUID(uuidString: piece) else { throw MeetingAudioError.unavailable }
            result += try ranges(db, meeting, piece: id)
        }
        return result
    }

    // Keep one wakeup for a library that stays open past the next deadline, a failed expiry,
    // or a confirmed split/trim/restore waiting for cleanup retry.
    func scheduleExpiry(_ db: Database, afterAttempt: Bool = false, failed: Bool = false) throws {
        let hasDoneSplit = try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE kind!='expire' AND state='done'") != nil
        let hasSplit = try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE kind!='expire'") != nil
        let hasPendingExpire = try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE kind='expire'") != nil
        let nextPiece = try Double.fetchOne(db, sql: """
            SELECT min(expiresAt) FROM cutPieces
            WHERE id NOT IN (SELECT target FROM splitJournal WHERE kind='expire')
            """)
        guard hasDoneSplit || hasPendingExpire || nextPiece != nil else {
            updateExpiryTask { state in
                state.task?.cancel()
                state.task = nil
                state.retryAt = nil
            }
            return
        }
        let now = Date().timeIntervalSince1970
        let pieceDelay = nextPiece.map { max(0, $0 - now) }
        let needsRetry = hasDoneSplit || hasPendingExpire || (failed && nextPiece != nil) || (hasSplit && pieceDelay != nil && pieceDelay! <= 0)
        updateExpiryTask { state in
            if !needsRetry {
                state.retryAt = nil
                guard let pieceDelay else {
                    state.id = UUID()
                    state.task?.cancel()
                    state.task = nil
                    return
                }
                state.id = UUID()
                state.task?.cancel()
                state.task = makeExpiryTask(id: state.id, delaySeconds: pieceDelay)
                return
            }
            let retryDuration = RecordingDeadline.expiryRetry.duration
            let remainingRetry: Duration = if !afterAttempt, let retryAt = state.retryAt {
                max(.zero, clock.now.duration(to: retryAt))
            } else {
                retryDuration
            }
            let remainingSeconds = Double(remainingRetry.components.seconds)
                + Double(remainingRetry.components.attoseconds) / 1e18
            if !hasSplit, let pieceDelay, pieceDelay > 0, pieceDelay < remainingSeconds,
               hasDoneSplit || hasPendingExpire || !failed {
                state.id = UUID()
                state.retryAt = nil
                state.task?.cancel()
                state.task = makeExpiryTask(id: state.id, delaySeconds: pieceDelay)
                return
            }
            // Keep an existing retry timer across unrelated edits so retries are not starved.
            if !afterAttempt, state.task != nil, state.retryAt != nil { return }
            let target = clock.deadline(for: .expiryRetry)
            state.id = UUID()
            state.retryAt = target
            state.task?.cancel()
            state.task = makeExpiryTask(id: state.id, retryUntil: target)
        }
    }

    private func scheduleExpiryRetry() {
        updateExpiryTask { state in
            let target = clock.deadline(for: .expiryRetry)
            state.id = UUID()
            state.retryAt = target
            state.task?.cancel()
            state.task = makeExpiryTask(id: state.id, retryUntil: target)
        }
    }

    private func makeExpiryTask(id: UUID, delaySeconds: TimeInterval) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            defer {
                self?.expiryTask.withLock { state in
                    if state.id == id {
                        state.task = nil
                        state.retryAt = nil
                    }
                }
            }
            do {
                try await Task.sleep(for: .seconds(min(delaySeconds, 365 * 86_400)))
                try Task.checkCancellation()
                try self?.expireCutPieces(now: Date())
            } catch {
                // A committed expiry remains in the journal and reschedules itself.
            }
        }
    }

    private func makeExpiryTask(id: UUID, retryUntil target: SuspendingClock.Instant) -> Task<Void, Never> {
        let clock = self.clock
        return Task.detached(priority: .utility) { [weak self] in
            defer {
                self?.expiryTask.withLock { state in
                    if state.id == id {
                        state.task = nil
                        state.retryAt = nil
                    }
                }
            }
            do {
                try await clock.sleep(until: target, tolerance: nil)
                try Task.checkCancellation()
                try self?.expireCutPieces(now: Date())
            } catch {
                // A committed expiry remains in the journal and reschedules itself.
            }
        }
    }

    // Expiration has no new WAVs or visible rows. Persist the final decision before
    // the first irreversible step. Retry each failed piece without blocking other pieces.
    func expireCutPieces(now: Date) throws {
        try deletionLock.withLock {
            guard let lease = duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            var attempted = Set<UUID>()
            var firstError: Error?
            do {
                try db.writeWithoutTransaction { try cleanSplit($0, onlyDone: true) }
            } catch {
                if firstError == nil { firstError = error }
            }
            do {
                while let job = try db.write({ db -> (String, UUID, UUID, [SourceRange])? in
                    if try Int.fetchOne(db, sql: "SELECT 1 FROM splitJournal WHERE kind!='expire'") != nil { return nil }
                    var chosen: (jobID: String, meeting: UUID, piece: UUID)?
                    let existing = try Row.fetchAll(db, sql: "SELECT id,source,target FROM splitJournal WHERE kind='expire' ORDER BY rowid")
                    for row in existing {
                        guard let id = UUID(uuidString: row["source"]), let piece = UUID(uuidString: row["target"]) else {
                            throw MeetingAudioError.unavailable
                        }
                        if !attempted.contains(piece) {
                            chosen = (row["id"], id, piece)
                            break
                        }
                    }
                    if chosen == nil, let row = try Row.fetchOne(db, sql: """
                        SELECT id,meeting FROM cutPieces
                        WHERE expiresAt<=?
                          AND id NOT IN (SELECT target FROM splitJournal WHERE kind='expire')
                        ORDER BY expiresAt,rowid LIMIT 1
                        """, arguments: [now.timeIntervalSince1970]) {
                        let pieceStr: String = row["id"], meetingStr: String = row["meeting"]
                        guard let id = UUID(uuidString: meetingStr), let piece = UUID(uuidString: pieceStr) else {
                            throw MeetingAudioError.unavailable
                        }
                        if !attempted.contains(piece) {
                            let jobID = UUID().uuidString
                            try db.execute(sql: """
                                INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind)
                                VALUES (?,?,?,0,'',?,'done','expire')
                                """, arguments: [jobID, meetingStr, pieceStr, Data("[]".utf8)])
                            chosen = (jobID, id, piece)
                        }
                    }
                    guard let chosen else { return nil }
                    return (chosen.jobID, chosen.meeting, chosen.piece, try Self.ranges(db, chosen.meeting, piece: chosen.piece))
                }) {
                    let (jobID, id, piece, ranges) = job
                    attempted.insert(piece)
                    do {
                        try probe(.mic, .splitCleanup)
                        let folder = pieceFolder(id, piece)
                        if try Self.hasDirectory(folder) {
                            try FileManager.default.removeItem(at: folder)
                            try PartFile.syncDirectory(folder.deletingLastPathComponent())
                        }
                        try probe(.mic, .splitFileRemoved)
                        try eraseFromBackups(id, ranges: ranges, deletingMeeting: false)
                        try db.write { try Self.erasePieceRows($0, piece.uuidString, expiring: true) }
                        try db.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
                        try db.write { try $0.execute(sql: "DELETE FROM splitJournal WHERE id=?", arguments: [jobID]) }
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
            } catch {
                if firstError == nil { firstError = error }
            }
            do {
                try db.read { try scheduleExpiry($0, afterAttempt: true, failed: firstError != nil) }
            } catch {
                if firstError == nil { firstError = error }
                scheduleExpiryRetry()
            }
            if let firstError { throw firstError }
        }
    }
}

extension MeetingDatabase {
    // A migration copy can predate the split, or have a different set of live
    // pieces. Translate the original intervals onto that copy's own time axis.
    private static func eraseRanges(_ db: Database, _ ranges: [SourceRange]) throws {
        guard try db.tableExists("words") else { return }
        let mapped = try db.tableExists("recordingRanges")
        if mapped {
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM recordingRanges WHERE piece!=''")
            for (piece, spans) in Dictionary(grouping: rows, by: { $0["piece"] as String }) {
                let erased = spans.allSatisfy { row in
                    ranges.contains { $0.origin == row["origin"] as String &&
                        $0.startUS <= row["startUS"] as Int64 && $0.endUS >= row["endUS"] as Int64 }
                }
                if erased { try erasePieceRows(db, piece, expiring: true) }
            }
        }
        for range in ranges {
            let rows = mapped ? try Row.fetchAll(db, sql: """
                SELECT *,sum(endUS-startUS) OVER (PARTITION BY meeting,piece ORDER BY startUS)-endUS AS shift
                FROM recordingRanges WHERE origin=?
                """, arguments: [range.origin]) : []
            if rows.isEmpty {
                try eraseText(db, meeting: range.origin, piece: "", start: range.startUS, end: range.endUS)
            }
            for row in rows {
                let start = max(range.startUS, row["startUS"]), end = min(range.endUS, row["endUS"])
                guard start < end else { continue }
                let shift: Int64 = row["shift"]
                try eraseText(db, meeting: row["meeting"], piece: row["piece"], start: start + shift, end: end + shift)
            }
        }
    }

    private static func eraseText(_ db: Database, meeting: String, piece: String, start: Int64, end: Int64) throws {
        let prefix = piece.isEmpty ? "" : "cut_"
        let filter = piece.isEmpty ? "run IN (SELECT id FROM runs WHERE meeting=:owner)" : "piece=:owner"
        let args: StatementArguments = ["owner": piece.isEmpty ? meeting : piece, "lo": start, "hi": end]
        let clean = try db.columns(in: "runs").contains { $0.name == "echo" }
        let mic = clean ? "CASE WHEN coalesce((SELECT echo FROM runs WHERE id=t.run),'')='' THEN 'mic' ELSE 'micClean' END" : "'mic'"
        // A single stored turn can span both erased and surviving words.
        let turns = try Row.fetchAll(db, sql: """
            SELECT t.rowid AS n, t.run, CASE WHEN channel='mic' THEN \(mic) ELSE channel END AS ch,
                   t.startUS, t.endUS FROM \(prefix)turns t WHERE \(filter) AND startUS<:hi AND endUS>:lo
            """, arguments: args)
        if try db.tableExists("\(prefix)assignments") {
            // A pre-trim backup still has the original ordinal selections. An
            // assignment spanning the cut belongs to every surviving selected word.
            let fields = try db.columns(in: "\(prefix)assignments").map(\.name)
            let first = "CAST(substr(a.turn,8) AS INTEGER)"
            let last = fields.contains("lastWord") ? "a.lastWord" : "NULL"
            let selected = fields.contains("selectedWords")
                ? "AND (a.selectedWords IS NULL OR w.ordinal IN (SELECT value FROM json_each(CAST(a.selectedWords AS TEXT))))" : ""
            let scope = piece.isEmpty ? "" : "AND w.piece=a.piece"
            let bound = piece.isEmpty ? "" : "AND t.piece=a.piece"
            let people = try String.fetchAll(db, sql: """
                DELETE FROM \(prefix)assignments AS a WHERE \(filter) AND turn IS NOT NULL AND NOT EXISTS (
                    SELECT 1 FROM \(prefix)words w WHERE w.run=a.run \(scope) AND w.channel='remote'
                    AND w.ordinal BETWEEN \(first) AND coalesce(\(last),(
                        SELECT min(CAST(substr(t.id,8) AS INTEGER))-1 FROM \(prefix)turns t
                        WHERE t.run=a.run \(bound) AND t.channel='remote' AND CAST(substr(t.id,8) AS INTEGER)>\(first)
                    ),9223372036854775807) \(selected) AND (w.startUS<:lo OR w.startUS>=:hi)
                ) RETURNING person
                """, arguments: args)
            try removeUnusedNames(db, people)
        }
        try db.execute(sql: "DELETE FROM \(prefix)words WHERE \(filter) AND startUS>=:lo AND startUS<:hi", arguments: args)
        for turn in turns {
            let text = try String.fetchOne(db, sql: """
                SELECT group_concat(text,' ') FROM (
                    SELECT text FROM \(prefix)words WHERE \(filter) AND run=:run AND channel=:ch
                    AND startUS>=:lo AND startUS<:hi ORDER BY ordinal)
                """, arguments: ["owner": piece.isEmpty ? meeting : piece, "run": turn["run"] as String,
                                 "ch": turn["ch"] as String, "lo": turn["startUS"] as Int64, "hi": turn["endUS"] as Int64])
            let n: Int64 = turn["n"]
            if let text {
                try db.execute(sql: "UPDATE \(prefix)turns SET text=? WHERE rowid=?", arguments: [text, n])
            } else {
                try db.execute(sql: "DELETE FROM \(prefix)turns WHERE rowid=?", arguments: [n])
            }
        }
    }
}
