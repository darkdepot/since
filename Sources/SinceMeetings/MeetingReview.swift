import Foundation
import GRDB
import SinceCore

public enum ReviewTarget: Hashable, Sendable {
    case group(Int)
    case turn(String)
}

public enum MeetingPerson: Sendable {
    case existing(String)
    case new(String)
}

/// Line assignments refer to immutable source word numbers and meeting-local people.
public struct MeetingReview: Sendable {
    public let meeting: Meeting
    public let groupNames: [Int: Participant]
    /// Voice-matched Since person external IDs (`voiceNames`), kept separate from owner signatures (`groupNames`).
    public let voiceNames: [Int: String]
    public let authors: [String: Participant]
    public let finished: Bool

    public let canUndo: Bool

    public init(meeting: Meeting, groupNames: [Int: Participant], voiceNames: [Int: String] = [:],
                authors: [String: Participant], finished: Bool, canUndo: Bool) {
        self.meeting = meeting
        self.groupNames = groupNames
        self.voiceNames = voiceNames
        self.authors = authors
        self.finished = finished
        self.canUndo = canUndo
    }

    public func participant(for turn: Turn) -> Participant? {
        if let person = authors[turn.id] { return person }
        if case .remote(let voice) = turn.speaker { return groupNames[voice] }
        return nil
    }

    /// Voice-matched Since person ID when the turn has no owner signature (neither line nor group).
    public func voiceName(for turn: Turn) -> String? {
        guard participant(for: turn) == nil, case .remote(let voice) = turn.speaker else { return nil }
        return voiceNames[voice]
    }

    public func author(of turn: Turn) -> String {
        if let person = participant(for: turn) { return person.name }
        switch turn.speaker {
        case .me: return "Я"
        case .remote(let n): return "Голос \(n)"
        case .unknown: return "Не определён"
        }
    }
}

extension MeetingDatabase {
    // Migration copies may predate both cut assignments and external links.
    static func removeUnusedNames(_ db: Database, _ people: [String]) throws {
        guard !people.isEmpty else { return }
        let saved = try db.tableExists("cut_assignments")
        let hasLinks = try db.columns(in: "people").contains { $0.name == "linkedAtAssignment" }
        for id in Set(people) {
            let last = try Int64.fetchOne(db, sql: "SELECT max(id) FROM assignments WHERE person=?", arguments: [id])
            let cut = saved ? try Int64.fetchOne(db, sql: "SELECT max(id) FROM cut_assignments WHERE person=?", arguments: [id]) : nil
            if let latest = [last, cut].compactMap({ $0 }).max() {
                if hasLinks {
                    try db.execute(sql: "UPDATE people SET externalID=NULL,linkedAtAssignment=NULL WHERE id=? AND linkedAtAssignment>?",
                                   arguments: [id, latest])
                }
            } else {
                try db.execute(sql: "DELETE FROM people WHERE id=?", arguments: [id])
            }
        }
    }

    static let reviewSchema = """
        ALTER TABLE runs ADD COLUMN reviewFinished INTEGER NOT NULL DEFAULT 0;
        CREATE TABLE meetingNumbers(number INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting TEXT NOT NULL UNIQUE REFERENCES meetings(id), wrongAuthors INTEGER CHECK(wrongAuthors >= 0));
        INSERT INTO meetingNumbers(meeting) SELECT id FROM meetings ORDER BY rowid;
        CREATE TRIGGER numberMeeting AFTER INSERT ON meetings BEGIN
            INSERT INTO meetingNumbers(meeting) VALUES (NEW.id);
        END;
        CREATE TABLE people(id TEXT PRIMARY KEY NOT NULL, meeting TEXT NOT NULL REFERENCES meetings(id), name TEXT NOT NULL);
        CREATE INDEX meetingPeople ON people(meeting);
        CREATE TABLE assignments(id INTEGER PRIMARY KEY, run TEXT NOT NULL REFERENCES runs(id),
            voice INTEGER, turn TEXT, person TEXT NOT NULL REFERENCES people(id),
            CHECK ((voice IS NULL) != (turn IS NULL)));
        CREATE INDEX assignmentRun ON assignments(run,id);
        CREATE TABLE reviewEvents(id INTEGER PRIMARY KEY, run TEXT NOT NULL REFERENCES runs(id),
            kind TEXT NOT NULL CHECK(kind IN ('opened','played','group','turn','undo','closed')),
            session TEXT, instant REAL NOT NULL);
        CREATE UNIQUE INDEX sessionEvent ON reviewEvents(session,kind) WHERE session IS NOT NULL;
        CREATE INDEX eventRun ON reviewEvents(run,kind);
        """
}

