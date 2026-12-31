import Foundation
import GRDB
import WhisprCore

package enum ReferenceMeeting: Sendable {
    case latest, number(Int), id(UUID)

    package init(label: String) throws {
        let lower = label.lowercased()
        if ["latest", "последняя", "последняя встреча"].contains(lower) { self = .latest }
        else if let number = Int(lower.hasPrefix("встреча ") ? String(lower.dropFirst(8)) : lower), number > 0 {
            self = .number(number)
        } else if let id = UUID(uuidString: label) { self = .id(id) }
        else { throw MeetingAudioError.invalidRange }
    }

    func resolve(in choices: [(id: UUID, number: Int)]) throws -> (id: UUID, number: Int) {
        let selected = switch self {
        case .latest: choices.first
        case .number(let n): choices.first { $0.number == n }
        case .id(let id): choices.first { $0.id == id }
        }
        guard let selected else { throw MeetingAudioError.missingMeeting }
        return selected
    }
}

extension MeetingDatabase {
    static let syntheticMeetingSchema = """
        CREATE TABLE syntheticVoiceMeetings(meeting TEXT PRIMARY KEY NOT NULL REFERENCES meetings(id));
        """

    static let referenceSchema = """
        \(syntheticMeetingSchema)
        CREATE TABLE voiceReferences(meeting TEXT PRIMARY KEY NOT NULL REFERENCES meetings(id));
        CREATE TABLE referenceWindows(meeting TEXT NOT NULL REFERENCES voiceReferences(meeting) ON DELETE CASCADE,
            startUS INTEGER NOT NULL, endUS INTEGER NOT NULL, CHECK(startUS>=0 AND endUS>startUS));
        CREATE INDEX referenceWindowMeeting ON referenceWindows(meeting);
        CREATE TABLE referencePeople(meeting TEXT NOT NULL REFERENCES voiceReferences(meeting) ON DELETE CASCADE,
            person TEXT NOT NULL, PRIMARY KEY(meeting,person));
        CREATE TABLE referenceTurns(meeting TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
            person TEXT NOT NULL, FOREIGN KEY(meeting,person) REFERENCES referencePeople(meeting,person) ON DELETE CASCADE);
        CREATE INDEX referenceTurnMeeting ON referenceTurns(meeting);
        """
}

extension MeetingStore {
    /// Resolve the screen label and freeze the assignments in the same transaction.
    package func pinReference(_ selector: ReferenceMeeting, reviewed: [Span], replace: Bool, synthetic: Bool = false,
                              script: [ReferenceSpeech]? = nil) async throws
        -> (number: Int, durationUS: Int64) {
        try await Self.io {
            try disk.db.write { db in
                let choices = try Self.numberedMeetings(db)
                let selected = try selector.resolve(in: choices)
                let meeting = selected.id.uuidString
                let runs = try Row.fetchAll(db, sql: "SELECT id,status FROM visibleRuns WHERE meeting=?", arguments: [meeting])
                guard runs.count == 1, let version = runs.first else { throw MeetingAudioError.invalidRange }
                guard version["status"] as String == "complete" else { throw MeetingAudioError.referenceRequiresCompletedRun }
                guard let duration = try Int64.fetchOne(db, sql: """
                        SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n WHERE n.meeting=?
                        """, arguments: [meeting]),
                      !reviewed.isEmpty, reviewed.allSatisfy({ $0.endUS <= duration })
                else { throw MeetingAudioError.invalidRange }
                let run: String = version["id"]
                if replace {
                    try db.execute(sql: "DELETE FROM voiceReferences WHERE meeting=?", arguments: [meeting])
                }
                try db.execute(sql: "INSERT INTO voiceReferences VALUES (?)", arguments: [meeting])
                if synthetic || script != nil {
                    try db.execute(sql: "INSERT OR IGNORE INTO syntheticVoiceMeetings VALUES (?)", arguments: [meeting])
                }
                let window = try db.makeStatement(sql: "INSERT INTO referenceWindows VALUES (?,?,?)")
                for span in reviewed {
                    try window.execute(arguments: [meeting, span.startUS, span.endUS])
                }
                if let script {
                    try Self.writeScriptReference(db, meeting: meeting, run: run, script: script)
                    return (selected.number, duration)
                }
                guard let runID = UUID(uuidString: run) else { throw MeetingAudioError.invalidRange }
                let key = ReviewKey(meetingID: selected.id, runID: runID)
                try Self.writeEditedReference(db, key: key, reviewed: reviewed)
                return (selected.number, duration)
            }
        }
    }

