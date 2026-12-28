import Foundation
import GRDB
import WhisprCore

extension MeetingStore {
    /// The standalone probe has no Meet transaction.
    package func splitAnalysis(_ meeting: UUID, at cut: Int64, into target: UUID = UUID()) async throws
        -> (meetingID: UUID, people: [String: String]) {
        let operation = UUID()
        let split = try await splitRecording(meeting, at: cut, into: target, operation: operation)
        try await finishSplit(operation, meetCommitted: true)
        return (target, split.people)
    }

    static func validateSplit(_ db: Database, _ meeting: UUID, at cut: Int64, trimming: Bool = false) throws -> Int64 {
        let source = meeting.uuidString
        guard let duration = try Int64.fetchOne(db, sql: """
            SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n
            JOIN meetings m ON m.id=n.meeting JOIN visibleRuns r ON r.meeting=n.meeting
            WHERE n.meeting=? AND m.outcome!='recording' AND r.status='complete'
            AND NOT EXISTS (SELECT 1 FROM runs WHERE meeting=n.meeting AND status IN ('running','queued'))
            AND NOT EXISTS (SELECT 1 FROM voiceReferences WHERE meeting=n.meeting)
            AND NOT EXISTS (SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=n.meeting)
            """, arguments: [source]), cut > 0, cut < duration else { throw MeetingAudioError.invalidRange }
        if trimming { return duration }
        guard try Int.fetchOne(db, sql: """
            SELECT count(DISTINCT w.startUS < ?) FROM words w JOIN visibleRuns r ON r.id=w.run
            WHERE r.meeting=? AND w.channel IN ('remote', CASE WHEN coalesce(r.echo,'')='' THEN 'mic' ELSE 'micClean' END)
            """, arguments: [cut, source]) == 2 else { throw MeetingAudioError.splitWithoutSpeech }

        return duration
    }

