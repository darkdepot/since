import Foundation
import GRDB
import WhisprCore

package struct CleanedMicrophone: Sendable {
    package let words: [TimedWord]
    package let copy: [TimedWord]
    package let marker: String

    package init(words: [TimedWord], copy: [TimedWord], marker: String) {
        self.words = words
        self.copy = copy
        self.marker = marker
    }
}

package enum StepOutput: Sendable {
    case prepared
    case microphone(cleaned: CleanedMicrophone?, parts: [EchoPart] = [], turns: [Transcript.AttributedTurn])
    case macAudio([TimedWord])
    case activity([Activity])
    case turns([Transcript.AttributedTurn], voiceNames: [Int: String] = [:])

    var step: ProcessingStep {
        switch self {
        case .prepared: .prepare
        case .microphone: .microphone
        case .macAudio: .macAudio
        case .activity: .diarization
        case .turns: .turns
        }
    }
}

extension MeetingStore {
    package func claim(_ key: ReviewKey) async throws -> Int64 {
        try await Self.io {
            try disk.db.write { db in
                let id = key.runID.uuidString
                try db.execute(sql: """
                    UPDATE runs SET status='running' WHERE id=? AND meeting=? AND status IN ('queued','failed')
                    AND (status='queued' OR kind='afterStop')
                    AND NOT EXISTS (SELECT 1 FROM runs WHERE status='running')
                    """, arguments: [id, key.meetingID.uuidString])
                guard db.changesCount == 1 else { throw MeetingAudioError.busy }
                try db.execute(sql: "INSERT INTO attempts(run,started) VALUES (?,?)",
                               arguments: [id, Date().timeIntervalSince1970])
                return db.lastInsertedRowID
            }
        }
    }

