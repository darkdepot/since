import Foundation
import GRDB
import SinceCore

public enum TrimEdge: String, Sendable { case before, after }

public struct CutPiece: Sendable {
    /// Each cut piece stays on this Mac for 30 days from its cut.
    public static let retention: TimeInterval = 30 * 86_400
    public let id: UUID
    public let expiresAt: Date
    public let ranges: [Span]
    public let hasSpeech: Bool
}

extension MeetingStore {
    /// The visible run alone cannot tell Since about a trial still in progress.
    public func recordingEditPosition(_ meeting: UUID) async throws -> (startUS: Int64, durationUS: Int64, processing: Bool) {
        try await Self.io {
            try disk.db.read { db in
                let args: StatementArguments = [meeting.uuidString]
                let start = try Int64.fetchOne(db, sql: """
                    SELECT min(startUS) FROM recordingRanges WHERE meeting=? AND piece=''
                    """, arguments: args)
                let active = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM runs WHERE meeting=? AND status IN ('queued','running')
                    """, arguments: args)
                // Do not materialize thousands of audio paths merely to refresh a card.
                guard let duration = try Int64.fetchOne(db, sql: """
                    SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n WHERE n.meeting=?
                    """, arguments: args) else { throw MeetingAudioError.missingMeeting }
                return (start ?? 0, duration, active != nil)
            }
        }
    }

    /// Live pieces in the order of their place on the source recording, whenever they were cut.
    public func cutPieces(_ meeting: UUID, now: Date = Date()) async throws -> [CutPiece] {
        try await Self.io {
            try disk.db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT p.*, EXISTS(
                        SELECT 1 FROM cut_words w JOIN visibleRuns r ON r.id=w.run
                        WHERE w.piece=p.id AND r.meeting=p.meeting
                        AND w.channel IN ('remote', CASE WHEN coalesce(r.echo,'')='' THEN 'mic' ELSE 'micClean' END)
                    ) AS speech FROM cutPieces p WHERE meeting=? AND expiresAt>?
                    AND p.id NOT IN (SELECT target FROM splitJournal WHERE kind='expire')
                    ORDER BY (SELECT min(startUS) FROM recordingRanges WHERE meeting=p.meeting AND piece=p.id),p.rowid
                    """, arguments: [meeting.uuidString, now.timeIntervalSince1970]).map { row in
                    guard let piece = UUID(uuidString: row["id"]) else { throw MeetingAudioError.unavailable }
                    let spans = try MeetingDatabase.ranges(db, meeting, piece: piece)
                    return CutPiece(id: piece, expiresAt: Date(timeIntervalSince1970: row["expiresAt"]),
                                    ranges: spans.map(\.span), hasSpeech: row["speech"])
                }
            }
        }
    }

    public func requireNoPendingSplit() async throws {
        try await Self.io {
            try? disk.retryDoneSplitCleanup()
            try disk.db.read { db in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: []) else {
                    throw MeetingAudioError.busy
                }
            }
        }
    }

    /// One turn positioned on the original source timeline for rewriting an older Since backup
    /// without misordering turns, misattributing speakers, or dropping another live piece.
    public struct BackupTranscriptEntry: Sendable {
        public let piece: UUID?
        public let sourceStartUS: Int64
        public let turn: Turn
        public let participant: Participant?
        public let voiceName: String?
    }

    /// Returns `nil` while a visible run is incomplete (or missing with a live piece) so backup
    /// cleanup can wait quietly instead of treating it as a deletion failure.
    public func backupTranscriptEntries(_ meeting: UUID, now: Date = Date()) async throws -> (baseUS: Int64, entries: [BackupTranscriptEntry])? {
        try await Self.io {
            try? disk.retryDoneSplitCleanup()
            return try disk.db.read { db in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: []) else {
                    throw MeetingAudioError.busy
                }
                guard let runRow = try Row.fetchOne(db, sql: """
                    SELECT id, status FROM visibleRuns WHERE meeting=?
                    """, arguments: [meeting.uuidString]) else {
                    let hasLivePiece = try Int.fetchOne(db, sql: """
                        SELECT 1 FROM cutPieces WHERE meeting=? AND expiresAt>?
                        AND id NOT IN (SELECT target FROM splitJournal WHERE kind='expire')
                        LIMIT 1
                        """, arguments: [meeting.uuidString, now.timeIntervalSince1970]) != nil
                    if hasLivePiece { return nil }
                    return (0, [])
                }
                guard runRow["status"] as String == "complete" else {
                    return nil
                }
                let runString: String = runRow["id"]
                guard let runID = UUID(uuidString: runString) else { throw MeetingAudioError.unavailable }
                let key = ReviewKey(meetingID: meeting, runID: runID)
                let people = try Row.fetchAll(db, sql: "SELECT id,name,externalID FROM people WHERE meeting=? ORDER BY rowid",
                                              arguments: [meeting.uuidString]).map {
                    Participant(id: $0["id"], name: $0["name"], externalID: $0["externalID"])
                }
                let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
                var groups = [Int: Participant]()
                for row in try Row.fetchAll(db, sql: "SELECT voice,person FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id",
                                            arguments: [runString]) {
                    if let voice: Int = row["voice"], let person = byID[row["person"]] { groups[voice] = person }
                }
                var voiceNames = [Int: String]()
                for row in try Row.fetchAll(db, sql: """
                    SELECT vn.voice, vn.externalID FROM voiceNames vn
                    WHERE vn.run=?
                      AND NOT EXISTS (
                          SELECT 1 FROM voiceRejections vr
                          WHERE vr.run=vn.run AND vr.voice=vn.voice AND vr.externalID=vn.externalID
                      )
                    """, arguments: [runString]) {
                    voiceNames[row["voice"]] = row["externalID"]
                }
                func sourceTime(_ localUS: Int64, in ranges: [MeetingDatabase.SourceRange]) -> Int64 {
                    guard !ranges.isEmpty else { return localUS }
                    var elapsed: Int64 = 0
                    for range in ranges {
                        let duration = range.span.durationUS
                        if localUS < elapsed + duration { return range.startUS + (localUS - elapsed) }
                        elapsed += duration
                    }
                    return ranges.last!.endUS
                }
                var entries = [BackupTranscriptEntry]()
                var allStarts = [Int64]()
                func appendLines(_ lines: [TranscriptLines.Line], piece: UUID?, ranges: [MeetingDatabase.SourceRange]) {
                    for line in lines {
                        let participant: Participant?
                        if case .person(let id) = line.author { participant = byID[id] }
                        else if case .remote(let voice) = line.turn.speaker { participant = groups[voice] }
                        else { participant = nil }
                        let voiceName: String?
                        if participant == nil, case .remote(let voice) = line.turn.speaker {
                            voiceName = voiceNames[voice]
                        } else {
                            voiceName = nil
                        }
                        entries.append(BackupTranscriptEntry(
                            piece: piece,
                            sourceStartUS: sourceTime(line.turn.span.startUS, in: ranges),
                            turn: line.turn,
                            participant: participant,
                            voiceName: voiceName
                        ))
                    }
                }
                func gapBoundaries(in ranges: [MeetingDatabase.SourceRange]) -> [Int64] {
                    guard ranges.count > 1 else { return [] }
                    var boundaries = [Int64]()
                    var elapsed = ranges[0].span.durationUS
                    for (previous, next) in zip(ranges, ranges.dropFirst()) {
                        if previous.endUS != next.startUS { boundaries.append(elapsed) }
                        elapsed += next.span.durationUS
                    }
                    return boundaries
                }
                let activeRanges = try MeetingDatabase.ranges(db, meeting)
                if let first = activeRanges.first { allStarts.append(first.startUS) }
                try appendLines(
                    Self.readLines(key, db, extraBoundaries: gapBoundaries(in: activeRanges)).transcript.lines,
                    piece: nil,
                    ranges: activeRanges
                )
                let pieceIDs = try String.fetchAll(db, sql: """
                    SELECT id FROM cutPieces WHERE meeting=? AND expiresAt>?
                    AND id NOT IN (SELECT target FROM splitJournal WHERE kind='expire')
                    ORDER BY rowid
                    """, arguments: [meeting.uuidString, now.timeIntervalSince1970]).compactMap(UUID.init(uuidString:))
                for piece in pieceIDs {
                    let pieceRanges = try MeetingDatabase.ranges(db, meeting, piece: piece)
                    if let first = pieceRanges.first { allStarts.append(first.startUS) }
                    try appendLines(
                        Self.readLines(key, db, piece: piece, extraBoundaries: gapBoundaries(in: pieceRanges)).transcript.lines,
                        piece: piece,
                        ranges: pieceRanges
                    )
                }
                entries.sort {
                    if $0.sourceStartUS != $1.sourceStartUS { return $0.sourceStartUS < $1.sourceStartUS }
                    return $0.turn.span.startUS < $1.turn.span.startUS
                }
                return (allStarts.min() ?? 0, entries)
            }
        }
    }
}

