import Foundation
import GRDB
import os
import WhisprCore

extension MeetingDatabase {
    struct SplitAudio {
        struct Part {
            let channel: Channel
            let original: AudioPart
            let leftCount: Int
            let rightNumber: Int
            let rightFrame: Int64

            var rightName: String {
                PartFile.name(channel, rightNumber, PCMClock.time(rightFrame))
            }
        }

        struct PackedSource {
            let channel: Channel
            let packed: PackedAudio
            let shift: Int
            let boundaryFrame: Int64
            let leftTotalFrames: Int64
            let rightTotalFrames: Int64
        }

        struct EncodedSide {
            let channel: Channel
            let sha256: String
            let frames: Int64
            let unreadableParts: Set<Int>
        }

        var shifts: [Channel: Int] = [:]
        var parts: [Part] = []
        var packedChannels: [Channel: PackedSource] = [:]
        var lost: [(Channel, AudioPart)] = []
        var left: [(Channel, AudioPart)] = []
        var right: [(Channel, AudioPart)] = []
        var leftPacked: [EncodedSide] = []
        var rightPacked: [EncodedSide] = []

        func commit(_ db: Database, _ source: UUID, _ target: UUID) throws {
            for (channel, shift) in shifts {
                try db.execute(sql: "DELETE FROM parts WHERE meeting=? AND channel=? AND number>=?",
                               arguments: [source.uuidString, channel.rawValue, shift])
                try db.execute(sql: "UPDATE gaps SET unreadablePart=unreadablePart-? WHERE meeting=? AND channel=?",
                               arguments: [shift, target.uuidString, channel.rawValue])
            }
            let insert = try db.makeStatement(sql: "INSERT INTO parts VALUES (?,?,?,?,?,?)")
            for (id, files) in [(source, left), (target, right)] {
                for (ch, part) in files {
                    try insert.execute(arguments: [id.uuidString, ch.rawValue, part.number, part.startUS,
                                                   part.sampleCount, part.sha256])
                }
            }
        }

