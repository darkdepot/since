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

        var shifts: [Channel: Int] = [:]
        var parts: [Part] = []
        var lost: [(Channel, AudioPart)] = []
        var left: [(Channel, AudioPart)] = []
        var right: [(Channel, AudioPart)] = []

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
    }

    func prepareSplit(_ db: Database, _ source: StoredRecording, _ cut: Int64, _ target: UUID,
                      _ operation: UUID, trim: TrimEdge? = nil) throws -> SplitAudio {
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
            for part in track.parts {
                let start = try PCMClock.frame(part.startUS)
                let count = min(part.sampleCount, max(0, Int(boundary - start)))
                let item = SplitAudio.Part(channel: ch, original: part, leftCount: count,
                                           rightNumber: max(0, part.number - (shift ?? 0)), rightFrame: max(0, start - boundary))
                plan.parts.append(item)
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
        let roots = trim == nil ? [rightRoot] : [rightRoot, leftRoot]
        var directories: [URL] = []
        for root in roots {
            try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            directories += [root.appending(path: "mic"), root.appending(path: "remote")]
        }
        if trim == nil { directories.append(leftRoot) }
        for directory in directories { try fm.createDirectory(at: directory, withIntermediateDirectories: false) }
        // Sealed files have independent destinations. Wait for every batch before
        // syncing directories or allowing rollback to remove any files.
        let width = max(32, (plan.parts.count + 7) / 8)
        let batches = stride(from: 0, to: plan.parts.count, by: width).map {
            plan.parts[$0..<min($0 + width, plan.parts.count)]
        }
        let results = OSAllocatedUnfairLock(initialState: [Int: Result<SplitAudio, Error>]())
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            let result = Result { try Self.stageParts(batches[index], leftRoot, rightRoot, trim) }
            results.withLock { $0[index] = result }
        }
        var staged = plan
        for index in batches.indices {
            let batch = try results.withLock { $0[index]! }.get()
            staged.left += batch.left
            staged.right += batch.right
            staged.lost += batch.lost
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