extension MeetingDatabase {
    // A trial or a continuation only processes live audio. Its other intervals
    // still have the base run's recognition results and exact word selections.
    static func inheritCutRows(_ db: Database, from base: String, to run: String) throws {
        let args: StatementArguments = [run, base]
        try db.execute(sql: "INSERT INTO clippedWords SELECT ?,channel,startUS,endUS FROM clippedWords WHERE run=?",
                       arguments: args)
        for (table, columns) in [
            ("words", "channel,ordinal,text,startUS,endUS"),
            ("turns", "id,channel,startUS,endUS,speaker,text,overlap,guessed"),
            ("activity", "speaker,startUS,endUS"),
            ("echoParts", "startUS,leadUS,measured")
        ] {
            try db.execute(sql: """
                INSERT INTO cut_\(table)(piece,run,\(columns))
                SELECT piece,?,\(columns) FROM cut_\(table) WHERE run=?
                """, arguments: args)
        }
        try db.execute(sql: """
            INSERT INTO cut_assignments(piece,id,run,turn,lastWord,person,transferred,selectedWords)
            SELECT piece,\(MeetingStore.nextAssignment)+dense_rank() OVER (ORDER BY id)-1,?,turn,lastWord,person,1,selectedWords
            FROM cut_assignments WHERE run=?
            """, arguments: args)
    }