extension MeetingStore {
    public func review(_ key: ReviewKey) async throws -> MeetingReview {
        try await Self.io {
            try disk.db.read { db in
                let run = try Self.checkedRun(key, db)
                let people = try Row.fetchAll(db, sql: "SELECT id,name,externalID FROM people WHERE meeting=? ORDER BY rowid",
                                              arguments: [key.meetingID.uuidString]).map {
                    Participant(id: $0["id"], name: $0["name"], externalID: $0["externalID"])
                }
                let source = try Self.sourceTurns(key, db)
                let lines = try Self.readLines(key, db, source: source).transcript.lines
                let turns = lines.map(\.turn)
                guard let meeting = Meeting(key: key, title: "Встреча", people: people, orderedTurns: turns, sourceTurns: source)
                else { throw MeetingAudioError.unavailable }
                let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
                var canUndo = false
                var groups: [Int: Participant] = [:]
                var authors: [String: Participant] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT * FROM assignments WHERE run=? ORDER BY id", arguments: [run]) {
                    if !(row["transferred"] as Bool) { canUndo = true }
                    guard let person = byID[row["person"]] else { throw MeetingAudioError.unavailable }
                    if let group: Int = row["voice"] { groups[group] = person }
                }
                if !canUndo {
                    canUndo = try Int.fetchOne(db, sql: """
                        SELECT 1 FROM voiceRejections WHERE run=? AND transferred=0 LIMIT 1
                        """, arguments: [run]) != nil
                }
                for line in lines {
                    if case .person(let id) = line.author { authors[line.id] = byID[id] }
                }
                var voiceNames: [Int: String] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT vn.voice, vn.externalID FROM voiceNames vn
                    WHERE vn.run=?
                      AND NOT EXISTS (
                          SELECT 1 FROM voiceRejections vr
                          WHERE vr.run=vn.run AND vr.voice=vn.voice AND vr.externalID=vn.externalID
                      )
                    """, arguments: [run]) {
                    voiceNames[row["voice"]] = row["externalID"]
                }
                let finished = try Bool.fetchOne(db, sql: "SELECT reviewFinished FROM runs WHERE id=?", arguments: [run]) == true
                return MeetingReview(meeting: meeting, groupNames: groups, voiceNames: voiceNames, authors: authors,
                                     finished: finished, canUndo: canUndo)
            }
        }
    }

    static func checkedRun(_ key: ReviewKey, _ db: Database) throws -> String {
        guard let run = try String.fetchOne(db, sql: "SELECT id FROM runs WHERE id=? AND meeting=?",
                                            arguments: [key.runID.uuidString, key.meetingID.uuidString])
        else { throw MeetingAudioError.missingMeeting }
        return run
    }

    /// A rejection (`vr`) is active while the voice's latest group assignment does not name that same person.
    static let activeVoiceRejectionSQL = """
        NOT EXISTS (
            SELECT 1 FROM assignments a JOIN people p ON p.id=a.person
            WHERE a.run=vr.run AND a.voice=vr.voice
              AND a.id=(SELECT max(b.id) FROM assignments b WHERE b.run=a.run AND b.voice=a.voice)
              AND p.externalID=vr.externalID
        )
        """

    // A trimmed selection and voice rejections share one undo counter with assignments.
    static let nextAssignment = """
        (SELECT max(coalesce((SELECT max(id) FROM assignments),0),
                    coalesce((SELECT max(id) FROM cut_assignments),0),
                    coalesce((SELECT max(id) FROM voiceRejections),0))+1)
        """

    /// Returns a strictly increasing edit timestamp (microseconds since Unix epoch) for `run`,
    /// or `supplied` when provided explicitly.
    static func nextEditTimestamp(_ db: Database, run: String, supplied: Int64?) throws -> Int64 {
        if let supplied { return supplied }
        let nowUS = Int64((Date().timeIntervalSince1970 * 1_000_000).rounded())
        let maxAssign = try Int64.fetchOne(db, sql: "SELECT max(editedAt) FROM assignments WHERE run=?", arguments: [run]) ?? 0
        let maxRej = try Int64.fetchOne(db, sql: "SELECT max(editedAt) FROM voiceRejections WHERE run=?", arguments: [run]) ?? 0
        return max(nowUS, max(maxAssign, maxRej) + 1)
    }

    /// Omitting the ID keeps the existing link. A conflicting link is rejected.
    public func assign(_ person: MeetingPerson, to target: ReviewTarget, in key: ReviewKey,
                       externalID: String? = nil, editedAt: Int64? = nil, writer: String? = nil) async throws {
        try await Self.io {
            try disk.db.write { db in
                let run = try Self.checkedRun(key, db)
                let meeting = key.meetingID.uuidString
                let stamp = try Self.nextEditTimestamp(db, run: run, supplied: editedAt)
                let normalizedWriter = writer?.isEmpty == false ? writer : nil
                let id: String
                switch person {
                case .existing(let selected):
                    guard try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM people WHERE id=:id AND meeting=:meeting
                          AND (:external IS NULL OR externalID IS NULL OR externalID=:external))
                        """, arguments: ["id": selected, "meeting": meeting, "external": externalID]) == true
                    else { throw MeetingAudioError.invalidAssignment }
                    id = selected
                case .new(let text):
                    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { throw MeetingAudioError.invalidAssignment }
                    id = UUID().uuidString
                    try db.execute(sql: "INSERT INTO people(id,meeting,name) VALUES (?,?,?)", arguments: [id, meeting, name])
                }
                let kind: String
                switch target {
                case .group(let voice):
                    kind = "group"
                    try db.execute(sql: """
                        INSERT INTO assignments(id,run,voice,person,editedAt,writer)
                        SELECT \(Self.nextAssignment),run,speaker,?,?,? FROM voiceGroups WHERE run=? AND speaker=?
                        """, arguments: [id, stamp, normalizedWriter, run, voice])
                case .turn(let turn):
                    kind = "turn"
                    guard let line = try Self.readLines(key, db).transcript.lines.first(where: { $0.id == turn && $0.channel == .remote })
                    else { throw MeetingAudioError.invalidAssignment }
                    try db.execute(sql: "INSERT INTO assignments(id,run,turn,lastWord,person,editedAt,writer) VALUES (\(Self.nextAssignment),?,?,?,?,?,?)",
                                   arguments: [run, turn, line.lastWord, id, stamp, normalizedWriter])
                }
                guard db.changesCount == 1 else { throw MeetingAudioError.invalidAssignment }
                if let externalID {
                    try db.execute(sql: "UPDATE people SET externalID=?,linkedAtAssignment=? WHERE id=? AND externalID IS NULL",
                                   arguments: [externalID, db.lastInsertedRowID, id])
                }
                try Self.event(db, run: run, kind: kind)
            }
        }
    }

    /// Rejects a voice-matched name ("Not Anna") without creating a person or touching owner assignments.
    public func rejectVoiceName(_ externalID: String, for voice: Int, in key: ReviewKey,
                                editedAt: Int64? = nil, writer: String? = nil) async throws {
        try await Self.io {
            try disk.db.write { db in
                let run = try Self.checkedRun(key, db)
                let stamp = try Self.nextEditTimestamp(db, run: run, supplied: editedAt)
                let normalizedWriter = writer?.isEmpty == false ? writer : nil
                guard try Int.fetchOne(db, sql: """
                    SELECT 1 FROM voiceNames
                    WHERE run=? AND voice=? AND externalID=?
                      AND NOT EXISTS (
                          SELECT 1 FROM voiceRejections
                          WHERE run=? AND voice=? AND externalID=?
                      )
                      AND NOT EXISTS (
                          SELECT 1 FROM assignments
                          WHERE run=? AND voice=?
                      )
                    """, arguments: [run, voice, externalID, run, voice, externalID, run, voice]) != nil
                else { throw MeetingAudioError.invalidAssignment }
                try db.execute(sql: """
                    INSERT INTO voiceRejections(id, run, voice, externalID, transferred, editedAt, writer)
                    VALUES (\(Self.nextAssignment), ?, ?, ?, 0, ?, ?)
                    """, arguments: [run, voice, externalID, stamp, normalizedWriter])
                try Self.event(db, run: run, kind: "group")
            }
        }
    }

    /// Remove every local occurrence and return the meetings whose transcripts need refreshing.
    @discardableResult
    public func forget(externalID: String) async throws -> Set<UUID> {
        try await Self.io {
            let affected = try disk.db.write { db -> Set<UUID> in
                let people = try Row.fetchAll(db, sql: "SELECT id,meeting FROM people WHERE externalID=?", arguments: [externalID])
                if !people.isEmpty {
                    let removed = Set(people.map { $0["id"] as String })
                    try db.execute(sql: """
                        DELETE FROM voiceFingerprints
                        WHERE (run, voice) IN (
                            SELECT a.run, a.voice FROM assignments a JOIN people p ON p.id=a.person
                            WHERE p.externalID=? AND a.voice IS NOT NULL
                        ) OR run IN (
                            SELECT DISTINCT a.run FROM assignments a JOIN people p ON p.id=a.person
                            WHERE p.externalID=? AND a.turn IS NOT NULL
                        )
                        """, arguments: [externalID, externalID])
                    try Self.preserveLineEdits(db, externalID: externalID, removing: removed, original: false)
                    try db.execute(sql: """
                        DELETE FROM assignments WHERE person IN (SELECT id FROM people WHERE externalID=?)
                        """, arguments: [externalID])
                    try db.execute(sql: """
                        DELETE FROM cut_assignments WHERE person IN (SELECT id FROM people WHERE externalID=?)
                        """, arguments: [externalID])
                    if try db.tableExists("original_assignments") {
                        try Self.preserveLineEdits(db, externalID: externalID, removing: removed, original: true)
                        try db.execute(sql: """
                            DELETE FROM original_assignments WHERE person IN (SELECT id FROM people WHERE externalID=?)
                            """, arguments: [externalID])
                    }
                    try db.execute(sql: "DELETE FROM people WHERE externalID=?", arguments: [externalID])
                }
                var affected = try Set(people.map { row -> UUID in
                    guard let id = UUID(uuidString: row["meeting"]) else { throw MeetingAudioError.unavailable }
                    return id
                })
                for raw in try String.fetchAll(db, sql: """
                    SELECT DISTINCT r.meeting FROM voiceNames vn JOIN runs r ON r.id=vn.run WHERE vn.externalID=?
                    UNION
                    SELECT DISTINCT r.meeting FROM voiceRejections vr JOIN runs r ON r.id=vr.run WHERE vr.externalID=?
                    """, arguments: [externalID, externalID]) {
                    guard let id = UUID(uuidString: raw) else { throw MeetingAudioError.unavailable }
                    affected.insert(id)
                }
                try db.execute(sql: "DELETE FROM voiceNames WHERE externalID=?", arguments: [externalID])
                try db.execute(sql: "DELETE FROM voiceRejections WHERE externalID=?", arguments: [externalID])
                if try db.tableExists("original_voiceNames") {
                    for raw in try String.fetchAll(db, sql: """
                        SELECT DISTINCT r.meeting FROM original_voiceNames vn JOIN runs r ON r.id=vn.run WHERE vn.externalID=?
                        """, arguments: [externalID]) {
                        guard let id = UUID(uuidString: raw) else { throw MeetingAudioError.unavailable }
                        affected.insert(id)
                    }
                    try db.execute(sql: "DELETE FROM original_voiceNames WHERE externalID=?", arguments: [externalID])
                }
                if try db.tableExists("original_voiceRejections") {
                    for raw in try String.fetchAll(db, sql: """
                        SELECT DISTINCT r.meeting FROM original_voiceRejections vr JOIN runs r ON r.id=vr.run WHERE vr.externalID=?
                        """, arguments: [externalID]) {
                        guard let id = UUID(uuidString: raw) else { throw MeetingAudioError.unavailable }
                        affected.insert(id)
                    }
                    try db.execute(sql: "DELETE FROM original_voiceRejections WHERE externalID=?", arguments: [externalID])
                }
                // Always sweep orphaned fingerprints even when the person has no row in `people`.
                try db.execute(sql: """
                    DELETE FROM voiceFingerprints
                    WHERE NOT EXISTS (
                        SELECT 1 FROM assignments a JOIN people p ON p.id=a.person
                        WHERE a.run=voiceFingerprints.run AND a.voice=voiceFingerprints.voice
                          AND a.id=(SELECT max(b.id) FROM assignments b WHERE b.run=a.run AND b.voice=a.voice)
                          AND p.externalID IS NOT NULL
                    ) AND NOT EXISTS (
                        SELECT 1 FROM voiceRejections vr
                        WHERE vr.run=voiceFingerprints.run AND vr.voice=voiceFingerprints.voice
                    )
                    """)
                return affected
            }
            // Truncate WAL unconditionally so older page images from earlier edits/deletions cannot survive forget.
            try disk.db.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            try disk.forgetFromBackups(externalID: externalID)
            return affected
        }
    }

    // A deleted edit can split a line or change which words belong to an aside.
    // Pin only selections that would change when replaying the surviving history.
    private static func preserveLineEdits(_ db: Database, externalID: String, removing: Set<String>, original: Bool) throws {
        let table = original ? "original_assignments" : "assignments"
        let runs = try Row.fetchAll(db, sql: """
            SELECT DISTINCT a.run,p.meeting FROM \(table) a JOIN people p ON p.id=a.person
            WHERE p.externalID=? AND a.turn IS NOT NULL
              AND EXISTS (SELECT 1 FROM \(table) b WHERE b.run=a.run AND b.turn IS NOT NULL AND b.id>a.id)
            """, arguments: [externalID])
        for row in runs {
            guard let meeting = UUID(uuidString: row["meeting"]), let run = UUID(uuidString: row["run"])
            else { throw MeetingAudioError.unavailable }
            try preserveLineEdits(db, key: ReviewKey(meetingID: meeting, runID: run), removing: removing, original: original)
        }
    }

    private static func preserveLineEdits(_ db: Database, key: ReviewKey, removing: Set<String>, original: Bool) throws {
        let run = key.runID.uuidString
        let table = original ? "original_assignments" : "assignments"
        let turns = try sourceTurns(key, db, original: original)
        let words = try numberedWords(db, run: run, channel: "remote", original: original)
        var before = TranscriptLines.RemoteEdits(turns: turns, remote: words)
        var after = before
        for (id, edit) in try corrections(db, run: run, turns: turns, lastRemote: words.last?.number, original: original) {
            let selected = before.apply(edit)
            guard !removing.contains(edit.person), !selected.isEmpty,
                  after.apply(edit, matching: selected).isEmpty else { continue }
            after.apply(.init(words: edit.words, person: edit.person, selectedWords: selected))
            try db.execute(sql: "UPDATE \(table) SET selectedWords=? WHERE id=?",
                           arguments: [try JSONEncoder().encode(selected), id])
        }
    }

    public func undoAssignment(in key: ReviewKey) async throws {
        try await Self.io {
            let changed = try disk.db.write { db -> Bool in
                let run = try Self.checkedRun(key, db)
                let lastAssignment = try Int64.fetchOne(db, sql: """
                    SELECT max(id) FROM assignments WHERE run=? AND transferred=0
                    """, arguments: [run])
                let lastRejection = try Int64.fetchOne(db, sql: """
                    SELECT max(id) FROM voiceRejections WHERE run=? AND transferred=0
                    """, arguments: [run])
                if let rejectionID = lastRejection, lastAssignment.map({ rejectionID > $0 }) ?? true {
                    guard let removed = try Row.fetchOne(db, sql: """
                        DELETE FROM voiceRejections WHERE id=? RETURNING voice
                        """, arguments: [rejectionID]) else { return false }
                    let voice: Int = removed["voice"]
                    try Self.event(db, run: run, kind: "undo")
                    try Self.deleteFingerprintIfUnused(db, run: run, voice: voice)
                    return true
                }
                guard let assignmentID = lastAssignment,
                      let removed = try Row.fetchOne(db, sql: """
                          DELETE FROM assignments WHERE id=? RETURNING person, voice, turn
                          """, arguments: [assignmentID]) else { return false }
                let person: String = removed["person"]
                try MeetingDatabase.removeUnusedNames(db, [person])
                try Self.event(db, run: run, kind: "undo")
                if let voice: Int = removed["voice"] {
                    try Self.deleteFingerprintIfUnused(db, run: run, voice: voice)
                } else if removed["turn"] as String? != nil {
                    try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=?", arguments: [run])
                }
                return true
            }
            if changed {
                try disk.db.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            }
        }
    }

    private static func deleteFingerprintIfUnused(_ db: Database, run: String, voice: Int) throws {
        let stillUsed = try Int.fetchOne(db, sql: """
            SELECT 1 FROM assignments a JOIN people p ON p.id=a.person
            WHERE a.run=? AND a.voice=?
              AND a.id=(SELECT max(b.id) FROM assignments b WHERE b.run=a.run AND b.voice=a.voice)
              AND p.externalID IS NOT NULL
            UNION ALL
            SELECT 1 FROM voiceRejections WHERE run=? AND voice=?
            LIMIT 1
            """, arguments: [run, voice, run, voice]) != nil
        if !stillUsed {
            try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=? AND voice=?", arguments: [run, voice])
        }
    }

    static func event(_ db: Database, run: String, kind: String, session: UUID? = nil) throws {
        try db.execute(sql: "INSERT INTO reviewEvents(run,kind,session,instant) VALUES (?,?,?,?)",
                       arguments: [run, kind, session?.uuidString, Date().timeIntervalSince1970])
    }

    /// Completion is explicit. Reopening the last meeting for reference keeps its clock stopped.
    public func setReviewFinished(_ finished: Bool, in key: ReviewKey) async throws {
        try await Self.io {
            try disk.db.write { db in
                try db.execute(sql: "UPDATE runs SET reviewFinished=? WHERE id=? AND meeting=?",
                               arguments: [finished, key.runID.uuidString, key.meetingID.uuidString])
                guard db.changesCount == 1 else { throw MeetingAudioError.missingMeeting }
            }
        }
    }

    public func openTranscript(_ key: ReviewKey) async throws -> UUID {
        try await Self.io {
            try disk.db.write { db in
                let session = UUID()
                try Self.event(db, run: Self.checkedRun(key, db), kind: "opened", session: session)
                return session
            }
        }
    }

    public func closeTranscript(_ session: UUID) async throws {
        try await Self.io {
            try disk.db.write { db in
                try db.execute(sql: """
                    INSERT OR IGNORE INTO reviewEvents(run,kind,session,instant)
                    SELECT run,'closed',session,? FROM reviewEvents WHERE session=? AND kind='opened'
                    """, arguments: [Date().timeIntervalSince1970, session.uuidString])
            }
        }
    }

    public func play(_ key: ReviewKey, channel: Channel, range: Span, outputDeviceID: UInt32? = nil) async throws {
        try await Self.io {
            try disk.db.write { db in try Self.event(db, run: Self.checkedRun(key, db), kind: "played") }
        }
        try await play(key.meetingID, channel: channel, range: range, outputDeviceID: outputDeviceID)
    }

    public func play(_ turn: Turn, in key: ReviewKey, outputDeviceID: UInt32? = nil) async throws {
        let (channel, range) = try await Self.io {
            try disk.db.write { db -> (Channel, Span) in
                let run = try Self.checkedRun(key, db)
                let lines = try Self.readLines(key, db).transcript.lines
                guard let index = lines.firstIndex(where: { $0.id == turn.id }) else { throw MeetingAudioError.invalidRange }
                let line = lines[index]
                let channel = line.channel
                let start = line.span.startUS
                let previous = lines[..<index].filter { $0.channel == channel }.map(\.span.endUS).max() ?? 0
                let playbackStart = min(start, max(previous, start - min(turnLeadUS, 250_000)))
                guard let range = Span(playbackStart, line.span.endUS) else { throw MeetingAudioError.invalidRange }
                try Self.event(db, run: run, kind: "played")
                return (channel, range)
            }
        }
        try await play(key.meetingID, channel: channel, range: range, outputDeviceID: outputDeviceID)
    }
}

