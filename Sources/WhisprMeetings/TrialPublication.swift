import Foundation
import GRDB
import WhisprCore

extension MeetingStore {
    package func key(forRunID id: UUID) async throws -> ReviewKey {
        try await Self.io {
            try disk.db.read { db in
                guard let meeting = try String.fetchOne(db, sql: "SELECT meeting FROM runs WHERE id=?", arguments: [id.uuidString]),
                      let meetingID = UUID(uuidString: meeting) else { throw MeetingAudioError.missingMeeting }
                return ReviewKey(meetingID: meetingID, runID: id)
            }
        }
    }

    /// Returns the persisted number of assignments without a destination, also on retry.
    @discardableResult
    public func publishTrial(_ key: ReviewKey, requireEcho: Bool = false) async throws -> Int {
        try await Self.io {
            try disk.db.write { db in
                let run = key.runID.uuidString, meeting = key.meetingID.uuidString
                guard let trial = try Row.fetchOne(db, sql: """
                    SELECT publication,untransferred,baseRun,echo FROM runs
                    WHERE id=? AND meeting=? AND kind='trial' AND status='complete'
                    """, arguments: [run, meeting]),
                      !requireEcho || (trial["echo"] as String?)?.isEmpty == false else { throw MeetingAudioError.unavailable }
                if (trial["publication"] as Int?) != nil { return trial["untransferred"] }

                guard let base: String = trial["baseRun"], let baseID = UUID(uuidString: base),
                      let visible = try Row.fetchOne(db, sql: """
                        SELECT publication,reviewFinished FROM visibleRuns WHERE id=? AND meeting=?
                        """, arguments: [base, meeting]) else { throw MeetingAudioError.unavailable }

                let lost = try Self.transferAssignments(db, from: baseID, to: key)
                let publication: Int = visible["publication"]
                let finished: Bool = visible["reviewFinished"]
                try db.execute(sql: "UPDATE runs SET publication=?,reviewFinished=?,untransferred=? WHERE id=?",
                               arguments: [publication + 1, finished, lost, run])
                return lost
            }
        }
    }

