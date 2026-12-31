import Foundation
import GRDB
import SinceCore

extension MeetingStore {
    public func restorePiece(_ piece: UUID, to meeting: UUID, operation: UUID,
                             now: Date = Date(), editedAt: Int64? = nil, writer: String? = nil) async throws -> PendingSplit {
        await closePlayback(for: meeting)
        return try await Self.io {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            try? disk.retryDoneSplitCleanup()
            let stage = disk.staging(meeting, operation)
            let plan = try disk.db.write { db -> (slices: [MeetingDatabase.RestoreSlice],
                                                  files: [MeetingDatabase.RestoredPart],
                                                  packed: [Channel: MeetingDatabase.RestorePackedPlan]) in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [meeting.uuidString, piece.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let recording = try disk.snapshot(meeting, in: db)
                let slices = try MeetingDatabase.restoreOrder(db, meeting, piece, now)
                let files = try disk.restoreAudio(db, recording, piece, slices)
                let packed = try disk.prepareRestorePacked(db, source: meeting, piece: piece,
                                                           secondMeeting: nil, slices: slices, files: files)
                let names = files.filter { packed[$0.channel] == nil }.map {
                    "stage-\(operation.uuidString)/\($0.channel.rawValue)/\($0.name)"
                } + packed.keys.sorted(by: { $0.rawValue < $1.rawValue }).map {
                    "stage-\(operation.uuidString)/\($0.rawValue).m4a"
                }
                try db.execute(sql: """
                    INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind)
                    VALUES (?,?,?,0,?,?,'prepared','restore')
                    """, arguments: [operation.uuidString, meeting.uuidString, piece.uuidString, recording.outcome.rawValue,
                                     try JSONEncoder().encode(names)])
                return (slices, files, packed)
            }
            try disk.probe(.mic, .splitPrepared)
            do {
                let encodedPacked = try disk.stageRestoredAudio(
                    files: plan.files, packed: plan.packed, stage: stage, meeting: meeting
                )
                try disk.probe(.mic, .splitStaged)
                return try disk.db.write { db in
                    try MeetingDatabase.saveSplitRows(db, meeting)
                    try Self.restoreRows(db, meeting, piece, plan.slices, plan.files)
                    try MeetingDatabase.saveRestoredPackedRows(db, meeting: meeting, encoded: encodedPacked)
                    try MeetingDatabase.recordTimelineEdit(
                        db, meeting: meeting, operation: operation,
                        editedAt: editedAt, writer: writer, now: now
                    )
                    try db.execute(sql: "UPDATE splitJournal SET state=?,people=? WHERE id=?",
                                   arguments: [MeetingDatabase.pendingAppSplitState, try JSONEncoder().encode([String: String]()), operation.uuidString])
                    return PendingSplit(kind: .restore, operation: operation, source: meeting, meetingID: piece,
                                        cutUS: 0, people: [:], appRejected: false)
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
        let fromPiece: Bool
        var name: String { PartFile.name(channel, number, startUS) }
    }

    struct PackedInputSpec {
        let file: URL
        let sha256: String
        let frames: Int64
        let unreadableParts: Set<Int>
    }

    struct RestorePackedPlan {
        let channel: Channel
        let sourcePacked: PackedInputSpec?
        let piecePacked: PackedInputSpec?
        let slices: [RestoreSlice]
        let totalFrames: Int64
    }

    struct EncodedRestoredTrack {
        let channel: Channel
        let sha256: String
        let frames: Int64
        let unreadableParts: Set<Int>
    }

    func prepareRestorePacked(
        _ db: Database,
        source: UUID,
        piece: UUID,
        secondMeeting: UUID?,
        slices: [RestoreSlice],
        files: [RestoredPart]
    ) throws -> [Channel: RestorePackedPlan] {
        let fm = FileManager.default
        var result: [Channel: RestorePackedPlan] = [:]
        for ch in [Channel.mic, .remote] {
            let chFiles = files.filter { $0.channel == ch }
            guard !chFiles.isEmpty else { continue }
            if chFiles.allSatisfy({ fm.fileExists(atPath: $0.original.file.path) }) {
                continue
            }
            let needsSourcePacked = chFiles.contains { !$0.fromPiece && !fm.fileExists(atPath: $0.original.file.path) }
            let needsPiecePacked = chFiles.contains { $0.fromPiece && !fm.fileExists(atPath: $0.original.file.path) }

            var sourceSpec: PackedInputSpec?
            if needsSourcePacked {
                guard let p = try Self.packedAudio(db, meeting: source, channel: ch, root: root) else {
                    throw MeetingAudioError.invalidWAV
                }
                guard p.state != .remote else { throw MeetingAudioError.audioNotDownloaded }
                guard fm.fileExists(atPath: p.file.path) else { throw MeetingAudioError.invalidPackedAudio }
                sourceSpec = PackedInputSpec(file: p.file, sha256: p.sha256, frames: p.frames, unreadableParts: p.unreadableParts)
            }

            var pieceSpec: PackedInputSpec?
            if needsPiecePacked {
                if let secondMeeting {
                    guard let p = try Self.packedAudio(db, meeting: secondMeeting, channel: ch, root: root) else {
                        throw MeetingAudioError.invalidWAV
                    }
                    guard p.state != .remote else { throw MeetingAudioError.audioNotDownloaded }
                    guard fm.fileExists(atPath: p.file.path) else { throw MeetingAudioError.invalidPackedAudio }
                    pieceSpec = PackedInputSpec(file: p.file, sha256: p.sha256, frames: p.frames, unreadableParts: p.unreadableParts)
                } else {
                    guard let cp = try Self.cutPackedAudio(db, piece: piece, channel: ch, root: root) else {
                        throw MeetingAudioError.invalidWAV
                    }
                    guard fm.fileExists(atPath: cp.file.path) else { throw MeetingAudioError.invalidPackedAudio }
                    pieceSpec = PackedInputSpec(file: cp.file, sha256: cp.sha256, frames: cp.frames, unreadableParts: cp.unreadableParts)
                }
            }

            var pcmEnd: Int64 = 0
            for f in chFiles {
                pcmEnd = max(pcmEnd, try PCMClock.frame(f.startUS) + Int64(f.original.sampleCount))
            }
            var maxGapEnd: Int64?
            for slice in slices {
                let table = slice.fromPiece ? "cut_gaps" : "gaps"
                let owner = slice.fromPiece ? "piece" : "meeting"
                let key = slice.fromPiece ? piece.uuidString : source.uuidString
                if let endUS = try Int64.fetchOne(db, sql: """
                    SELECT max(endUS) FROM \(table) WHERE \(owner)=? AND channel=? AND startUS>=? AND startUS<?
                    """, arguments: [key, ch.rawValue, slice.time.lowerBound, slice.time.upperBound]) {
                    let shifted = endUS + slice.shift
                    maxGapEnd = max(maxGapEnd ?? shifted, shifted)
                }
            }
            var confirmed: Int64 = 0
            if let last = slices.last {
                let table = last.fromPiece ? "cut_tracks" : "tracks"
                let owner = last.fromPiece ? "piece" : "meeting"
                let key = last.fromPiece ? piece.uuidString : source.uuidString
                let baseConfirmed = try Int64.fetchOne(db, sql: """
                    SELECT confirmed FROM \(table) WHERE \(owner)=? AND channel=?
                    """, arguments: [key, ch.rawValue]) ?? 0
                confirmed = baseConfirmed + last.shift
            }
            let totalFrames: Int64
            if let maxGapEnd, maxGapEnd >= confirmed {
                totalFrames = max(pcmEnd, try PCMClock.frame(maxGapEnd))
            } else {
                totalFrames = pcmEnd
            }
            result[ch] = RestorePackedPlan(
                channel: ch, sourcePacked: sourceSpec, piecePacked: pieceSpec, slices: slices, totalFrames: totalFrames
            )
        }
        return result
    }

    func stageRestoredAudio(
        files: [RestoredPart],
        packed: [Channel: RestorePackedPlan],
        stage: URL,
        meeting: UUID
    ) throws -> [EncodedRestoredTrack] {
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        var encoded: [EncodedRestoredTrack] = []
        for ch in [Channel.mic, .remote] {
            let chFiles = files.filter { $0.channel == ch }
            if let plan = packed[ch] {
                let sourceReader = try plan.sourcePacked.map {
                    try PackedAudioReader(file: $0.file, expectedSHA256: $0.sha256, expectedFrames: $0.frames)
                }
                let pieceReader = try plan.piecePacked.map {
                    try PackedAudioReader(file: $0.file, expectedSHA256: $0.sha256, expectedFrames: $0.frames)
                }
                var segments: [PackedAudioCodec.SegmentSource] = []
                var unreadable = Set<Int>()
                for file in chFiles {
                    let targetStart = try PCMClock.frame(file.startUS)
                    let part = file.original
                    if fm.fileExists(atPath: part.file.path),
                       let inspected = try? PartFile.inspectWithSamples(part.file, channel: ch),
                       inspected.part.sha256 == part.sha256,
                       inspected.part.sampleCount == part.sampleCount {
                        segments.append(.init(startFrame: targetStart, sampleCount: part.sampleCount) {
                            inspected.samples
                        })
                    } else if file.fromPiece {
                        if plan.piecePacked?.unreadableParts.contains(part.number) == true {
                            unreadable.insert(file.number)
                        } else if let pieceReader {
                            let srcOffset = try PCMClock.frame(part.startUS)
                            segments.append(.init(startFrame: targetStart, sampleCount: part.sampleCount) {
                                try pieceReader.samples(offset: srcOffset, count: part.sampleCount)
                            })
                        } else {
                            throw MeetingAudioError.invalidWAV
                        }
                    } else {
                        if plan.sourcePacked?.unreadableParts.contains(part.number) == true {
                            unreadable.insert(file.number)
                        } else if let sourceReader {
                            let srcOffset = try PCMClock.frame(part.startUS)
                            segments.append(.init(startFrame: targetStart, sampleCount: part.sampleCount) {
                                try sourceReader.samples(offset: srcOffset, count: part.sampleCount)
                            })
                        } else {
                            throw MeetingAudioError.invalidWAV
                        }
                    }
                }
                if plan.totalFrames > 0 {
                    let dest = stage.appending(path: "\(ch.rawValue).m4a")
                    var losslessSHA: String?
                    var sideRuns: [Bool] = []
                    for slice in plan.slices where sideRuns.last != slice.fromPiece {
                        sideRuns.append(slice.fromPiece)
                    }
                    if sideRuns.count == 2,
                       let sourceSpec = plan.sourcePacked,
                       let pieceSpec = plan.piecePacked {
                        let leftSpec = sideRuns[0] ? pieceSpec : sourceSpec
                        let rightSpec = sideRuns[1] ? pieceSpec : sourceSpec
                        if leftSpec.frames + rightSpec.frames == plan.totalFrames {
                            losslessSHA = try PackedAudioCodec.trySpliceLossless(
                                leftFile: leftSpec.file,
                                leftSHA256: leftSpec.sha256,
                                leftFrames: leftSpec.frames,
                                rightFile: rightSpec.file,
                                rightSHA256: rightSpec.sha256,
                                rightFrames: rightSpec.frames,
                                to: dest
                            )
                        }
                    } else if sideRuns == [false, true, false],
                              let sourceSpec = plan.sourcePacked,
                              let pieceSpec = plan.piecePacked,
                              sourceSpec.frames + pieceSpec.frames == plan.totalFrames {
                        // Restoring a middle piece into a non-contiguous active track: slice `sourceSpec`
                        // losslessly around the insertion point and splice while preserving untouched packets.
                        let prefixFrames = plan.slices.prefix(while: { !$0.fromPiece }).reduce(Int64(0)) {
                            $0 + ($1.frames.upperBound - $1.frames.lowerBound)
                        }
                        let suffixFrames = sourceSpec.frames - prefixFrames
                        if prefixFrames > 0, suffixFrames > 0 {
                            let tmpLeft = stage.appending(path: ".\(ch.rawValue)-left-\(UUID().uuidString).m4a")
                            let tmpRight = stage.appending(path: ".\(ch.rawValue)-right-\(UUID().uuidString).m4a")
                            let tmpMid = stage.appending(path: ".\(ch.rawValue)-mid-\(UUID().uuidString).m4a")
                            defer {
                                try? fm.removeItem(at: tmpLeft)
                                try? fm.removeItem(at: tmpRight)
                                try? fm.removeItem(at: tmpMid)
                            }
                            let leftSHA = try PackedAudioCodec.sliceLossless(
                                from: sourceSpec.file,
                                expectedSHA256: sourceSpec.sha256,
                                expectedFrames: sourceSpec.frames,
                                startFrame: 0,
                                frameCount: prefixFrames,
                                to: tmpLeft
                            )
                            let rightSHA = try PackedAudioCodec.sliceLossless(
                                from: sourceSpec.file,
                                expectedSHA256: sourceSpec.sha256,
                                expectedFrames: sourceSpec.frames,
                                startFrame: prefixFrames,
                                frameCount: suffixFrames,
                                to: tmpRight
                            )
                            if let midSHA = try PackedAudioCodec.trySpliceLossless(
                                leftFile: tmpLeft,
                                leftSHA256: leftSHA,
                                leftFrames: prefixFrames,
                                rightFile: pieceSpec.file,
                                rightSHA256: pieceSpec.sha256,
                                rightFrames: pieceSpec.frames,
                                to: tmpMid
                            ) {
                                losslessSHA = try PackedAudioCodec.trySpliceLossless(
                                    leftFile: tmpMid,
                                    leftSHA256: midSHA,
                                    leftFrames: prefixFrames + pieceSpec.frames,
                                    rightFile: tmpRight,
                                    rightSHA256: rightSHA,
                                    rightFrames: suffixFrames,
                                    to: dest
                                )
                            }
                        }
                    }
                    let sha = try losslessSHA ?? PackedAudioCodec.encodeAndVerify(
                        segments: segments,
                        totalFrames: plan.totalFrames,
                        to: dest
                    )
                    encoded.append(.init(
                        channel: ch, sha256: sha, frames: plan.totalFrames, unreadableParts: unreadable
                    ))
                }
            } else {
                let directory = stage.appending(path: ch.rawValue)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                for file in chFiles {
                    try PartFile.link(file.original, channel: ch, to: directory.appending(path: file.name))
                }
                try PartFile.syncDirectory(directory)
            }
        }
        try PartFile.syncDirectory(stage)
        try PartFile.syncDirectory(folder(meeting))
        return encoded
    }

    static func saveRestoredPackedRows(_ db: Database, meeting: UUID, encoded: [EncodedRestoredTrack]) throws {
        for item in encoded {
            let unreadableJSON: String? = item.unreadableParts.isEmpty
                ? nil
                : String(decoding: try JSONEncoder().encode(item.unreadableParts.sorted()), as: UTF8.self)
            try db.execute(sql: """
                INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                VALUES (?, ?, ?, ?, NULL, ?, 0, ?)
                """, arguments: [meeting.uuidString, item.channel.rawValue, item.sha256, item.frames,
                                 PackedAudioState.ready.rawValue, unreadableJSON])
        }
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
                                              startUS: PCMClock.time(frame + slice.frameShift),
                                              fromPiece: slice.fromPiece))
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