public struct ReviewChoice: Identifiable, Equatable, Sendable {
    public let run: AnalysisRun
    public let number: Int
    public let partial: Bool
    public let unfinished: Bool
    public var id: UUID { run.id }
}

extension MeetingStore {
    public func reviewChoices(including current: UUID? = nil) async throws -> [ReviewChoice] {
        try await Self.io {
            try disk.db.read { try Self.readReviewChoices($0, including: current) }
        }
    }

    public func observeReviewChoices(including current: UUID?,
                                     update: @escaping @Sendable ([ReviewChoice]) async -> Void) async throws {
        do {
            let observation = ValueObservation.tracking { try Self.readReviewChoices($0, including: current) }
            for try await choices in observation.values(in: disk.db) {
                try Task.checkCancellation()
                await update(choices)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw MeetingAudioError.unavailable }
    }

    /// This is the numbering on the meeting screen, including closed, reviewed meetings.
    static func numberedMeetings(_ db: Database) throws -> [(id: UUID, number: Int)] {
        try Row.fetchAll(db, sql: """
            SELECT n.meeting,n.number FROM meetingNumbers n JOIN meetings m ON m.id=n.meeting
            WHERE m.outcome!='recording' ORDER BY n.number DESC
            """).map { row in
                guard let id = UUID(uuidString: row["meeting"]) else { throw MeetingAudioError.unavailable }
                return (id, row["number"])
            }
    }

    private static func readReviewChoices(_ db: Database, including current: UUID?) throws -> [ReviewChoice] {
        let meetings = try numberedMeetings(db)
        let numbers = Dictionary(uniqueKeysWithValues: meetings.map { ($0.id, $0.number) })
        return try Row.fetchAll(db, sql: """
            SELECT r.*, m.outcome,
                   (m.outcome='partial' OR r.status!='complete' OR
                    (r.reviewFinished=0 AND EXISTS(SELECT 1 FROM turns t WHERE t.run=r.id))) AS unfinished
            FROM visibleRuns r JOIN meetings m ON r.meeting=m.id
            WHERE r.id=? OR unfinished OR r.meeting=?
            """, arguments: [current?.uuidString, meetings.first?.id.uuidString]).compactMap { row in
                let run = try Self.run(row, in: db)
                guard let number = numbers[run.key.meetingID] else { return nil }
                return ReviewChoice(run: run, number: number, partial: row["outcome"] as String == "partial",
                                    unfinished: row["unfinished"])
            }.sorted { $0.number > $1.number }
    }
}