    private static func writeEditedReference(_ db: Database, key: ReviewKey, reviewed: [Span]) throws {
        let meeting = key.meetingID.uuidString, run = key.runID.uuidString
        let turns = try sourceTurns(key, db).filter { $0.channel == .remote }
        var groups: [Int: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT voice,person FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id",
                                    arguments: [run]) {
            groups[row["voice"]] = row["person"]
        }
        let words = try numberedWords(db, run: run, channel: "remote")
        let corrections = try corrections(db, run: run, turns: turns, lastRemote: words.last?.number)
        var edits = TranscriptLines.RemoteEdits(turns: turns, remote: words)
        var overrides: [Int: String] = [:]
        for (_, correction) in corrections {
            for number in edits.apply(correction) { overrides[number] = correction.person }
        }

        let insertPerson = try db.makeStatement(sql: "INSERT OR IGNORE INTO referencePeople VALUES (?,?)")
        let insertTurn = try db.makeStatement(sql: "INSERT INTO referenceTurns VALUES (?,?,?,?)")
        var missing = 0
        func record(_ span: Span, _ person: String?) throws {
            if let person { try insertPerson.execute(arguments: [meeting, person]) }
            guard reviewed.contains(where: { span.intersecting($0) != nil }) else { return }
            guard let person else { missing += 1; return }
            try insertTurn.execute(arguments: [meeting, span.startUS, span.endUS, person])
        }
        var silentGroups = groups
        var cursor = 0
        let ordered = turns.sorted { (remoteOrdinal($0.id) ?? -1) < (remoteOrdinal($1.id) ?? -1) }
        for (index, turn) in ordered.enumerated() {
            var fallback: String?
            if case .remote(let voice) = turn.speaker {
                silentGroups.removeValue(forKey: voice)
                fallback = groups[voice] ?? "voice:\(voice)"
            }
            let start = cursor
            let next = ordered.indices.contains(index + 1) ? remoteOrdinal(ordered[index + 1].id) : nil
            while cursor < words.count && words[cursor].number < (next ?? Int.max) { cursor += 1 }
            let slice = words[start..<cursor]
            let first = slice.first.flatMap { overrides[$0.number] } ?? fallback
            if slice.allSatisfy({ (overrides[$0.number] ?? fallback) == first }) {
                try record(turn.span, first)
            } else {
                for (number, word) in slice {
                    try record(word.span, overrides[number] ?? fallback)
                }
            }
        }
        if missing > 0 { throw MeetingAudioError.missingReferenceAuthors(count: missing) }
        for person in silentGroups.values { try insertPerson.execute(arguments: [meeting, person]) }
    }

    private static func writeScriptReference(_ db: Database, meeting: String, run: String,
                                             script: [ReferenceSpeech]) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT startUS,endUS FROM turns WHERE run=? AND channel='remote'",
                                    arguments: [run])
        let labels = ReferenceSpeech.labeling(try rows.map(qualitySpan), from: script)
        let insertPerson = try db.makeStatement(sql: "INSERT INTO referencePeople VALUES (?,?)")
        for person in Set(script.map(\.person)) {
            try insertPerson.execute(arguments: [meeting, person])
        }
        let insertTurn = try db.makeStatement(sql: "INSERT INTO referenceTurns VALUES (?,?,?,?)")
        for label in labels {
            try insertTurn.execute(arguments: [meeting, label.span.startUS, label.span.endUS, label.person])
        }
    }

    static func qualitySpan(_ row: Row) throws -> Span {
        guard let span = Span(row["startUS"], row["endUS"]) else { throw MeetingAudioError.invalidRange }
        return span
    }

    static func readReference(_ meeting: String, _ db: Database) throws -> VoiceReference {
        let key: StatementArguments = [meeting]
        let windows = try Row.fetchAll(db, sql: "SELECT * FROM referenceWindows WHERE meeting=?", arguments: key)
        guard !windows.isEmpty else { throw MeetingAudioError.missingMeeting }
        let people = try String.fetchAll(db, sql: "SELECT person FROM referencePeople WHERE meeting=?", arguments: key)
        let turns = try Row.fetchAll(db, sql: "SELECT * FROM referenceTurns WHERE meeting=? ORDER BY startUS,endUS,person",
                                     arguments: key).map { ReferenceSpeech(span: try qualitySpan($0), person: $0["person"]) }
        return try VoiceReference(people: Set(people), turns: turns, reviewed: windows.map(qualitySpan))
    }
}
