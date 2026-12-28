import Foundation
import GRDB
import WhisprCore

extension MeetingStore {
    public func restorePiece(_ piece: UUID, to meeting: UUID, operation: UUID,
                             now: Date = Date()) async throws -> PendingSplit {
        await closePlayback(for: meeting)
        return try await Self.io {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try? disk.retryDoneSplitCleanup()
            let stage = disk.staging(meeting, operation)
            let plan = try disk.db.write { db in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [meeting.uuidString, piece.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let recording = try disk.snapshot(meeting, in: db)
                let slices = try MeetingDatabase.restoreOrder(db, meeting, piece, now)
                let files = try disk.restoreAudio(db, recording, piece, slices)
                let names = files.map { "stage-\(operation.uuidString)/\($0.channel.rawValue)/\($0.name)" }
                try db.execute(sql: """
                    INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind)
                    VALUES (?,?,?,0,?,?,'prepared','restore')
                    """, arguments: [operation.uuidString, meeting.uuidString, piece.uuidString, recording.outcome.rawValue,
                                     try JSONEncoder().encode(names)])
                return (slices, files)
            }
            try disk.probe(.mic, .splitPrepared)
            do {
                for ch in [Channel.mic, .remote] {
                    let directory = stage.appending(path: ch.rawValue)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    for file in plan.1 where file.channel == ch {
                        try PartFile.link(file.original, channel: ch, to: directory.appending(path: file.name))
                    }
                    try PartFile.syncDirectory(directory)
                }
                try PartFile.syncDirectory(stage)
                try PartFile.syncDirectory(disk.folder(meeting))
                try disk.probe(.mic, .splitStaged)
                return try disk.db.write { db in
                    try MeetingDatabase.saveSplitRows(db, meeting)
                    try Self.restoreRows(db, meeting, piece, plan.0, plan.1)
                    try db.execute(sql: "UPDATE splitJournal SET state='pending-meet',people=? WHERE id=?",
                                   arguments: [try JSONEncoder().encode([String: String]()), operation.uuidString])
                    return PendingSplit(kind: .restore, operation: operation, source: meeting, meetingID: piece,
                                        cutUS: 0, people: [:], meetRejected: false)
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
}

extension MeetingDatabase {
    /// Each side is already sliced at every missing interval. Interleave them in source order.
    struct RestoreSlice {
        let fromPiece: Bool
        let source: Range<Int64>
        let time: Range<Int64>
        let frames: Range<Int64>
        let shift: Int64
        let frameShift: Int64
        var prefix: String { fromPiece ? "cut_" : "original_" }
        var filter: String { fromPiece ? "piece=:piece" : ":piece IS NOT NULL" }
    }

    static func restoreOrder(_ db: Database, _ meeting: UUID, _ piece: UUID, _ now: Date) throws -> [RestoreSlice] {
        guard try Int.fetchOne(db, sql: """
            SELECT 1 FROM cutPieces p JOIN visibleRuns r ON r.meeting=p.meeting
            WHERE p.id=? AND p.meeting=? AND p.expiresAt>? AND r.status='complete'
            AND NOT EXISTS (SELECT 1 FROM runs WHERE meeting=p.meeting AND status IN ('running','queued'))
            """, arguments: [piece.uuidString, meeting.uuidString, now.timeIntervalSince1970]) != nil
        else { throw MeetingAudioError.invalidRange }
        let active = try ranges(db, meeting), hidden = try ranges(db, meeting, piece: piece)
        guard !active.isEmpty, !hidden.isEmpty else { throw MeetingAudioError.invalidRange }
        var time: Int64 = 0, frame: Int64 = 0
        var times: [Int64] = [0, 0], frames: [Int64] = [0, 0]
        let order = active.map { ($0, 0) } + hidden.map { ($0, 1) }
        return order.sorted { $0.0.startUS < $1.0.startUS }.map { range, side in
            let length = range.span.durationUS
            let start = times[side], first = frames[side]
            times[side] += length
            frames[side] += range.frames
            defer { time += length; frame += range.frames }
            return RestoreSlice(fromPiece: side == 1, source: range.startUS..<range.endUS,
                                time: start..<times[side], frames: first..<frames[side],
                                shift: time - start, frameShift: frame - first)
        }
    }

    struct RestoredPart {
        let channel: Channel
        let original: AudioPart
        let number: Int
        let startUS: Int64
        var name: String { PartFile.name(channel, number, startUS) }
    }

    /// `hidden` locates the piece side's WAV files: a cut piece by default, a whole meeting for a merge.
    func restoreAudio(_ db: Database, _ recording: StoredRecording, _ piece: UUID,
                      _ slices: [RestoreSlice], hidden: URL? = nil) throws -> [RestoredPart] {
        var files: [RestoredPart] = []
        for track in recording.tracks {
            let ch = track.channel
            let folder = (hidden ?? pieceFolder(recording.id, piece)).appending(path: ch.rawValue)
            let hidden = try Row.fetchAll(db, sql: "SELECT * FROM cut_parts WHERE piece=? AND channel=? ORDER BY number",
                                          arguments: [piece.uuidString, ch.rawValue]).map { row in
                let number: Int = row["number"], start: Int64 = row["startUS"]
                return AudioPart(number: number, startUS: start, sampleCount: row["samples"],
                                 file: folder.appending(path: PartFile.name(ch, number, start)), sha256: row["sha256"])
            }
            var number = 0
            for slice in slices {
                let table = slice.fromPiece ? "cut_gaps" : "gaps"
                let owner = slice.fromPiece ? "piece" : "meeting"
                let key = slice.fromPiece ? piece : recording.id
                var missing = try Int64.fetchAll(db, sql: """
                    SELECT startUS FROM \(table) WHERE \(owner)=? AND channel=? AND unreadablePart IS NOT NULL
                    AND startUS>=? AND startUS<? ORDER BY startUS DESC
                    """, arguments: [key.uuidString, ch.rawValue, slice.time.lowerBound, slice.time.upperBound])
                for part in slice.fromPiece ? hidden : track.parts {
                    let frame = try PCMClock.frame(part.startUS)
                    guard slice.frames.contains(frame) else { continue }
                    while let start = missing.last, start < part.startUS { number += 1; missing.removeLast() }
                    files.append(RestoredPart(channel: ch, original: part, number: number,
                                              startUS: PCMClock.time(frame + slice.frameShift)))
                    number += 1
                }
                number += missing.count
            }
            guard files.filter({ $0.channel == ch }).count == hidden.count + track.parts.count else {
                throw MeetingAudioError.invalidWAV
            }
        }
        return files
    }
}

extension MeetingStore {
    static func restoreRows(_ db: Database, _ meeting: UUID, _ piece: UUID,
                                    _ slices: [MeetingDatabase.RestoreSlice],
                                    _ files: [MeetingDatabase.RestoredPart]) throws {
        let id = meeting.uuidString, key = piece.uuidString
        let runs = try Row.fetchAll(db, sql: "SELECT id,echo FROM runs WHERE meeting=?", arguments: [id])
        for run in runs {
            try restoreRun(db, run, key, slices)
        }
        for table in ["parts", "gaps", "meetingDevices"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE meeting=?", arguments: [id])
        }
        let insert = try db.makeStatement(sql: "INSERT INTO parts VALUES (?,?,?,?,?,?)")
        for file in files {
            try insert.execute(arguments: [id, file.channel.rawValue, file.number, file.startUS,
                                           file.original.sampleCount, file.original.sha256])
        }
        for slice in slices {
            let args: StatementArguments = ["id": id, "piece": key, "shift": slice.shift,
                                            "lo": slice.time.lowerBound, "hi": slice.time.upperBound]
            try db.execute(sql: """
                INSERT INTO gaps SELECT :id,channel,startUS+:shift,endUS+:shift,kind,reason,unreadablePart
                FROM \(slice.prefix)gaps WHERE \(slice.filter) AND startUS>=:lo AND startUS<:hi
                """, arguments: args)
            try db.execute(sql: """
                INSERT INTO meetingDevices SELECT :id,role,startUS+:shift,name,connection,latencyUS
                FROM \(slice.prefix)meetingDevices WHERE \(slice.filter) AND startUS>=:lo AND startUS<:hi
                AND (role='output' OR startUS+:shift=0) ORDER BY rowid
                """, arguments: args)
        }
        try db.execute(sql: """
            UPDATE gaps AS g SET unreadablePart=(
                SELECT count(*) FROM parts WHERE meeting=g.meeting AND channel=g.channel AND startUS<g.startUS
            ) + (SELECT count(*) FROM gaps WHERE meeting=g.meeting AND channel=g.channel
                 AND unreadablePart IS NOT NULL AND startUS<g.startUS)
            WHERE meeting=? AND unreadablePart IS NOT NULL
            """, arguments: [id])
        if let last = slices.last {
            try db.execute(sql: """
                UPDATE tracks AS t SET (confirmed,closed,unknownTail,stopConfirmed,stopped,notified)=(
                    SELECT confirmed+:shift,closed,unknownTail,stopConfirmed+:shift,stopped+:shift,notified+:shift
                    FROM \(last.prefix)tracks WHERE \(last.filter) AND channel=t.channel)
                WHERE meeting=:id
                """, arguments: ["id": id, "piece": key, "shift": last.shift])
        }
        try db.execute(sql: """
            UPDATE meetings SET outcome=CASE WHEN EXISTS (SELECT 1 FROM gaps WHERE meeting=meetings.id AND kind='loss')
                OR EXISTS (SELECT 1 FROM tracks WHERE meeting=meetings.id AND (closed=0 OR unknownTail=1 OR stopped IS NOT NULL))
                THEN 'partial' ELSE 'saved' END WHERE id=?
            """, arguments: [id])
        try db.execute(sql: "UPDATE recordingRanges SET piece='' WHERE meeting=? AND piece=?", arguments: [id, key])
        try db.execute(sql: "DELETE FROM cutPieces WHERE id=?", arguments: [key])
    }

    private static func restoreRun(_ db: Database, _ row: Row, _ piece: String,
                                   _ slices: [MeetingDatabase.RestoreSlice]) throws {
        let run: String = row["id"]
        let mic = (row["echo"] as String?)?.isEmpty == false ? "micClean" : "mic"
        let current = try splitHistory(db, run, numberedWords(db, run: run, channel: "remote"))
        for table in ["words", "turns", "activity", "echoParts", "voiceFingerprints"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE run=?", arguments: [run])
        }
        var wordMap = [[Int](), [Int]()]
        var counts = [String: Int]()
        for slice in slices {
            let args: StatementArguments = ["piece": piece, "run": run, "shift": slice.shift,
                                            "lo": slice.time.lowerBound, "hi": slice.time.upperBound]
            let filter = "\(slice.filter) AND run=:run AND startUS>=:lo AND startUS<:hi"
            try db.execute(sql: """
                INSERT INTO activity SELECT run,speaker,startUS+:shift,endUS+:shift FROM \(slice.prefix)activity WHERE \(filter)
                """, arguments: args)
            try db.execute(sql: """
                INSERT INTO echoParts SELECT run,startUS+:shift,leadUS,measured FROM \(slice.prefix)echoParts WHERE \(filter)
                """, arguments: args)
            for channel in ["remote", "mic", "micClean", "micCopy"] {
                let start = counts[channel, default: 0]
                let values = args + ["channel": channel, "start": start]
                try db.execute(sql: """
                    INSERT INTO words SELECT run,channel,ordinal-min(ordinal) OVER ()+:start,text,startUS+:shift,endUS+:shift
                    FROM \(slice.prefix)words WHERE \(filter) AND channel=:channel
                    """, arguments: values)
                let count = db.changesCount
                counts[channel] = start + count
                if channel == "remote" {
                    wordMap[slice.fromPiece ? 1 : 0].append(contentsOf: start..<(start + count))
                }
                guard count > 0, channel == "remote" || channel == mic else { continue }
                let ch = channel == "remote" ? "remote" : "mic"
                try db.execute(sql: """
                    INSERT INTO turns SELECT run,channel||'-'||(CAST(substr(id,length(channel)+2) AS INTEGER)
                        - (SELECT min(ordinal) FROM \(slice.prefix)words WHERE \(filter) AND channel=:channel)+:start),
                        channel,startUS+:shift,endUS+:shift,speaker,text,overlap,guessed
                    FROM \(slice.prefix)turns WHERE \(filter) AND channel=:turnChannel
                    """, arguments: values + ["turnChannel": ch])
            }
        }
        try restoreWordEnds(db, run: run, mic: mic, slices: slices)
        try db.execute(sql: """
            INSERT OR IGNORE INTO voiceGroups SELECT run,speaker FROM turns
            WHERE run=? AND channel='remote' AND speaker IS NOT NULL
            """, arguments: [run])
        // Pin exact selections on both sides. An edit spanning a gap must not name restored words.
        var selections: [Int64: [Int]] = [:]
        for edit in current.edits where edit.voice == nil {
            selections[edit.id] = try remap(edit.words, wordMap[0])
        }
        let hidden = try Row.fetchAll(db, sql: "SELECT * FROM cut_assignments WHERE piece=? AND run=? ORDER BY id",
                                      arguments: [piece, run])
        for edit in hidden {
            let id: Int64 = edit["id"]
            let words = try remap(JSONDecoder().decode([Int].self, from: edit["selectedWords"]), wordMap[1])
            if selections[id] == nil {
                try db.execute(sql: """
                    INSERT INTO assignments(id,run,turn,person,transferred) VALUES (?,?,?,?,?)
                    """, arguments: [id, run, "remote-\(words[0])", edit["person"] as String, edit["transferred"] as Bool])
            }
            selections[id, default: []] += words
        }
        for (id, selection) in selections {
            let words = selection.sorted()
            try db.execute(sql: "UPDATE assignments SET turn=?,lastWord=?,selectedWords=? WHERE id=?",
                           arguments: ["remote-\(words[0])", words.last, try JSONEncoder().encode(words), id])
        }
        let result = try splitHistory(db, run, numberedWords(db, run: run, channel: "remote"))
        guard result.edits.filter({ $0.voice == nil }).count == selections.count,
              result.edits.allSatisfy({ $0.voice != nil || $0.words == selections[$0.id]?.sorted() }),
              current.authors.count <= wordMap[0].count,
              current.authors.indices.allSatisfy({ result.authors.indices.contains(wordMap[0][$0])
                  && result.authors[wordMap[0][$0]] == current.authors[$0] })
        else { throw MeetingAudioError.invalidAssignment }
    }

    private static func restoreWordEnds(_ db: Database, run: String, mic: String,
                                        slices: [MeetingDatabase.RestoreSlice]) throws {
        for row in try Row.fetchAll(db, sql: "SELECT * FROM clippedWords WHERE run=?", arguments: [run]) {
            let start: Int64 = row["startUS"], end: Int64 = row["endUS"], channel: String = row["channel"]
            guard let index = slices.firstIndex(where: { $0.source.contains(start) }) else { continue }
            let slice = slices[index]
            var available = slice.source.upperBound
            for next in slices.dropFirst(index + 1) {
                guard next.source.lowerBound == available else { break }
                available = next.source.upperBound
            }
            let offset = slice.time.lowerBound + slice.shift - slice.source.lowerBound
            let restored = min(available, end) + offset
            if let ordinal = try Int.fetchOne(db, sql: """
                UPDATE words SET endUS=? WHERE rowid=(
                    SELECT rowid FROM words WHERE run=? AND channel=? AND startUS=? ORDER BY endUS DESC,ordinal DESC LIMIT 1)
                RETURNING ordinal
                """, arguments: [restored, run, channel, start + offset]), channel == "remote" || channel == mic {
                try db.execute(sql: """
                    UPDATE turns SET endUS=max(endUS,?) WHERE rowid=(
                        SELECT rowid FROM turns WHERE run=? AND channel=?
                        AND CAST(substr(id,length(channel)+2) AS INTEGER)<=?
                        ORDER BY CAST(substr(id,length(channel)+2) AS INTEGER) DESC LIMIT 1)
                    """, arguments: [restored, run, channel == "remote" ? "remote" : "mic", ordinal])
            }
            if available >= end {
                try db.execute(sql: "DELETE FROM clippedWords WHERE run=? AND channel=? AND startUS=?",
                               arguments: [run, channel, start])
            }
        }
    }

    private static func remap(_ words: [Int], _ map: [Int]) throws -> [Int] {
        guard !words.isEmpty, words.allSatisfy(map.indices.contains) else { throw MeetingAudioError.invalidAssignment }
        return words.map { map[$0] }
    }
}