    // Attempt row IDs can be reused after deletion. Only a deleted meeting may drop a stale write.
    private static func acceptedResult(_ db: Database, _ key: ReviewKey) throws -> Bool {
        if db.changesCount == 1 { return true }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM deletedMeetings WHERE id=?", arguments: [key.meetingID.uuidString]) != nil {
            return false
        }
        throw MeetingAudioError.busy
    }

    package func checkpointMicrophone(_ words: [TimedWord], key: ReviewKey, attempt: Int64, workerRSS: Int64) async throws {
        try await Self.io {
            try disk.db.write { db in
                let id = key.runID.uuidString
                try db.execute(sql: """
                    UPDATE runs SET rawMicSaved=1 WHERE id=? AND meeting=? AND status='running'
                    AND nextStep=? AND rawMicSaved=0
                    AND EXISTS (SELECT 1 FROM attempts WHERE id=? AND run=runs.id AND outcome IS NULL)
                    """, arguments: [id, key.meetingID.uuidString, ProcessingStep.microphone.rawValue, attempt])
                guard try Self.acceptedResult(db, key) else { return }
                try Self.insertWords(db, id, "mic", words)
                try db.execute(sql: "UPDATE attempts SET workerRSS=max(workerRSS,?) WHERE id=?", arguments: [workerRSS, attempt])
            }
        }
    }

    package func save(_ output: StepOutput, key: ReviewKey, attempt: Int64, appRSS: Int64, workerRSS: Int64) async throws {
        try await Self.io {
            try disk.db.write { db in
                let id = key.runID.uuidString
                let final = output.step == .turns
                if final { try disk.probe(.remote, .beforeSaveTurns) }
                try db.execute(sql: """
                    UPDATE runs SET nextStep=CASE WHEN kind='trial' AND nextStep=? THEN ? ELSE nextStep+1 END,
                    status=? WHERE id=? AND meeting=? AND status='running'
                    AND nextStep=? AND EXISTS (SELECT 1 FROM attempts WHERE id=? AND run=runs.id AND outcome IS NULL)
                    """, arguments: [ProcessingStep.microphone.rawValue, ProcessingStep.diarization.rawValue,
                                     final ? "complete" : "running", id, key.meetingID.uuidString, output.step.rawValue, attempt])
                guard try Self.acceptedResult(db, key) else { return }
                switch output {
                case .prepared: break
                case .microphone(let cleaned, let parts, let turns):
                    let insert = try db.makeStatement(sql: "INSERT INTO echoParts(run,startUS,leadUS,measured) VALUES (?,?,?,?)")
                    for part in parts {
                        try insert.execute(arguments: [id, part.startUS, part.leadUS, part.measured])
                    }
                    if let cleaned {
                        try Self.insertWords(db, id, "micClean", cleaned.words)
                        try Self.insertWords(db, id, "micCopy", cleaned.copy)
                        try db.execute(sql: "UPDATE runs SET echo=? WHERE id=?", arguments: [cleaned.marker, id])
                        // The cleaner only saw live audio. Hidden intervals still use
                        // the microphone transcript from the previous run.
                        if try Int.fetchOne(db, sql: """
                            SELECT 1 FROM runs r JOIN runs base ON base.id=r.baseRun
                            WHERE r.id=? AND coalesce(base.echo,'')=''
                            """, arguments: [id]) != nil {
                            try db.execute(sql: """
                                INSERT INTO cut_words SELECT piece,run,'micClean',ordinal,text,startUS,endUS
                                FROM cut_words WHERE run=? AND channel='mic' AND piece NOT IN (
                                    SELECT piece FROM cut_words WHERE run=? AND channel='micClean')
                                """, arguments: [id, id])
                            try db.execute(sql: """
                                INSERT OR IGNORE INTO clippedWords SELECT run,'micClean',startUS,endUS
                                FROM clippedWords WHERE run=? AND channel='mic'
                                """, arguments: [id])
                        }
                    }
                    try Self.storeTurns(db, id, turns)
                case .macAudio(let words):
                    try Self.insertWords(db, id, "remote", words)
                case .activity(let values):
                    let insert = try db.makeStatement(sql: "INSERT INTO activity VALUES (?,?,?,?)")
                    for a in values {
                        try insert.execute(arguments: [id, a.group, a.span.startUS, a.span.endUS])
                    }
                    try db.execute(sql: "INSERT INTO voiceGroups SELECT DISTINCT run,speaker FROM activity WHERE run=?", arguments: [id])
                case .turns(let turns, let voiceNames):
                    // Also covers resumed runs whose diarization finished in an older build.
                    try db.execute(sql: """
                        INSERT INTO voiceGroups(run,speaker) SELECT ?,1
                        WHERE NOT EXISTS (SELECT 1 FROM voiceGroups WHERE run=?)
                        """, arguments: [id, id])
                    // Replace preliminary microphone turns saved before remote words were available.
                    try db.execute(sql: "DELETE FROM turns WHERE run=? AND channel='mic'", arguments: [id])
                    try Self.storeTurns(db, id, turns)
                    if !voiceNames.isEmpty {
                        let insert = try db.makeStatement(sql: """
                            INSERT OR REPLACE INTO voiceNames(run, voice, externalID)
                            SELECT ?, speaker, ? FROM voiceGroups WHERE run=? AND speaker=?
                              AND EXISTS (SELECT 1 FROM people WHERE externalID=?)
                            """)
                        for (voice, externalID) in voiceNames.sorted(by: { $0.key < $1.key }) {
                            try insert.execute(arguments: [id, externalID, id, voice, externalID])
                        }
                    }
                }
                try db.execute(sql: """
                    UPDATE attempts SET appRSS=max(appRSS,?), workerRSS=max(workerRSS,?) WHERE id=?
                    """, arguments: [appRSS, workerRSS, attempt])
                if final {
                    try Self.transferAfterJoin(db, key: key)
                    try Self.endAttempt(db, attempt, outcome: "complete")
                    try db.execute(sql: """
                        UPDATE runs SET reprocessingDurationUS=(SELECT elapsedUS FROM attempts WHERE id=?)
                        WHERE id=? AND kind='trial'
                        """, arguments: [attempt, id])
                }
            }
        }
    }

    package func fail(_ key: ReviewKey, attempt: Int64, appRSS: Int64, interrupted: Bool = false) async throws {
        try await Self.io {
            try disk.db.write { db in
                try db.execute(sql: "UPDATE attempts SET appRSS=max(appRSS,?) WHERE id=? AND run=? AND outcome IS NULL",
                               arguments: [appRSS, attempt, key.runID.uuidString])
                guard db.changesCount == 1 else { return }
                try Self.endAttempt(db, attempt, outcome: interrupted ? "interrupted" : "failed")
                try db.execute(sql: "UPDATE runs SET status='failed' WHERE id=?", arguments: [key.runID.uuidString])
            }
        }
    }

    private static func endAttempt(_ db: Database, _ attempt: Int64, outcome: String) throws {
        let now = Date().timeIntervalSince1970
        try db.execute(sql: """
            UPDATE attempts SET outcome=?, elapsedUS=CAST(max(0,?-started)*1000000 AS INTEGER),
              stopToTextUS=CASE WHEN ?='complete' AND (SELECT stoppedAt FROM runs WHERE id=attempts.run)>0 THEN CAST(max(0,?-(
                SELECT stoppedAt FROM runs WHERE id=attempts.run))*1000000 AS INTEGER) END
            WHERE id=?
            """, arguments: [outcome, now, outcome, now, attempt])
    }

    private static func insertWords(_ db: Database, _ run: String, _ channel: String, _ words: [TimedWord]) throws {
        let sql = try db.makeStatement(sql: "INSERT INTO words VALUES (?,?,?,?,?,?)")
        for (i, w) in words.enumerated() {
            try sql.execute(arguments: [run, channel, i, w.text, w.span.startUS, w.span.endUS])
        }
    }

    private static func storeTurns(_ db: Database, _ run: String, _ turns: [Transcript.AttributedTurn]) throws {
        let insert = try db.makeStatement(sql: """
            INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap,guessed) VALUES (?,?,?,?,?,?,?,?,?)
            ON CONFLICT(run,id) DO UPDATE SET overlap=excluded.overlap
            """)
        for attributed in turns {
            let t = attributed.turn
            let speaker: Int
            switch t.speaker {
            case .me: speaker = 0
            case .remote(let group): speaker = group
            case .unknown: throw MeetingAudioError.invalidAssignment
            }
            try insert.execute(arguments: [run, t.id, t.channel.rawValue, t.span.startUS, t.span.endUS, speaker, t.text, t.overlap, attributed.guessed])
        }
    }

    static func numberedWords(_ db: Database, run: String, channel: String,
                              piece: UUID? = nil, original: Bool = false) throws -> [TranscriptLines.NumberedWord] {
        let rows: [Row]
        if let piece {
            rows = try Row.fetchAll(db, sql: "SELECT ordinal,text,startUS,endUS FROM cut_words WHERE piece=? AND run=? AND channel=? ORDER BY ordinal",
                                    arguments: [piece.uuidString, run, channel])
        } else {
            let table = original ? "original_words" : "words"
            rows = try Row.fetchAll(db, sql: "SELECT ordinal,text,startUS,endUS FROM \(table) WHERE run=? AND channel=? ORDER BY ordinal",
                                    arguments: [run, channel])
        }
        return try rows.map {
            guard let span = Span($0["startUS"], $0["endUS"]) else { throw MeetingAudioError.invalidRange }
            return ($0["ordinal"], TimedWord(text: $0["text"], span: span))
        }
    }

    private static func words(_ db: Database, run: String, channel: String) throws -> [TimedWord] {
        try numberedWords(db, run: run, channel: channel).map(\.word)
    }

    package func rawMicrophone(_ key: ReviewKey) async throws -> [TimedWord] {
        try await microphoneWords(key, channel: "mic")
    }

    package func microphoneCopy(_ key: ReviewKey) async throws -> [TimedWord] {
        try await microphoneWords(key, channel: "micCopy")
    }

    private func microphoneWords(_ key: ReviewKey, channel: String) async throws -> [TimedWord] {
        try await Self.io {
            try disk.db.read { db in
                try Self.words(db, run: Self.checkedRun(key, db), channel: channel)
            }
        }
    }

    package func analysisInputs(_ key: ReviewKey) async throws -> ([TimedWord], [TimedWord], [Activity]) {
        try await Self.io {
            try disk.db.read { db in
                let id = try Self.checkedRun(key, db)
                let echo = try String.fetchOne(db, sql: "SELECT echo FROM runs WHERE id=?", arguments: [id])
                let activity = try Row.fetchAll(db, sql: "SELECT * FROM activity WHERE run=?", arguments: [id]).map {
                    guard let span = Span($0["startUS"], $0["endUS"]) else { throw MeetingAudioError.invalidRange }
                    return Activity(group: $0["speaker"], span: span)
                }
                return try (Self.words(db, run: id, channel: echo?.isEmpty == false ? "micClean" : "mic"),
                            Self.words(db, run: id, channel: "remote"), activity)
            }
        }
    }

    /// Known remote flags only. A missing entry has no measurement in this version.
    package func turnGuessesForScoring(_ key: ReviewKey) async throws -> [String: Bool] {
        try await Self.io {
            try disk.db.read { db in
                let run = try Self.checkedRun(key, db)
                let rows = try Row.fetchAll(db, sql: """
                    SELECT id,guessed FROM turns WHERE run=? AND channel='remote' AND guessed IS NOT NULL
                    """, arguments: [run])
                return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["guessed"] as Bool) })
            }
        }
    }

    public func transcript(_ key: ReviewKey) async throws -> [Turn] {
        try await Self.io {
            try disk.db.read { db in
                try Self.readLines(key, db).transcript.lines.map(\.turn)
            }
        }
    }

    package func sourceTurns(_ key: ReviewKey) async throws -> [Turn] {
        try await Self.io { try disk.db.read { try Self.sourceTurns(key, $0) } }
    }

    package func linesSummary(meetingNumber: Int) async throws -> (TranscriptLines, Double) {
        try await Self.io {
            try disk.db.read { db in
                let row = try Row.fetchOne(db, sql: """
                    SELECT r.* FROM visibleRuns r JOIN meetingNumbers n ON r.meeting=n.meeting WHERE n.number=?
                    """, arguments: [meetingNumber])
                guard let row else { throw MeetingAudioError.missingMeeting }
                let key = try Self.run(row, in: db).key
                return try Self.readLines(key, db)
            }
        }
    }

    static func readLines(_ key: ReviewKey, _ db: Database, source: [Turn]? = nil, piece: UUID? = nil,
                          extraBoundaries: [Int64] = []) throws -> (transcript: TranscriptLines, buildMS: Double) {
        let turns = try source ?? sourceTurns(key, db, piece: piece)
        guard !turns.isEmpty else { return (TranscriptLines.build(turns: [], microphone: [], remote: []), 0) }
        let run = key.runID.uuidString
        let echo = try String.fetchOne(db, sql: "SELECT echo FROM runs WHERE id=?", arguments: [run])
        let mic = try numberedWords(db, run: run, channel: echo?.isEmpty == false ? "micClean" : "mic", piece: piece)
        let remote = try numberedWords(db, run: run, channel: "remote", piece: piece)
        let edits = try corrections(db, run: run, turns: turns, lastRemote: remote.last?.number, piece: piece)
        var boundaries: [Int64] = piece == nil ? try Int64.fetchAll(db, sql: """
            SELECT j.offsetUS FROM recordingJoins j JOIN runs r ON r.id=j.run
            WHERE r.meeting=? AND r.publication <= coalesce((SELECT publication FROM runs WHERE id=?), r.publication)
            ORDER BY j.offsetUS
            """, arguments: [key.meetingID.uuidString, run]) : []
        if !extraBoundaries.isEmpty {
            boundaries.append(contentsOf: extraBoundaries)
            boundaries.sort()
        }
        let start = ContinuousClock.now
        let transcript = TranscriptLines.build(turns: turns, microphone: mic, remote: remote,
                                               corrections: edits.map(\.edit), boundaries: boundaries)
        let elapsed = start.duration(to: .now).components
        return (transcript, Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
    }

    static func corrections(_ db: Database, run: String, turns: [Turn], lastRemote: Int?,
                            piece: UUID? = nil, original: Bool = false) throws
        -> [(id: Int64, edit: TranscriptLines.Correction)] {
        let starts = turns.filter { $0.channel == .remote }.compactMap { remoteOrdinal($0.id) }.sorted()
        var legacyEnds: [Int: Int] = [:]
        for (first, next) in zip(starts, starts.dropFirst()) {
            legacyEnds[first] = next - 1
        }
        if let lastStart = starts.last { legacyEnds[lastStart] = lastRemote }
        let rows: [Row]
        if let piece {
            rows = try Row.fetchAll(db, sql: """
                SELECT id,turn,lastWord,person,selectedWords FROM cut_assignments WHERE piece=? AND run=? AND turn IS NOT NULL ORDER BY id
                """, arguments: [piece.uuidString, run])
        } else {
            let table = original ? "original_assignments" : "assignments"
            rows = try Row.fetchAll(db, sql: """
                SELECT id,turn,lastWord,person,selectedWords FROM \(table) WHERE run=? AND turn IS NOT NULL ORDER BY id
                """, arguments: [run])
        }
        return try rows.map { row in
            guard let first = remoteOrdinal(row["turn"]), let last = row["lastWord"] as Int? ?? legacyEnds[first],
                  first <= last else { throw MeetingAudioError.invalidAssignment }
            let selected = try (row["selectedWords"] as Data?).map { try JSONDecoder().decode([Int].self, from: $0) }
            return (row["id"], TranscriptLines.Correction(words: first...last, person: row["person"], selectedWords: selected))
        }
    }

    static func remoteOrdinal(_ id: String) -> Int? {
        guard id.hasPrefix("remote-"), let number = Int(id.dropFirst("remote-".count)), number >= 0 else { return nil }
        return number
    }

    static func sourceTurns(_ key: ReviewKey, _ db: Database, piece: UUID? = nil, original: Bool = false) throws -> [Turn] {
        let rows: [Row]
        if let piece {
            rows = try Row.fetchAll(db, sql: """
                SELECT id,channel,startUS,endUS,speaker,text,overlap FROM cut_turns
                WHERE piece=? AND run=? ORDER BY startUS,id
                """, arguments: [piece.uuidString, key.runID.uuidString])
        } else {
            let table = original ? "original_turns" : "turns"
            rows = try Row.fetchAll(db, sql: """
                SELECT \(table).id,channel,startUS,endUS,speaker,text,overlap FROM \(table) JOIN runs ON runs.id=\(table).run
                WHERE run=? AND meeting=? ORDER BY startUS,\(table).id
                """, arguments: [key.runID.uuidString, key.meetingID.uuidString])
        }
        return try rows.map {
            guard let channel = Channel(rawValue: $0["channel"]), let span = Span($0["startUS"], $0["endUS"])
            else { throw MeetingAudioError.invalidRange }
            let voice: Int? = $0["speaker"]
            let speaker: Speaker = channel == .mic ? .me : voice.map(Speaker.remote) ?? .unknown
            return Turn(id: $0["id"], span: span, speaker: speaker, text: $0["text"], overlap: $0["overlap"], channel: channel)
        }
    }
}

public struct AnalysisMeasurement: Sendable {
    package let startedAt: Date
    public let elapsedUS: Int64?
    public let stopToTextUS: Int64?
    public let applicationPeakBytes: Int64
    public let workerPeakBytes: Int64
}

extension MeetingStore {
    public func measurements(_ key: ReviewKey) async throws -> [AnalysisMeasurement] {
        try await Self.io {
            try disk.db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT started, elapsedUS, stopToTextUS, appRSS, workerRSS FROM attempts JOIN runs ON runs.id=attempts.run
                    WHERE run=? AND meeting=? ORDER BY attempts.id
                    """, arguments: [key.runID.uuidString, key.meetingID.uuidString]).map {
                    AnalysisMeasurement(startedAt: Date(timeIntervalSince1970: $0["started"]),
                                        elapsedUS: $0["elapsedUS"], stopToTextUS: $0["stopToTextUS"],
                                        applicationPeakBytes: $0["appRSS"], workerPeakBytes: $0["workerRSS"])
                }
            }
        }
    }
}