    // The original run IDs (including baseRun) and group names stay with the meeting.
    static let cutTables = ["parts", "tracks", "gaps", "meetingDevices", "words", "activity",
                            "turns", "assignments", "echoParts"]
    static let cutSchema = """
        ALTER TABLE splitJournal ADD COLUMN kind TEXT NOT NULL DEFAULT 'split';
        ALTER TABLE splitJournal ADD COLUMN runMap BLOB;
        ALTER TABLE deletedMeetings ADD COLUMN ranges BLOB;
        CREATE TABLE cutPieces(id TEXT PRIMARY KEY NOT NULL, meeting TEXT NOT NULL, expiresAt REAL NOT NULL);
        CREATE TABLE clippedWords(run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE, channel TEXT NOT NULL,
            startUS INTEGER NOT NULL, endUS INTEGER NOT NULL, PRIMARY KEY(run,channel,startUS));
        CREATE TABLE recordingRanges(meeting TEXT NOT NULL, piece TEXT NOT NULL, origin TEXT NOT NULL,
            startUS INTEGER NOT NULL, endUS INTEGER NOT NULL, frames INTEGER NOT NULL,
            PRIMARY KEY(meeting,piece,startUS));
        """ + cutTables.map { table in
            """
            CREATE TABLE cut_\(table) AS SELECT '' AS piece,* FROM \(table) WHERE 0;
            CREATE INDEX piece_\(table) ON cut_\(table)(piece);
            """
        }.joined()