    static func splitAnalysis(_ db: Database, source: String, dest: String, cut: Int64,
                              duration: Int64, trim: TrimEdge?) throws -> (people: [String: String], runs: [String: String]) {
        try Self.splitTracks(db, source, dest, cut, duration)
        let people: [String: String]
        if trim != nil {
            let ids = try String.fetchAll(db, sql: "SELECT id FROM people WHERE meeting=?", arguments: [source])
            people = Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) })
        } else {
            people = try Self.splitPeople(db, source, dest)
        }
        let runs = try Row.fetchAll(db, sql: "SELECT * FROM runs WHERE meeting=? ORDER BY rowid", arguments: [source])
        var copies: [String: String] = [:]
        for row in runs {
            let run: String = row["id"], copy = UUID().uuidString
            let base = try (row["baseRun"] as String?).map { id in
                guard let mapped = copies[id] else { throw MeetingAudioError.invalidRange }
                return mapped
            }
            try db.execute(sql: """
                INSERT INTO runs(id,meeting,stoppedAt,nextStep,status,reviewFinished,kind,mode,publication,
                                 baseRun,reprocessingDurationUS,untransferred,echo,rawMicSaved)
                SELECT ?,?,stoppedAt,nextStep,status,reviewFinished,kind,mode,publication,?,
                       reprocessingDurationUS,untransferred,echo,rawMicSaved FROM runs WHERE id=?
                """, arguments: [copy, dest, base, run])
            copies[run] = copy
            try Self.splitRun(db, run, copy, cut, echo: row["echo"], people: people, trim: trim, target: dest)
        }
        return (people, copies)
    }

    private static func splitTracks(_ db: Database, _ source: String, _ dest: String, _ cut: Int64, _ end: Int64) throws {
        try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved')", arguments: [dest])
        // The original end, including an unknown tail or an interrupted Stop, belongs to the suffix.
        try db.execute(sql: """
            INSERT INTO tracks(meeting,channel,confirmed,closed,unknownTail,finished,stopConfirmed,stopped,notified)
            SELECT :dest,channel,max(0,confirmed-:cut),closed,unknownTail,1,
                   max(0,stopConfirmed-:cut),max(0,stopped-:cut),max(0,notified-:cut)
            FROM tracks WHERE meeting=:source AND finished=1
            """, arguments: ["dest": dest, "cut": cut, "source": source])
        guard db.changesCount == 2 else { throw MeetingAudioError.invalidRange }
        // A shorter clean track ends with the same known edge as at Stop.
        try db.execute(sql: """
            INSERT INTO gaps(meeting,channel,startUS,endUS,kind)
            SELECT meeting,channel,confirmed,:end,'stopEdge' FROM tracks t
            WHERE meeting=:source AND closed=1 AND unknownTail=0 AND stopped IS NULL AND confirmed<:end
              AND NOT EXISTS (SELECT 1 FROM gaps g WHERE g.meeting=t.meeting AND g.channel=t.channel AND g.endUS>t.confirmed)
            """, arguments: ["source": source, "end": end])
        try db.execute(sql: """
            UPDATE tracks SET confirmed=min(confirmed,:cut),
                closed=CASE WHEN confirmed>=:cut THEN 1 ELSE closed END,
                unknownTail=unknownTail AND confirmed<:cut,
                stopConfirmed=CASE WHEN stopped<:cut THEN min(stopConfirmed,:cut) END,
                stopped=CASE WHEN stopped<:cut THEN stopped END,
                notified=CASE WHEN stopped<:cut THEN min(notified,:cut) END
            WHERE meeting=:source
            """, arguments: ["source": source, "cut": cut])
        try db.execute(sql: """
            INSERT INTO gaps(meeting,channel,startUS,endUS,kind,reason,unreadablePart)
            SELECT :dest,channel,max(0,startUS-:cut),endUS-:cut,kind,reason,unreadablePart
            FROM gaps WHERE meeting=:source AND endUS>:cut
            """, arguments: ["dest": dest, "source": source, "cut": cut])
        try db.execute(sql: "DELETE FROM gaps WHERE meeting=? AND startUS>=?", arguments: [source, cut])
        try db.execute(sql: "UPDATE gaps SET endUS=? WHERE meeting=? AND endUS>?", arguments: [cut, source, cut])
        try db.execute(sql: """
            UPDATE meetings SET outcome=CASE WHEN EXISTS (
                SELECT 1 FROM gaps WHERE meeting=meetings.id AND kind='loss'
            ) OR EXISTS (
                SELECT 1 FROM tracks WHERE meeting=meetings.id AND (closed=0 OR unknownTail=1 OR stopped IS NOT NULL)
            ) THEN 'partial' ELSE 'saved' END WHERE id IN (?,?)
            """, arguments: [source, dest])
        // A device remains in force until the next event for its role.
        try db.execute(sql: """
            INSERT INTO meetingDevices(meeting,role,startUS,name,connection,latencyUS)
            SELECT :dest,d.role,max(0,d.startUS-:cut),d.name,d.connection,d.latencyUS
            FROM meetingDevices d WHERE d.meeting=:source AND (d.startUS>:cut OR d.rowid=(
                SELECT rowid FROM meetingDevices WHERE meeting=:source AND role=d.role AND startUS<=:cut
                ORDER BY startUS DESC,rowid DESC LIMIT 1))
            """, arguments: ["dest": dest, "source": source, "cut": cut])
        try db.execute(sql: "DELETE FROM meetingDevices WHERE meeting=? AND startUS>=?", arguments: [source, cut])
    }

    private static func splitRun(_ db: Database, _ run: String, _ copy: String, _ cut: Int64,
                                 echo: String?, people: [String: String], trim: TrimEdge?, target: String) throws {
        let args: StatementArguments = ["run": run, "copy": copy, "cut": cut]
        try db.execute(sql: "INSERT INTO voiceGroups SELECT ?,speaker FROM voiceGroups WHERE run=?", arguments: [copy, run])
        try db.execute(sql: "INSERT INTO voiceNames SELECT ?,voice,externalID FROM voiceNames WHERE run=?", arguments: [copy, run])
        try db.execute(sql: """
            INSERT INTO activity SELECT :copy,speaker,max(0,startUS-:cut),endUS-:cut
            FROM activity WHERE run=:run AND endUS>:cut
            """, arguments: args)
        try db.execute(sql: "DELETE FROM activity WHERE run=? AND startUS>=?", arguments: [run, cut])
        try db.execute(sql: "UPDATE activity SET endUS=? WHERE run=? AND endUS>?", arguments: [cut, run, cut])
        try db.execute(sql: """
            INSERT INTO echoParts SELECT :copy,max(0,startUS-:cut),leadUS,measured FROM echoParts
            WHERE run=:run AND (startUS>:cut OR startUS=(SELECT max(startUS) FROM echoParts WHERE run=:run AND startUS<=:cut))
            """, arguments: args)
        try db.execute(sql: "DELETE FROM echoParts WHERE run=? AND startUS>=?", arguments: [run, cut])
        // Fingerprints are never copied across meetings; erase them so the background pass recomputes.
        try db.execute(sql: "DELETE FROM voiceFingerprints WHERE run=?", arguments: [run])

        let mic = echo?.isEmpty == false ? "micClean" : "mic"
        let remote = try numberedWords(db, run: run, channel: "remote")
        let boundary = remote.prefix { $0.word.span.startUS < cut }.count
        let history = try splitHistory(db, run, remote)
        // Independent projection of every word, including both microphone checkpoints.
        let expected = try Row.fetchAll(db, sql: """
            SELECT CASE WHEN startUS<:cut THEN :run ELSE :copy END AS run, channel,
                   row_number() OVER (PARTITION BY channel,startUS<:cut ORDER BY ordinal)-1 AS ordinal, text,
                   CASE WHEN startUS<:cut THEN startUS ELSE startUS-:cut END AS startUS,
                   CASE WHEN startUS<:cut THEN min(endUS,:cut) ELSE endUS-:cut END AS endUS
            FROM words w WHERE w.run=:run ORDER BY w.channel,w.ordinal
            """, arguments: args)
        try splitTurns(db, run, copy, cut, channel: .mic, words: numberedWords(db, run: run, channel: mic))
        try splitTurns(db, run, copy, cut, channel: .remote, words: remote)
        try db.execute(sql: """
            INSERT INTO words SELECT :copy,channel,ordinal-min(ordinal) OVER (PARTITION BY channel),
                text,startUS-:cut,endUS-:cut FROM words WHERE run=:run AND startUS>=:cut
            """, arguments: args)
        try db.execute(sql: "DELETE FROM words WHERE run=? AND startUS>=?", arguments: [run, cut])
        try db.execute(sql: "UPDATE words SET endUS=? WHERE run=? AND endUS>?", arguments: [cut, run, cut])
        try splitAssignments(db, run, copy, history, boundary, people, trim, target)
        let saved = try Row.fetchAll(db, sql: """
            SELECT run,channel,ordinal,text,startUS,endUS FROM words WHERE run IN (?,?) ORDER BY channel,run=?,ordinal
            """, arguments: [run, copy, copy])
        guard saved == expected else { throw MeetingAudioError.invalidAssignment }
    }

    // Slice the original speaker decisions. Re-attribution from clipped activity can change the first speaker.
    private static func splitTurns(_ db: Database, _ run: String, _ copy: String, _ cut: Int64,
                                   channel: Channel, words: [TranscriptLines.NumberedWord]) throws {
        let ch = channel.rawValue
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM turns WHERE run=? AND channel=? ORDER BY CAST(substr(id,?) AS INTEGER)
            """, arguments: [run, ch, ch.count + 2])
        if rows.isEmpty { return } // A failed trial may only have word checkpoints.
        let starts = try rows.map { row -> Int in
            let id: String = row["id"]
            guard id.hasPrefix(ch + "-"), let n = Int(id.dropFirst(ch.count + 1)), words.indices.contains(n)
            else { throw MeetingAudioError.invalidAssignment }
            return n
        } + [words.count]
        guard channel == .mic || starts.first == 0 else { throw MeetingAudioError.invalidAssignment }
        let boundary = words.prefix { $0.word.span.startUS < cut }.count
        try db.execute(sql: "DELETE FROM turns WHERE run=? AND channel=?", arguments: [run, ch])
        let insert = try db.makeStatement(sql: """
            INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap,guessed) VALUES (?,?,?,?,?,?,?,?,?)
            """)
        for (i, row) in rows.enumerated() {
            for (target, range, offset) in [(run, 0..<boundary, Int64(0)), (copy, boundary..<words.count, cut)] {
                let slice = words[(starts[i]..<starts[i + 1]).clamped(to: range)]
                guard let first = slice.first, let end = slice.map({ $0.word.span.endUS }).max() else { continue }
                let id = "\(ch)-\(first.number - range.lowerBound)"
                let text = slice.map(\.word.text).joined(separator: " ")
                try insert.execute(arguments: [target, id, ch, first.word.span.startUS - offset,
                    target == run ? min(cut, end) : end - offset, row["speaker"] as Int?, text,
                    row["overlap"] as Bool, row["guessed"] as Bool?])
            }
        }
    }
}

extension MeetingStore {
    private static func splitPeople(_ db: Database, _ source: String, _ dest: String) throws -> [String: String] {
        var people: [String: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,name,externalID FROM people WHERE meeting=? ORDER BY rowid",
                                    arguments: [source]) {
            let id = UUID().uuidString
            people[row["id"]] = id
            try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?)",
                           arguments: [id, dest, row["name"] as String, row["externalID"] as String?])
            guard try Int.fetchOne(db, sql: """
                SELECT 1 FROM people WHERE id=? AND meeting=? AND name=? AND externalID IS ?
                """, arguments: [id, dest, row["name"] as String, row["externalID"] as String?]) == 1
            else { throw MeetingAudioError.invalidAssignment }
        }
        return people
    }

    struct Assignment: Equatable {
        let id: Int64
        let voice: Int?
        let words: [Int]
        let person: String
        let transferred: Bool
    }

    typealias History = (edits: [Assignment], authors: [TranscriptLines.Author], groups: [Int])

    static func splitHistory(_ db: Database, _ run: String, _ remote: [TranscriptLines.NumberedWord]) throws -> History {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM runs WHERE id=?", arguments: [run]) else {
            throw MeetingAudioError.missingMeeting
        }
        let key = try Self.run(row, in: db).key
        let turns = try sourceTurns(key, db)
        var replay = TranscriptLines.RemoteEdits(turns: turns, remote: remote)
        var selections: [Int64: [Int]] = [:]
        do {
            for (id, edit) in try corrections(db, run: run, turns: turns, lastRemote: remote.last?.number) {
                let selected = replay.apply(edit)
                guard edit.words.upperBound < remote.count, !selected.isEmpty,
                      selected.allSatisfy(edit.words.contains) else { throw MeetingAudioError.invalidAssignment }
                selections[id] = selected
            }
        } catch is DecodingError { throw MeetingAudioError.invalidAssignment }
        let groups = try Int.fetchAll(db, sql: "SELECT speaker FROM voiceGroups WHERE run=? ORDER BY speaker", arguments: [run])
        let edits = try Row.fetchAll(db, sql: "SELECT * FROM assignments WHERE run=? ORDER BY id", arguments: [run]).map { row in
            let voice: Int? = row["voice"], id: Int64 = row["id"]
            if let voice, !groups.contains(voice) { throw MeetingAudioError.invalidAssignment }
            return Assignment(id: id, voice: voice, words: selections[id] ?? [], person: row["person"], transferred: row["transferred"])
        }
        return (edits, replay.authors, groups)
    }

    private static func splitAssignments(_ db: Database, _ run: String, _ copy: String, _ history: History,
                                         _ boundary: Int, _ people: [String: String], _ trim: TrimEdge?, _ target: String) throws {
        var left: [Assignment] = [], right: [Assignment] = []
        var copiedSelections: [(Int64, Int64)] = []
        // Interleave copied rejections with copied assignments by original ID so undo order matches on both halves.
        let rejections = trim == nil ? try Row.fetchAll(db, sql: """
            SELECT id, voice, externalID, transferred FROM voiceRejections WHERE run=? ORDER BY id
            """, arguments: [run]) : []
        var nextRejection = 0
        func copyRejections(before editID: Int64?) throws {
            while nextRejection < rejections.count {
                let row = rejections[nextRejection]
                let id: Int64 = row["id"]
                if let editID, id >= editID { break }
                try db.execute(sql: """
                    INSERT INTO voiceRejections(id, run, voice, externalID, transferred)
                    VALUES (\(Self.nextAssignment), ?, ?, ?, ?)
                    """, arguments: [copy, row["voice"] as Int, row["externalID"] as String, row["transferred"] as Bool])
                nextRejection += 1
            }
        }
        for edit in history.edits {
            try copyRejections(before: edit.id)
            guard let person = people[edit.person] else { throw MeetingAudioError.invalidAssignment }
            let before = edit.words.filter { $0 < boundary }
            let after = edit.words.filter { $0 >= boundary }.map { $0 - boundary }
            if edit.voice != nil || !before.isEmpty {
                left.append(Assignment(id: edit.id, voice: edit.voice, words: before, person: edit.person, transferred: edit.transferred))
                if let first = before.first, let last = before.last {
                    try db.execute(sql: "UPDATE assignments SET turn=?,lastWord=?,selectedWords=? WHERE id=?",
                                   arguments: ["remote-\(first)", last, try JSONEncoder().encode(before), edit.id])
                }
            } else {
                try db.execute(sql: "DELETE FROM assignments WHERE id=?", arguments: [edit.id])
            }
            if edit.voice != nil || !after.isEmpty {
                let turn = after.first.map { "remote-\($0)" }
                let selected = after.isEmpty ? nil : try JSONEncoder().encode(after)
                try db.execute(sql: """
                    INSERT INTO assignments(id,run,voice,turn,lastWord,selectedWords,person,transferred)
                    VALUES (\(Self.nextAssignment),?,?,?,?,?,?,?)
                    """, arguments: [copy, edit.voice, turn, after.last, selected, person, edit.transferred])
                let id = db.lastInsertedRowID
                right.append(Assignment(id: id, voice: edit.voice, words: after, person: person, transferred: edit.transferred))
                if trim != nil {
                    if edit.voice == nil { copiedSelections.append((id, edit.id)) }
                    continue
                }
                try db.execute(sql: """
                    UPDATE people SET linkedAtAssignment=? WHERE id=? AND linkedAtAssignment IS NULL
                    AND (SELECT linkedAtAssignment FROM people WHERE id=?) <= ?
                    """, arguments: [id, person, edit.person, edit.id])
            }
        }
        try copyRejections(before: nil)
        // Check persisted history, including edits hidden by later overrides, before committing either side.
        for (target, expected, authors) in [(run, left, history.authors.prefix(boundary)),
                                             (copy, right, history.authors.dropFirst(boundary))] {
            let words = try numberedWords(db, run: target, channel: "remote")
            let actual = try splitHistory(db, target, words)
            let mapped = try authors.map { author -> TranscriptLines.Author in
                guard target == copy, case .person(let id) = author else { return author }
                guard let person = people[id] else { throw MeetingAudioError.invalidAssignment }
                return .person(person)
            }
            guard actual.edits == expected, actual.authors == mapped, actual.groups == history.groups
            else { throw MeetingAudioError.invalidAssignment }
        }
        guard let trim else { return }
        // Keep the original undo ID for both halves of a selection.
        if trim == .before {
            try db.execute(sql: """
                INSERT INTO cut_assignments SELECT ?,* FROM assignments WHERE run=? AND turn IS NOT NULL
                """, arguments: [target, run])
            try db.execute(sql: "DELETE FROM assignments WHERE run=? AND turn IS NOT NULL", arguments: [run])
        }
        for (id, original) in copiedSelections {
            if trim == .before {
                try db.execute(sql: "UPDATE assignments SET id=?,run=? WHERE run=? AND id=?",
                               arguments: [original, run, copy, id])
            } else {
                try db.execute(sql: """
                    INSERT INTO cut_assignments(piece,id,run,turn,lastWord,person,transferred,selectedWords)
                    SELECT ?,?,?,turn,lastWord,person,transferred,selectedWords FROM assignments WHERE run=? AND id=?
                    """, arguments: [target, original, run, copy, id])
            }
            guard db.changesCount == 1 else { throw MeetingAudioError.invalidAssignment }
        }
    }
}
