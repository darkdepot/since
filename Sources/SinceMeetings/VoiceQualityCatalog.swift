import Foundation
import GRDB
import WhisprCore

package struct ReferenceCall: Sendable {
    package let id: UUID
    package let number: Int
    package let durationUS: Int64
    package let edits: Int
    package let untransferred: Int
    package let visibleRun: UUID
    package let reference: VoiceReference
}

package struct QualityVersion: Sendable {
    package let meeting: UUID
    package let complete: Bool
    package let mode: String
    package let turns: [ScoredSpeech]
    package let trial: VoiceQualityTrial?
}

extension MeetingStore {
    package func referenceCalls(ownerMeetings: [ReferenceMeeting]? = nil) async throws -> [ReferenceCall] {
        try await Self.io {
            try disk.db.read { db in
                var restriction = ""
                var selectedIDs = Set<String>()
                if let ownerMeetings {
                    guard ownerMeetings.count == 3 else { throw MeetingAudioError.invalidRange }
                    let choices = try Self.numberedMeetings(db)
                    let ids = try ownerMeetings.map { try $0.resolve(in: choices).id.uuidString }
                    selectedIDs = Set(ids)
                    guard selectedIDs.count == 3 else { throw MeetingAudioError.invalidRange }
                    restriction = "WHERE v.meeting IN (?,?,?) AND v.meeting NOT IN (SELECT meeting FROM syntheticVoiceMeetings)"
                }
                let rows = try Row.fetchAll(db, sql: """
                    SELECT n.meeting,n.number,r.id,r.untransferred,\(ReviewMetrics.durationSQL) AS duration,
                           \(ReviewMetrics.editsSQL) AS edits
                    FROM voiceReferences v JOIN meetingNumbers n USING(meeting)
                    LEFT JOIN visibleRuns r USING(meeting) \(restriction) ORDER BY n.number
                    """, arguments: StatementArguments(selectedIDs.sorted()))
                if ownerMeetings != nil {
                    guard rows.count == 3, Set(rows.map { $0["meeting"] as String }) == selectedIDs else {
                        throw MeetingAudioError.invalidRange
                    }
                }
                return try rows.map { row in
                    let meeting: String = row["meeting"]
                    guard let id = UUID(uuidString: meeting), let run: String = row["id"],
                          let visible = UUID(uuidString: run) else { throw MeetingAudioError.missingMeeting }
                    return try ReferenceCall(id: id, number: row["number"], durationUS: row["duration"],
                                             edits: row["edits"], untransferred: row["untransferred"], visibleRun: visible,
                                             reference: Self.readReference(meeting, db))
                }
            }
        }
    }

    package func publicationLosses() async throws -> (meetings: Int, numbers: [Int]) {
        try await Self.io {
            try disk.db.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT n.number,r.untransferred FROM visibleRuns r JOIN meetingNumbers n USING(meeting)
                    ORDER BY n.number
                    """)
                return (rows.count, rows.compactMap { ($0["untransferred"] as Int) > 0 ? $0["number"] as Int : nil })
            }
        }
    }

    package func qualityVersion(_ id: UUID) async throws -> QualityVersion {
        try await Self.io {
            try disk.db.read { db in
                let key: StatementArguments = [id.uuidString]
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT meeting,kind,status,mode,reprocessingDurationUS FROM runs WHERE id=?
                    """, arguments: key), let meeting = UUID(uuidString: row["meeting"])
                else { throw MeetingAudioError.missingMeeting }
                let turns = try Row.fetchAll(db, sql: """
                    SELECT startUS,endUS,speaker,guessed FROM turns
                    WHERE run=? AND channel='remote' AND speaker IS NOT NULL
                    """, arguments: key).map {
                        ScoredSpeech(span: try Self.qualitySpan($0), voice: $0["speaker"], guessed: $0["guessed"])
                    }
                let complete = row["status"] as String == "complete"
                let trial = VoiceQualityTrial(completedAndValid: complete && row["kind"] as String == "trial",
                                              turns: turns, reprocessingDurationUS: row["reprocessingDurationUS"])
                return QualityVersion(meeting: meeting, complete: complete, mode: row["mode"], turns: turns, trial: trial)
            }
        }
    }

    /// Trial words stay local. Compare both directions, including absent rows.
    package func sameTrialWords(_ first: UUID, _ second: UUID) async throws -> Bool {
        if first == second { return true }
        return try await Self.io {
            try disk.db.read { db in
                let words = "SELECT channel,ordinal,startUS,endUS,text FROM words WHERE run=?"
                let difference = "EXISTS(\(words) EXCEPT \(words))"
                let a = first.uuidString, b = second.uuidString
                return try Bool.fetchOne(db, sql: "SELECT NOT (\(difference) OR \(difference))",
                                         arguments: [a, b, b, a]) == true
            }
        }
    }

    package func qualityActivity(_ run: UUID) async throws -> [Activity] {
        try await Self.io {
            try disk.db.read { db in
                try Row.fetchAll(db, sql: "SELECT startUS,endUS,speaker FROM activity WHERE run=?",
                                 arguments: [run.uuidString]).map {
                    Activity(group: $0["speaker"], span: try Self.qualitySpan($0))
                }
            }
        }
    }
}