    func pieceFolder(_ meeting: UUID, _ piece: UUID) -> URL {
        folder(meeting).appending(path: "cut").appending(path: piece.uuidString)
    }

    func staging(_ meeting: UUID, _ operation: UUID) -> URL {
        folder(meeting).appending(path: "stage-" + operation.uuidString)
    }

    // Keep physical frame counts as well as microseconds. Two cuts can round on different clocks.
    struct SourceRange: Codable, Sendable {
        let origin: String
        let startUS: Int64
        let endUS: Int64
        let frames: Int64
        var span: Span { Span(startUS, endUS)! }
    }

    static func ranges(_ db: Database, _ id: UUID, piece: UUID? = nil) throws -> [SourceRange] {
        try Row.fetchAll(db, sql: """
            SELECT * FROM recordingRanges WHERE meeting=? AND piece=? ORDER BY startUS
            """, arguments: [id.uuidString, piece?.uuidString ?? ""]).map {
            SourceRange(origin: $0["origin"], startUS: $0["startUS"], endUS: $0["endUS"], frames: $0["frames"])
        }
    }

    static func divideRanges(_ db: Database, _ source: UUID, _ target: UUID, at cut: Int64,
                             duration: Int64, trim: TrimEdge?, runs: [String: String]) throws {
        let id = source.uuidString, dest = target.uuidString
        var ranges = try ranges(db, source)
        if ranges.isEmpty {
            ranges = [SourceRange(origin: id, startUS: 0, endUS: duration, frames: try PCMClock.frame(duration))]
        }
        try db.execute(sql: "DELETE FROM recordingRanges WHERE meeting=? AND piece=''", arguments: [id])
        var time: Int64 = 0, frame: Int64 = 0
        let boundary = try PCMClock.frame(cut)
        var originalCut: Int64 = 0
        for range in ranges {
            let end = time + range.span.durationUS
            // Save only boundary timings, in source time. A second trim may shorten
            // the same word again; undoing a split returns a word it clipped.
            // Of words with one start, the clipped one ends last; restore lengthens only it.
            if time < cut {
                try db.execute(sql: """
                    INSERT INTO clippedWords
                    SELECT run,channel,startUS+:offset,endUS+:offset FROM original_words
                    WHERE startUS>=:lo AND startUS<:hi AND endUS>:cut
                    ON CONFLICT DO UPDATE SET endUS=max(endUS,excluded.endUS)
                    """, arguments: ["offset": range.startUS - time, "lo": time, "hi": min(end, cut), "cut": cut])
            }
            let split = min(range.endUS, range.startUS + max(0, cut - time))
            let left = min(range.frames, max(0, boundary - frame))
            if time < cut { originalCut = split }
            for (start, stop, count, right) in [(range.startUS, split, left, false),
                                                (split, range.endUS, range.frames - left, true)] where start < stop {
                let piece = trim == (right ? .after : .before) ? dest : ""
                try db.execute(sql: "INSERT INTO recordingRanges VALUES (?,?,?,?,?,?)",
                               arguments: [right && trim == nil ? dest : id, piece, range.origin, start, stop, count])
            }
            time = end
            frame += range.frames
        }
        guard time == duration else { throw MeetingAudioError.invalidRange }
        if trim == nil {
            for (run, copy) in runs {
                try db.execute(sql: "UPDATE clippedWords SET run=? WHERE run=? AND startUS>=?",
                               arguments: [copy, run, originalCut])
            }
            try db.execute(sql: """
                UPDATE cutPieces SET meeting=? WHERE meeting=? AND id IN (
                    SELECT piece FROM recordingRanges WHERE meeting=? AND piece!='' GROUP BY piece HAVING min(startUS)>=?)
                """, arguments: [dest, id, id, originalCut])
            try db.execute(sql: """
                UPDATE recordingRanges SET meeting=? WHERE meeting=? AND piece IN (SELECT id FROM cutPieces WHERE meeting=?)
                """, arguments: [dest, id, dest])
        }
    }
}

