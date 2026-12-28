import Foundation
import GRDB
import WhisprCore

extension MeetingDatabase {
    func recover(continuations: Set<UUID>) throws -> [StoredRecording] {
        try db.writeWithoutTransaction { try cleanSplit($0) }
        // A crash after the transaction may have left the original in place.
        let removed = try db.read { try Row.fetchAll($0, sql: """
            SELECT meeting,channel,startUS,unreadablePart FROM gaps
            WHERE reason='unreadable' AND unreadablePart IS NOT NULL
              AND meeting NOT IN (SELECT source FROM splitJournal)
            """) }
        for row in removed {
            guard let id = UUID(uuidString: row["meeting"]), let ch = Channel(rawValue: row["channel"]) else {
                throw MeetingAudioError.unavailable
            }
            let file = folder(id, ch).appending(path: PartFile.name(ch, row["unreadablePart"], row["startUS"]))
            if FileManager.default.fileExists(atPath: file.path) { try quarantine(file, id) }
        }
        // Stop may have finalized the catalog while a retired writer was between
        // rename and quarantine. An interrupted cleanup must never extend that track.
        for id in try ids("""
            outcome = 'partial' AND id IN (SELECT meeting FROM tracks WHERE finished=1 AND closed=0)
            AND id NOT IN (SELECT source FROM splitJournal)
            """) {
            let meeting = try snapshot(id)
            for (track, position) in zip(meeting.tracks, meeting.positions) where !position.closed {
                try reconcileFiles(id: id, track: track, canExtend: false)
            }
        }
        var recovered: [StoredRecording] = []
        for id in try ids("outcome = 'recording'") {
            do {
                if let saved = try recoverRecording(id, discardIfEmpty: continuations.contains(id)) {
                    recovered.append(saved)
                }
            } catch let error as CocoaError where error.isFileError {
                // One recording's unreadable files must not close the library. Catalog
                // and other errors still do. Its rows and files stay; the next open retries.
                skippedOnOpen.withLock { _ = $0.insert(id) }
            }
        }
        return recovered
    }