        /// Inserts packedAudio / cut_packedAudio rows AFTER `storePiece` has finalized `tracks`.
        func commitPacked(_ db: Database, _ source: UUID, _ target: UUID, trim: TrimEdge?) throws {
            func encodeUnreadable(_ parts: Set<Int>) throws -> String? {
                parts.isEmpty ? nil : String(decoding: try JSONEncoder().encode(parts.sorted()), as: UTF8.self)
            }
            let sourcePacked = trim == .before ? rightPacked : leftPacked
            for item in sourcePacked {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                    VALUES (?, ?, ?, ?, NULL, ?, 0, ?)
                    """, arguments: [source.uuidString, item.channel.rawValue, item.sha256, item.frames,
                                     PackedAudioState.ready.rawValue, try encodeUnreadable(item.unreadableParts)])
            }
            if let trim {
                let piecePacked = trim == .before ? leftPacked : rightPacked
                for item in piecePacked {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO cut_packedAudio(piece, meeting, channel, sha256, frames, unreadableParts)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """, arguments: [target.uuidString, source.uuidString, item.channel.rawValue,
                                         item.sha256, item.frames, try encodeUnreadable(item.unreadableParts)])
                }
            } else {
                for item in rightPacked {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                        VALUES (?, ?, ?, ?, NULL, ?, 0, ?)
                        """, arguments: [target.uuidString, item.channel.rawValue, item.sha256, item.frames,
                                         PackedAudioState.ready.rawValue, try encodeUnreadable(item.unreadableParts)])
                }
            }
        }
    }

    private static func splitTrackFrameCounts(
        track: AudioTrack,
        position: TrackPosition,
        cut: Int64,
        duration: Int64,
        boundary: Int64
    ) throws -> (left: Int64, right: Int64) {
        var gaps = track.gaps
        if position.closed && !position.unknownTail && position.stop == nil && position.confirmedUS < duration,
           !gaps.contains(where: { $0.endUS > position.confirmedUS }),
           let edgeSpan = Span(position.confirmedUS, duration) {
            gaps.append(edgeSpan)
        }
        let leftConfirmed = min(position.confirmedUS, cut)
        let rightConfirmed = max(0, position.confirmedUS - cut)

        var leftPCMEnd: Int64 = 0
        var hasLeftPart = false
        var rightPCMEnd: Int64 = 0
        var hasRightPart = false
        for part in track.parts {
            let start = try PCMClock.frame(part.startUS)
            let count = min(part.sampleCount, max(0, Int(boundary - start)))
            if count > 0 {
                hasLeftPart = true
                leftPCMEnd = max(leftPCMEnd, start + Int64(count))
            }
            if count < part.sampleCount {
                hasRightPart = true
                let rightStart = max(0, start - boundary)
                rightPCMEnd = max(rightPCMEnd, rightStart + Int64(part.sampleCount - count))
            }
        }

        let leftMaxGapEnd = gaps.filter { $0.startUS < cut }.map { min($0.endUS, cut) }.max()
        let rightMaxGapEndUS = gaps.filter { $0.endUS > cut }.map(\.endUS).max()

        let leftTotal: Int64
        if !hasLeftPart {
            leftTotal = 0
        } else if let gapEnd = leftMaxGapEnd, gapEnd >= leftConfirmed {
            leftTotal = max(leftPCMEnd, min(boundary, try PCMClock.frame(gapEnd)))
        } else {
            leftTotal = leftPCMEnd
        }

        let rightTotal: Int64
        if !hasRightPart {
            rightTotal = 0
        } else if let gapEndUS = rightMaxGapEndUS, gapEndUS - cut >= rightConfirmed {
            // Compute remaining frames relative to `boundary` (not `PCMClock.frame(gapEndUS - cut)`) so
            // ceiling rounding on both sides never invents an extra frame past `packed.frames` (P1 #7).
            let rightGapFrames = max(0, try PCMClock.frame(gapEndUS) - boundary)
            rightTotal = max(rightPCMEnd, rightGapFrames)
        } else {
            rightTotal = rightPCMEnd
        }
        return (leftTotal, rightTotal)
    }

    func prepareSplit(_ db: Database, _ source: StoredRecording, _ cut: Int64, _ target: UUID,
                      _ operation: UUID, duration: Int64, trim: TrimEdge? = nil) throws -> SplitAudio {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: folder(target).path),
              try Int.fetchOne(db, sql: """
                  SELECT 1 FROM meetings WHERE id=? UNION ALL SELECT 1 FROM deletedMeetings WHERE id=?
                  """, arguments: [target.uuidString, target.uuidString]) == nil else { throw MeetingAudioError.busy }
        let boundary = try PCMClock.frame(cut)
        var plan = SplitAudio()
        var files: [String] = []
        for track in source.tracks {
            let ch = track.channel
            try checkTrackDirectory(source.id, ch)
            let missing = try Int.fetchOne(db, sql: """
                SELECT min(unreadablePart) FROM gaps WHERE meeting=? AND channel=? AND endUS>?
                """, arguments: [source.id.uuidString, ch.rawValue, cut])
            // A lost WAV reserves its number even when the cut passes through that loss.
            let first = try track.parts.first { try PCMClock.frame($0.startUS) + Int64($0.sampleCount) > boundary }
            let shift = [first?.number, missing].compactMap { $0 }.min()
            plan.shifts[ch] = shift

            let hasAnyWAV = track.parts.contains { fm.fileExists(atPath: $0.file.path) }
            if !track.parts.isEmpty && !hasAnyWAV,
               let packed = try Self.packedAudio(db, meeting: source.id, channel: ch, root: root) {
                guard packed.state != .remote else { throw MeetingAudioError.audioNotDownloaded }
                guard fm.fileExists(atPath: packed.file.path) else { throw MeetingAudioError.invalidPackedAudio }
                let position = source.positions.first(where: { $0.channel == ch })
                    ?? TrackPosition(channel: ch, confirmedUS: 0, closed: true, unknownTail: false, stop: nil)
                let totals = try Self.splitTrackFrameCounts(
                    track: track, position: position, cut: cut, duration: duration, boundary: boundary
                )
                plan.packedChannels[ch] = SplitAudio.PackedSource(
                    channel: ch, packed: packed, shift: shift ?? 0,
                    boundaryFrame: boundary,
                    leftTotalFrames: totals.left, rightTotalFrames: totals.right
                )
            }

            let isPacked = plan.packedChannels[ch] != nil
            for part in track.parts {
                let start = try PCMClock.frame(part.startUS)
                let count = min(part.sampleCount, max(0, Int(boundary - start)))
                let item = SplitAudio.Part(channel: ch, original: part, leftCount: count,
                                           rightNumber: max(0, part.number - (shift ?? 0)), rightFrame: max(0, start - boundary))
                plan.parts.append(item)
                if !isPacked {
                    if let trim {
                        let left = trim == .before ? "cut/\(target.uuidString)" : "stage-\(operation.uuidString)"
                        let right = trim == .before ? "stage-\(operation.uuidString)" : "cut/\(target.uuidString)"
                        if count > 0 { files.append("\(left)/\(ch.rawValue)/" + part.file.lastPathComponent) }
                        if count < part.sampleCount { files.append("\(right)/\(ch.rawValue)/" + item.rightName) }
                    } else if count < part.sampleCount {
                        files.append(ch.rawValue + "/" + item.rightName)
                        if count > 0 { files.append("prefix/" + part.file.lastPathComponent) }
                    }
                }
            }
            if let packedInfo = plan.packedChannels[ch] {
                if let trim {
                    let left = trim == .before ? "cut/\(target.uuidString)" : "stage-\(operation.uuidString)"
                    let right = trim == .before ? "stage-\(operation.uuidString)" : "cut/\(target.uuidString)"
                    if packedInfo.leftTotalFrames > 0 { files.append("\(left)/\(ch.rawValue).m4a") }
                    if packedInfo.rightTotalFrames > 0 { files.append("\(right)/\(ch.rawValue).m4a") }
                } else {
                    if packedInfo.leftTotalFrames > 0 { files.append("stage-\(operation.uuidString)/\(ch.rawValue).m4a") }
                    if packedInfo.rightTotalFrames > 0 { files.append("\(ch.rawValue).m4a") }
                }
            }
        }
        try db.execute(sql: """
            INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind) VALUES (?,?,?,?,?,?,'prepared',?)
            """, arguments: [operation.uuidString, source.id.uuidString, target.uuidString, cut, source.outcome.rawValue,
                             try JSONEncoder().encode(files), trim?.rawValue ?? "split"])
        return plan
    }

    func stageSplit(_ plan: SplitAudio, _ target: UUID, source: UUID, operation: UUID, trim: TrimEdge?) throws -> SplitAudio {
        let fm = FileManager.default
        let piece = pieceFolder(source, target), stage = staging(source, operation)
        let rightRoot = trim == nil ? folder(target) : (trim == .before ? stage : piece)
        let leftRoot = trim == nil ? rightRoot.appending(path: "prefix") : (trim == .before ? piece : stage)
        let hasPacked = !plan.packedChannels.isEmpty
        var roots = trim == nil ? [rightRoot] : [rightRoot, leftRoot]
        if trim == nil && hasPacked { roots.append(stage) }
        var directories: [URL] = []
        for root in roots {
            try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            if root != stage || trim != nil {
                directories += [root.appending(path: "mic"), root.appending(path: "remote")]
            }
        }
        if trim == nil { directories.append(leftRoot) }
        for directory in directories { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }

        let wavParts = plan.parts.filter { plan.packedChannels[$0.channel] == nil }
        var staged = plan
        if !wavParts.isEmpty {
            // Sealed files have independent destinations. Wait for every batch before
            // syncing directories or allowing rollback to remove any files.
            let width = max(32, (wavParts.count + 7) / 8)
            let batches = stride(from: 0, to: wavParts.count, by: width).map {
                wavParts[$0..<min($0 + width, wavParts.count)]
            }
            let results = OSAllocatedUnfairLock(initialState: [Int: Result<SplitAudio, Error>]())
            DispatchQueue.concurrentPerform(iterations: batches.count) { index in
                let result = Result { try Self.stageParts(batches[index], leftRoot, rightRoot, trim) }
                results.withLock { $0[index] = result }
            }
            for index in batches.indices {
                let batch = try results.withLock { $0[index]! }.get()
                staged.left += batch.left
                staged.right += batch.right
                staged.lost += batch.lost
            }
        }

        // Packed-only channels (U16): read untouched parts directly from existing m4a, slice only the
        // boundary part, and encode each resulting side ONCE with full U9 verification.
        for ch in [Channel.mic, .remote] {
            guard let packedSource = plan.packedChannels[ch] else { continue }
            let channelParts = plan.parts.filter { $0.channel == ch }
            let packed = packedSource.packed
            let reader = try PackedAudioReader(
                file: packed.file,
                expectedSHA256: packed.sha256,
                expectedFrames: packed.frames
            )
            var leftSegments: [PackedAudioCodec.SegmentSource] = []
            var rightSegments: [PackedAudioCodec.SegmentSource] = []
            var leftUnreadable = Set<Int>()
            var rightUnreadable = Set<Int>()

            for item in channelParts {
                let part = item.original
                let start = try PCMClock.frame(part.startUS)
                let count = item.leftCount
                let isUnreadable = packed.unreadableParts.contains(part.number)

                if count == part.sampleCount {
                    if isUnreadable {
                        leftUnreadable.insert(part.number)
                    } else {
                        leftSegments.append(.init(startFrame: start, sampleCount: part.sampleCount) {
                            try reader.samples(offset: start, count: part.sampleCount)
                        })
                    }
                    continue
                }
                if count == 0 {
                    let rightDir = rightRoot.appending(path: ch.rawValue)
                    let linked = AudioPart(number: item.rightNumber, startUS: PCMClock.time(item.rightFrame),
                                           sampleCount: part.sampleCount,
                                           file: rightDir.appending(path: item.rightName),
                                           sha256: part.sha256)
                    staged.right.append((ch, linked))
                    if isUnreadable {
                        rightUnreadable.insert(item.rightNumber)
                    } else {
                        rightSegments.append(.init(startFrame: item.rightFrame, sampleCount: part.sampleCount) {
                            try reader.samples(offset: start, count: part.sampleCount)
                        })
                    }
                    continue
                }
                // Touched boundary part: slice once and compute canonical WAV digests for both halves.
                let samples = isUnreadable
                    ? [Int16](repeating: 0, count: part.sampleCount)
                    : try reader.samples(offset: start, count: part.sampleCount)
                let leftSamples = Array(samples[0..<count])
                let rightSamples = Array(samples[count..<part.sampleCount])
                let leftSHA = PartFile.canonicalDigest(samples: leftSamples)
                let rightSHA = PartFile.canonicalDigest(samples: rightSamples)
                let leftDir = (trim == nil ? folder(source, ch) : leftRoot.appending(path: ch.rawValue))
                let rightDir = rightRoot.appending(path: ch.rawValue)
                let leftPart = AudioPart(number: part.number, startUS: part.startUS, sampleCount: count,
                                         file: leftDir.appending(path: part.file.lastPathComponent), sha256: leftSHA)
                let rightPart = AudioPart(number: item.rightNumber, startUS: 0, sampleCount: part.sampleCount - count,
                                          file: rightDir.appending(path: item.rightName), sha256: rightSHA)
                staged.left.append((ch, leftPart))
                staged.right.append((ch, rightPart))
                if isUnreadable {
                    leftUnreadable.insert(part.number)
                    rightUnreadable.insert(item.rightNumber)
                } else {
                    leftSegments.append(.init(startFrame: start, sampleCount: count) { leftSamples })
                    rightSegments.append(.init(startFrame: 0, sampleCount: rightSamples.count) { rightSamples })
                }
            }

            let leftM4ARoot = trim == nil ? stage : (trim == .before ? piece : stage)
            let rightM4ARoot = trim == nil ? folder(target) : (trim == .before ? stage : piece)
            if packedSource.leftTotalFrames > 0 {
                let dest = leftM4ARoot.appending(path: "\(ch.rawValue).m4a")
                let sha: String
                if packedSource.leftTotalFrames <= packed.frames {
                    sha = try PackedAudioCodec.sliceLossless(
                        from: packed.file,
                        expectedSHA256: packed.sha256,
                        expectedFrames: packed.frames,
                        startFrame: 0,
                        frameCount: packedSource.leftTotalFrames,
                        to: dest
                    )
                } else {
                    sha = try PackedAudioCodec.encodeAndVerify(
                        segments: leftSegments,
                        totalFrames: packedSource.leftTotalFrames,
                        to: dest
                    )
                }
                staged.leftPacked.append(.init(
                    channel: ch, sha256: sha, frames: packedSource.leftTotalFrames, unreadableParts: leftUnreadable
                ))
            }
            if packedSource.rightTotalFrames > 0 {
                let dest = rightM4ARoot.appending(path: "\(ch.rawValue).m4a")
                let sha: String
                if packedSource.boundaryFrame + packedSource.rightTotalFrames <= packed.frames {
                    sha = try PackedAudioCodec.sliceLossless(
                        from: packed.file,
                        expectedSHA256: packed.sha256,
                        expectedFrames: packed.frames,
                        startFrame: packedSource.boundaryFrame,
                        frameCount: packedSource.rightTotalFrames,
                        to: dest
                    )
                } else {
                    sha = try PackedAudioCodec.encodeAndVerify(
                        segments: rightSegments,
                        totalFrames: packedSource.rightTotalFrames,
                        to: dest
                    )
                }
                staged.rightPacked.append(.init(
                    channel: ch, sha256: sha, frames: packedSource.rightTotalFrames, unreadableParts: rightUnreadable
                ))
            }
        }

        for directory in directories { try PartFile.syncDirectory(directory) }
        for root in roots {
            try PartFile.syncDirectory(root)
            try PartFile.syncDirectory(root.deletingLastPathComponent())
        }
        if trim != nil && !staged.lost.isEmpty { throw MeetingAudioError.invalidWAV }
        try probe(.mic, .splitStaged)
        return staged
    }

    private static func stageParts(_ parts: ArraySlice<SplitAudio.Part>, _ leftRoot: URL, _ rightRoot: URL,
                                   _ trim: TrimEdge?) throws -> SplitAudio {
        var staged = SplitAudio()
        for item in parts {
            let part = item.original, ch = item.channel, count = item.leftCount
            let directory = rightRoot.appending(path: ch.rawValue)
            let prefix = trim == nil ? leftRoot : leftRoot.appending(path: ch.rawValue)
            if trim != nil && count == part.sampleCount {
                try PartFile.link(part, channel: ch, to: prefix.appending(path: part.file.lastPathComponent))
                continue
            }
            do {
                if count == 0 {
                    let file = directory.appending(path: item.rightName)
                    try PartFile.link(part, channel: ch, to: file)
                    let linked = AudioPart(number: item.rightNumber, startUS: PCMClock.time(item.rightFrame),
                                           sampleCount: part.sampleCount, file: file, sha256: part.sha256)
                    staged.right.append((ch, linked))
                    continue
                }
                guard try PartFile.inspect(part.file, channel: ch).sha256 == part.sha256 else {
                    throw MeetingAudioError.invalidWAV
                }
            } catch CocoaError.fileReadNoSuchFile {
                staged.lost.append((ch, part))
                continue
            } catch MeetingAudioError.invalidWAV {
                staged.lost.append((ch, part))
                continue
            }
            guard count < part.sampleCount else { continue }
            let left = try PartFile.copySlice(part, channel: ch, frames: 0..<count, number: part.number,
                                              start: PCMClock.frame(part.startUS), directory: prefix)
            let right = try PartFile.copySlice(part, channel: ch, frames: count..<part.sampleCount,
                                               number: item.rightNumber, start: 0, directory: directory)
            staged.left.append((ch, left))
            staged.right.append((ch, right))
        }
        return staged
    }
}