extension MeetingDatabase {
    static func storePiece(_ db: Database, _ meeting: UUID, _ piece: UUID, _ edge: TrimEdge,
                           now: Date, runs: [String: String]) throws {
        let id = meeting.uuidString, key = piece.uuidString
        let hidden = edge == .before ? id : key
        try db.execute(sql: "INSERT INTO cutPieces VALUES (?,?,?)",
                       arguments: [key, id, now.timeIntervalSince1970 + CutPiece.retention])
        // The suffix exists only inside this transaction. Both sides share the original
        // people, group assignments and run chain after moving the hidden rows out.
        for table in cutTables where table != "assignments" {
            try db.execute(sql: "INSERT INTO cut_\(table) SELECT ?,* FROM \(table) WHERE \(splitFilter(table))",
                           arguments: [key, hidden])
        }
        if edge == .before {
            for table in ["parts", "gaps", "meetingDevices", "tracks"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE meeting=?", arguments: [id])
            }
            try db.execute(sql: """
                INSERT INTO tracks SELECT ?,channel,confirmed,closed,unknownTail,finished,stopConfirmed,stopped,notified
                FROM tracks WHERE meeting=?
                """, arguments: [id, key])
            for table in ["parts", "gaps", "meetingDevices"] {
                try db.execute(sql: "UPDATE \(table) SET meeting=? WHERE meeting=?", arguments: [id, key])
            }
            try db.execute(sql: "UPDATE meetings SET outcome=(SELECT outcome FROM meetings WHERE id=?) WHERE id=?",
                           arguments: [key, id])
        }
        for (run, copy) in runs {
            for table in ["words", "turns", "activity", "echoParts"] {
                if edge == .after {
                    try db.execute(sql: "UPDATE cut_\(table) SET run=? WHERE piece=? AND run=?", arguments: [run, key, copy])
                } else {
                    try db.execute(sql: "DELETE FROM \(table) WHERE run=?", arguments: [run])
                    try db.execute(sql: "UPDATE \(table) SET run=? WHERE run=?", arguments: [run, copy])
                }
            }
        }
        try eraseRows(in: db, meeting: piece)
        try db.execute(sql: "UPDATE sqlite_sequence SET seq=seq-1 WHERE name='meetingNumbers'")
    }

    static func erasePieceRows(_ db: Database, _ key: String, expiring: Bool = false) throws {
        let people = expiring ? try String.fetchAll(db, sql: "SELECT DISTINCT person FROM cut_assignments WHERE piece=?",
                                                    arguments: [key]) : []
        for table in cutTables {
            try db.execute(sql: "DELETE FROM cut_\(table) WHERE piece=?", arguments: [key])
        }
        if try db.tableExists("cut_packedAudio") {
            try db.execute(sql: "DELETE FROM cut_packedAudio WHERE piece=?", arguments: [key])
        }
        try removeUnusedNames(db, people)
        if expiring {
            // Another piece may still hold part of the same word before this gap.
            for span in try Row.fetchAll(db, sql: "SELECT * FROM recordingRanges WHERE piece=?", arguments: [key]) {
                let args: StatementArguments = ["id": span["meeting"] as String, "lo": span["startUS"] as Int64,
                                                "hi": span["endUS"] as Int64]
                try db.execute(sql: """
                    DELETE FROM clippedWords WHERE run IN (SELECT id FROM runs WHERE meeting=:id)
                    AND startUS>=:lo AND startUS<:hi
                    """, arguments: args)
                try db.execute(sql: """
                    UPDATE clippedWords SET endUS=:lo WHERE run IN (SELECT id FROM runs WHERE meeting=:id)
                    AND startUS<:lo AND endUS>:lo
                    """, arguments: args)
            }
        }
        try db.execute(sql: "DELETE FROM recordingRanges WHERE piece=?", arguments: [key])
        try db.execute(sql: "DELETE FROM cutPieces WHERE id=?", arguments: [key])
    }