    // A third recording may supersede an unfinished rebuild. Compare against the
    // last completed publication and stop at its first subsequent join.
    static func transferAfterJoin(_ db: Database, key: ReviewKey) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT prior.id, min(j.offsetUS) AS boundary
            FROM runs current JOIN recordingJoins own ON own.run=current.id
            JOIN runs prior ON prior.meeting=current.meeting AND prior.status='complete'
                AND prior.publication < current.publication
            JOIN runs later ON later.meeting=current.meeting AND later.publication > prior.publication
            JOIN recordingJoins j ON j.run=later.id
            WHERE current.id=? GROUP BY prior.id ORDER BY prior.publication DESC LIMIT 1
            """, arguments: [key.runID.uuidString]), let base = UUID(uuidString: row["id"]) else { return }
        let lost = try transferAssignments(db, from: base, to: key, before: row["boundary"])
        try db.execute(sql: "UPDATE runs SET untransferred=? WHERE id=?", arguments: [lost, key.runID.uuidString])
    }

    private static func transferAssignments(_ db: Database, from baseID: UUID, to key: ReviewKey,
                                            before limit: Int64 = .max) throws -> Int {
        let base = baseID.uuidString, run = key.runID.uuidString
        // Later manual assignments shadow earlier ones for the same target.
        var groups: [Int: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT voice,person FROM assignments WHERE run=? AND voice IS NOT NULL ORDER BY id",
                                    arguments: [base]) {
            if let voice: Int = row["voice"] { groups[voice] = row["person"] as String }
        }
        let baseKey = ReviewKey(meetingID: key.meetingID, runID: baseID)
        let source = try Self.sourceTurns(baseKey, db)
        let target = try Self.sourceTurns(key, db)
        let transfer = AssignmentTransfer(from: source, to: target, groups: groups, before: limit)
        let insert = try db.makeStatement(sql: "INSERT INTO assignments(id,run,voice,turn,person,transferred) VALUES (\(Self.nextAssignment),?,?,?,?,1)")
        for (voice, person) in transfer.groups {
            try insert.execute(arguments: [run, voice, nil, person])
        }
        let sourceActiveVoices = Set(source.compactMap { turn -> Int? in
            guard case .remote(let voice) = turn.speaker else { return nil }
            return voice
        })
        let targetActiveVoices = Set(target.compactMap { turn -> Int? in
            guard case .remote(let voice) = turn.speaker else { return nil }
            return voice
        }).union(try Int.fetchAll(db, sql: "SELECT speaker FROM voiceGroups WHERE run=?", arguments: [run]))
        let cutVoices = Set(try Int.fetchAll(db, sql: """
            SELECT DISTINCT speaker FROM cut_turns WHERE run=? AND channel='remote' AND speaker IS NOT NULL
            UNION
            SELECT DISTINCT speaker FROM cut_activity WHERE run=?
            """, arguments: [run, run]))
        var nextFreeVoice = max(targetActiveVoices.max() ?? 0, cutVoices.max() ?? 0) + 1
        var cutVoiceMap: [Int: Int] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT vr.voice, vr.externalID FROM voiceRejections vr
            WHERE vr.run=? AND \(Self.activeVoiceRejectionSQL)
            ORDER BY vr.id
            """, arguments: [base]) {
            let voice: Int = row["voice"]
            let next: Int
            if let mapped = transfer.voiceMap[voice] {
                next = mapped
            } else if !sourceActiveVoices.contains(voice) && cutVoices.contains(voice) {
                if targetActiveVoices.contains(voice) {
                    if let mapped = cutVoiceMap[voice] {
                        next = mapped
                    } else {
                        let fresh = nextFreeVoice
                        nextFreeVoice += 1
                        cutVoiceMap[voice] = fresh
                        try db.execute(sql: """
                            UPDATE cut_turns SET speaker=? WHERE run=? AND channel='remote' AND speaker=?
                            """, arguments: [fresh, run, voice])
                        try db.execute(sql: """
                            UPDATE cut_activity SET speaker=? WHERE run=? AND speaker=?
                            """, arguments: [fresh, run, voice])
                        next = fresh
                    }
                } else {
                    next = voice
                }
            } else {
                continue
            }
            try db.execute(sql: """
                INSERT OR IGNORE INTO voiceRejections(id, run, voice, externalID, transferred)
                VALUES (\(Self.nextAssignment), ?, ?, ?, 1)
                """, arguments: [run, next, row["externalID"] as String])
        }
        let sourceWords = try Self.numberedWords(db, run: base, channel: "remote")
        let corrections = try Self.corrections(db, run: base, turns: source, lastRemote: sourceWords.last?.number)
        var lost = transfer.untransferred
        if !corrections.isEmpty {
            let targetWords = try Self.numberedWords(db, run: run, channel: "remote")
                .filter { $0.word.span.startUS < limit }
            if sourceWords.elementsEqual(targetWords, by: { $0.number == $1.number && $0.word.span == $1.word.span && $0.word.text == $1.word.text }) {
                var old = TranscriptLines.RemoteEdits(turns: source, remote: sourceWords)
                var new = TranscriptLines.RemoteEdits(turns: target, remote: targetWords)
                for (_, edit) in corrections {
                    let expected = old.apply(edit)
                    if new.apply(edit, matching: expected).isEmpty {
                        lost += 1
                    } else {
                        let selected = try edit.selectedWords.map { try JSONEncoder().encode($0) }
                        try db.execute(sql: """
                            INSERT INTO assignments(id,run,turn,lastWord,person,transferred,selectedWords) VALUES (\(Self.nextAssignment),?,?,?,?,1,?)
                            """, arguments: [run, "remote-\(edit.words.lowerBound)", edit.words.upperBound, edit.person, selected])
                    }
                }
            } else {
                lost += corrections.count
            }
        }
        return lost
    }
}