    func recoverRecording(_ id: UUID, discardIfEmpty: Bool) throws -> StoredRecording? {
        try releaseReserve(id)
        for ch in [Channel.mic, .remote] { try replayBusyGaps(id, ch) }
        let meeting = try snapshot(id)
        let finished = try db.read {
            Set(try String.fetchAll($0, sql: "SELECT channel FROM tracks WHERE meeting=? AND finished=1", arguments: [id.uuidString]))
        }
        for (track, position) in zip(meeting.tracks, meeting.positions) {
            try reconcileFiles(id: id, track: track,
                               canExtend: !finished.contains(track.channel.rawValue) && !position.closed && position.stop == nil)
        }
        // Replay renamed but unregistered parts first. An empty continuation
        // must never acquire a partial recording or a processing run.
        let replayed = try snapshot(id)
        if discardIfEmpty, !replayed.hasAudio {
            try db.write { db in
                try db.execute(sql: "INSERT INTO deletedMeetings(id) VALUES (?)", arguments: [id.uuidString])
                try Self.eraseRows(in: db, meeting: id)
            }
            try finishDeletion(id)
            return nil
        }
        let stopEnd: Int64? = try db.write { db in
            // A reported rejection gives a lower bound for the missing interval.
            // Its eventual end is unknown until an explicit Stop supplies the shared clock.
            try db.execute(sql: """
                INSERT INTO gaps(meeting,channel,startUS,endUS)
                SELECT meeting,channel,confirmed,notified FROM tracks
                WHERE meeting=? AND finished=0 AND notified>confirmed
                """, arguments: [id.uuidString])
            try db.execute(sql: """
                UPDATE tracks SET unknownTail=1, finished=1 WHERE meeting=? AND finished=0
                """, arguments: [id.uuidString])
            // If explicit Stop already finished both tracks before the crash, their
            // common timeline end recovers the Stop position without schema changes.
            let ends = try Int64.fetchAll(db, sql: """
                SELECT max(t.confirmed, COALESCE((SELECT max(g.endUS) FROM gaps g WHERE g.meeting=t.meeting AND g.channel=t.channel), 0))
                FROM tracks t
                WHERE t.meeting=? AND t.finished=1 AND t.unknownTail=0
                """, arguments: [id.uuidString])
            return ends.count == 2 && ends[0] == ends[1] ? ends[0] : nil
        }
        // There is no Stop timestamp after a crash. A sealed WAV's last write
        // survives replay, including the time spent paused between fragments.
        let now = Date()
        let lastWrite = replayed.tracks.compactMap { track -> Date? in
            guard let file = track.parts.last?.file else { return nil }
            return try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max()
        try finalize(id, end: stopEnd, stoppedAt: min(now, lastWrite ?? now).timeIntervalSince1970)
        return try snapshot(id)
    }

    func reconcileFiles(id: UUID, track: AudioTrack, canExtend: Bool) throws {
        let fm = FileManager.default
        let directory = folder(id, track.channel)
        let known = Set(track.parts.map { $0.file.lastPathComponent })
        let extras: [URL]
        do {
            extras = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { !known.contains($0.lastPathComponent) }
        } catch CocoaError.fileReadNoSuchFile {
            // A finished, catalog-only split or a recording whose folder vanished
            // has no orphan files to register or quarantine.
            return
        }
        if !canExtend {
            for file in extras { try quarantine(file, id) }
            return
        }
        var candidates: [AudioPart] = []
        for file in extras {
            do { candidates.append(try PartFile.inspect(file, channel: track.channel)) }
            catch { try quarantine(file, id) }
        }
        var next = try db.read { try Self.nextPartNumber($0, id, track.channel) }
        let lastPartEnd = try track.parts.last.map { PCMClock.time(try PCMClock.frame($0.startUS) + Int64($0.sampleCount)) } ?? 0
        var end = max(lastPartEnd, track.audioGaps.last?.span.endUS ?? 0)
        let groups = Dictionary(grouping: candidates, by: \.number)
        for n in groups.keys.sorted() {
            guard let group = groups[n] else { continue }
            if n == next, group.count == 1, let part = group.first, part.startUS >= end {
                try PartFile.syncDirectory(directory)
                try register(part, id, track.channel)
                next += 1
                end = PCMClock.time(try PCMClock.frame(part.startUS) + Int64(part.sampleCount))
            } else {
                for part in group { try quarantine(part.file, id) }
            }
        }
    }

    // When SQLite is locked, the durable filename carries the gap. A dropped
    // audio part stays in quarantine; an explicit absence only needs a marker.
    func deferGap(_ gap: AudioGap, _ id: UUID, _ ch: Channel, part: URL? = nil, overlap: Bool = false) throws {
        let kind = overlap ? "overlap" : gap.kind.rawValue
        let name = "\(ch.rawValue)-\(gap.span.startUS)-\(gap.span.endUS)-\(kind)-\(gap.reason?.rawValue ?? "none")"
        if let part {
            try quarantine(part, id, name: name)
        } else {
            let dir = folder(id).appending(path: "PendingGaps")
            try createRecordingSubdirectory(dir)
            if overlap { try probe(ch, .beforeOverlapFileWrite) }
            try Data().write(to: dir.appending(path: name))
            try PartFile.syncDirectory(dir)
            try PartFile.syncDirectory(folder(id))
        }
    }

    struct DeferredGap {
        let gap: AudioGap
        let overlap: Bool
        let marker: URL?
    }

    func deferredGaps(_ id: UUID, _ ch: Channel) throws -> [DeferredGap] {
        var result: [DeferredGap] = []
        for directory in ["Quarantine", "PendingGaps"] {
            let dir = folder(id).appending(path: directory)
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: dir.path) }
            catch CocoaError.fileReadNoSuchFile { continue }
            for name in names where name.hasPrefix(ch.rawValue + "-") {
                let fields = name.split(separator: "-")
                guard fields.count == 5 else { continue }
                let overlap = fields[3] == "overlap"
                guard let start = Int64(fields[1]), let end = Int64(fields[2]),
                      let span = Span(start, end), let kind = overlap ? .loss : AudioGap.Kind(rawValue: String(fields[3])) else { continue }
                let reason = AudioGap.Reason(rawValue: String(fields[4]))
                guard reason != nil || fields[4] == "none" else { continue }
                result.append(DeferredGap(gap: AudioGap(span: span, kind: kind, reason: reason),
                                          overlap: overlap, marker: directory == "PendingGaps" ? dir.appending(path: name) : nil))
            }
        }
        return result.sorted { $0.gap.span.startUS < $1.gap.span.startUS }
    }

    static func applyDeferredGaps(_ gaps: [DeferredGap], _ db: Database, _ id: UUID, _ ch: Channel) throws {
        guard !gaps.isEmpty else { return }
        let key: StatementArguments = [id.uuidString, ch.rawValue]
        guard var confirmed = try Int64.fetchOne(db, sql: "SELECT confirmed FROM tracks WHERE meeting=? AND channel=? AND finished=0",
                                                 arguments: key) else { return }
        for entry in gaps where !entry.overlap && entry.gap.span.endUS > confirmed {
            let gap = entry.gap
            guard gap.span.startUS >= confirmed else { throw MeetingAudioError.invalidRange }
            try addGap(db, id, ch, confirmed, gap.span.startUS)
            try addGap(db, id, ch, gap.span.startUS, gap.span.endUS, kind: gap.kind, reason: gap.reason)
            confirmed = gap.span.endUS
        }
        // Route overlaps refer to PCM already on disk. Reapply their metadata
        // without advancing the write position or replacing a reasoned loss.
        for entry in gaps where entry.overlap {
            let gap = entry.gap
            try overlayLoss(db, id, ch, start: gap.span.startUS, end: gap.span.endUS, reason: nil)
        }
        try db.execute(sql: "UPDATE tracks SET confirmed=? WHERE meeting=? AND channel=?",
                       arguments: [confirmed, id.uuidString, ch.rawValue])
    }

    // A retired writer or playback reader must never recreate a deleted meeting's parent.
    private func createRecordingSubdirectory(_ directory: URL) throws {
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch CocoaError.fileWriteFileExists { /* Another track created it. */ }
    }

    func quarantine(_ file: URL, _ id: UUID, name: String = UUID().uuidString) throws {
        let dir = folder(id).appending(path: "Quarantine")
        do { try createRecordingSubdirectory(dir) }
        catch CocoaError.fileNoSuchFile { return }
        do { try FileManager.default.moveItem(at: file, to: dir.appending(path: name)) }
        catch CocoaError.fileNoSuchFile { return } // A returning writer and recovery may race.

        try PartFile.syncDirectory(dir)
        try PartFile.syncDirectory(file.deletingLastPathComponent())
        try PartFile.syncDirectory(folder(id))
    }
}