    func cleanTrim(_ db: Database, _ row: Row, _ source: UUID, _ piece: UUID, done: Bool) throws {
        guard let operation = UUID(uuidString: row["id"]) else { throw MeetingAudioError.unavailable }
        let stage = staging(source, operation)
        let fm = FileManager.default
        if done {
            for ch in [Channel.mic, .remote] {
                let pending = stage.appending(path: ch.rawValue)
                guard try Self.hasDirectory(pending) else { continue }
                let hasStagedFiles = (try? fm.contentsOfDirectory(atPath: pending.path).isEmpty) == false
                guard hasStagedFiles else { continue }
                let active = folder(source, ch)
                if try Self.hasDirectory(active) { try fm.removeItem(at: active) }
                try probe(ch, .splitFileRemoved)
                try fm.moveItem(at: pending, to: active)
                try PartFile.syncDirectory(folder(source))
            }
            try finalizePackedAudioFiles(db, source: source, operation: operation)
        }
        if try Self.hasDirectory(stage) { try fm.removeItem(at: stage) }
        let restoring = row["kind"] as String == "restore"
        if (done && restoring) || (!done && !restoring) {
            let cut = pieceFolder(source, piece)
            if try Self.hasDirectory(cut) {
                try fm.removeItem(at: cut)
                try PartFile.syncDirectory(cut.deletingLastPathComponent())
            }
            if done { try Self.erasePieceRows(db, piece.uuidString) }
        }
        try PartFile.syncDirectory(folder(source))
    }

    // Move existing pieces only after the card transaction accepts a split. Until then
    // rollback needs just the original ownership rows and no reverse file operations.
    func finishPieceMove(_ db: Database, _ row: Row, _ source: UUID, _ target: UUID) throws {
        let pieces = try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?", arguments: [target.uuidString])
        guard !pieces.isEmpty else { return }
        let people = try JSONDecoder().decode([String: String].self, from: row["people"])
        let runs = try JSONDecoder().decode([String: String].self, from: row["runMap"])
        for key in pieces {
            guard let piece = UUID(uuidString: key) else { throw MeetingAudioError.unavailable }
            let old = pieceFolder(source, piece), new = pieceFolder(target, piece)
            if try Self.hasDirectory(old) {
                try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: old, to: new)
                try PartFile.syncDirectory(old.deletingLastPathComponent())
                try PartFile.syncDirectory(new.deletingLastPathComponent())
            }
            // A shared assignment may still exist on the first side of this split.
            let shared = try Int64.fetchAll(db, sql: """
                SELECT id FROM cut_assignments WHERE piece=? AND id IN (SELECT id FROM assignments) ORDER BY id
                """, arguments: [key])
            for assignment in shared {
                try db.execute(sql: "UPDATE cut_assignments SET id=\(MeetingStore.nextAssignment) WHERE piece=? AND id=?",
                               arguments: [key, assignment])
            }
            for (from, to) in runs {
                for table in ["words", "turns", "activity", "echoParts", "assignments"] {
                    try db.execute(sql: "UPDATE cut_\(table) SET run=? WHERE piece=? AND run=?", arguments: [to, key, from])
                }
            }
            for (from, to) in people {
                try db.execute(sql: "UPDATE cut_assignments SET person=? WHERE piece=? AND person=?", arguments: [to, key, from])
            }
            if try db.tableExists("cut_packedAudio") {
                try db.execute(sql: "UPDATE cut_packedAudio SET meeting=? WHERE piece=?", arguments: [target.uuidString, key])
            }
        }
    }
}
