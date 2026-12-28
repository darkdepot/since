import Foundation
import GRDB
import WhisprCore

extension StoredRecording {
    /// A partial track can have a known loss beyond its last confirmed sample.
    public var durationUS: Int64 {
        max(positions.map(\.confirmedUS).max() ?? 0, tracks.compactMap { $0.gaps.last?.endUS }.max() ?? 0)
    }

    public var hasAudio: Bool { tracks.contains { !$0.parts.isEmpty } }
}

extension MeetingStore {
    /// Called only after capture has failed to start or returned from Stop.
    public func recoverContinuation(_ id: UUID) async throws -> Bool {
        let saved: StoredRecording?
        do {
            saved = try await Self.io {
                let snapshot = try disk.snapshot(id)
                guard snapshot.outcome == .recording else { return snapshot }
                return try disk.recoverRecording(id, discardIfEmpty: true)
            }
        } catch MeetingAudioError.missingMeeting {
            try await deleteMeeting(id)
            return false
        }
        guard saved?.hasAudio == true else {
            try await deleteMeeting(id)
            return false
        }
        return true
    }

    public func lastRecordingStop(for meeting: UUID) async throws -> Date? {
        try await Self.io {
            try disk.db.read { db in
                try Double.fetchOne(db, sql: """
                    SELECT stoppedAt FROM runs WHERE meeting=? AND kind='afterStop' AND stoppedAt>0
                    ORDER BY rowid DESC LIMIT 1
                    """, arguments: [meeting.uuidString]).map(Date.init(timeIntervalSince1970:))
            }
        }
    }

    public func hasJoined(_ part: UUID, to original: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try Int.fetchOne(db, sql: """
                    SELECT 1 FROM recordingJoins j JOIN runs r ON r.id=j.run WHERE j.part=? AND r.meeting=?
                    """, arguments: [part.uuidString, original.uuidString]) != nil
            }
        }
    }

    /// Continuation parts joined into this meeting or any recording that shares its audio (an earlier
    /// split's other part). Join offsets go stale after a cut or a split, so only the parts are returned.
    public func joinedParts(_ meeting: UUID) async throws -> Set<UUID> {
        try await Self.io {
            try disk.db.read { db in
                Set(try String.fetchAll(db, sql: """
                    SELECT j.part FROM recordingJoins j JOIN runs r ON r.id=j.run
                    WHERE r.meeting=?1 OR r.meeting IN (SELECT meeting FROM recordingRanges WHERE origin IN
                        (SELECT origin FROM recordingRanges WHERE meeting=?1))
                    """, arguments: [meeting.uuidString]).compactMap(UUID.init(uuidString:)))
            }
        }
    }

    /// The caller has excluded both IDs and joined any in-flight analysis.
    public func appendRecording(_ part: UUID, to original: UUID, at offsetUS: Int64) async throws {
        guard original != part else { throw MeetingAudioError.invalidRange }
        if try await !hasJoined(part, to: original) {
            let second = try await Self.io {
                try? disk.retryDoneSplitCleanup()
                return try disk.db.read { db in
                    let first = try disk.snapshot(original, in: db)
                    let second = try disk.snapshot(part, in: db)
                    guard first.outcome != .recording, second.outcome != .recording else {
                        throw MeetingAudioError.recordingInProgress
                    }
                    guard first.durationUS == offsetUS, second.hasAudio,
                          second.durationUS <= PCMClock.maximumUS - offsetUS else { throw MeetingAudioError.invalidRange }
                    // Never link into track folders while split/trim cleanup still owns a pending swap.
                    guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [original.uuidString, part.uuidString]) else {
                        throw MeetingAudioError.busy
                    }
                    // Only a fresh continuation can be consumed by the join.
                    guard try Int.fetchOne(db, sql: "SELECT 1 FROM recordingRanges WHERE meeting=? LIMIT 1",
                                           arguments: [part.uuidString]) == nil else { throw MeetingAudioError.invalidRange }
                    return second
                }
            }
            let offset = try PCMClock.frame(offsetUS)
            let end = PCMClock.time(offset + (try PCMClock.frame(second.durationUS)))
            let base = try await analysisRun(for: original)
            var shifts: [Channel: Int] = [:]
            for track in second.tracks {
                let ch = track.channel
                let shift = try await Self.io {
                    try disk.checkTrackDirectory(original, ch)
                    try disk.checkTrackDirectory(part, ch)
                    return try disk.db.read { try MeetingDatabase.nextPartNumber($0, original, ch) }
                }
                shifts[ch] = shift
                let directory = disk.folder(original, ch)
                for file in track.parts {
                    try await Self.io {
                        let start = PCMClock.time(offset + (try PCMClock.frame(file.startUS)))
                        let target = directory.appending(path: PartFile.name(ch, shift + file.number, start))
                        try PartFile.link(file, channel: ch, to: target)
                    }
                }
                try await Self.io { try PartFile.syncDirectory(directory) }
            }
            await closePlayback(for: original)
            try await Self.io { [shifts] in
                try disk.db.write { db in
                    try MeetingDatabase.join(db, base: base, second: second, shifts: shifts, offsetUS: offsetUS, end: end)
                }
            }
        }
        // A retry after the commit only drains the persisted deletion.
        try await deleteMeeting(part)
    }
}

extension MeetingDatabase {
    fileprivate static func join(_ db: Database, base: AnalysisRun, second: StoredRecording,
                                 shifts: [Channel: Int], offsetUS: Int64, end: Int64) throws {
        let id = base.key.meetingID, original = id.uuidString, part = second.id.uuidString
        guard try !hasConflictingJournal(db, meetings: [original, part]),
              let publication = base.publication,
              try String.fetchOne(db, sql: "SELECT id FROM visibleRuns WHERE meeting=?", arguments: [original]) == base.id.uuidString,
              let stoppedAt = try Double.fetchOne(db, sql: "SELECT stoppedAt FROM visibleRuns WHERE meeting=?", arguments: [part]),
              try Int.fetchOne(db, sql: "SELECT 1 FROM runs WHERE meeting IN (?,?) AND status='running'",
                               arguments: [original, part]) == nil else { throw MeetingAudioError.busy }
        let offset = try PCMClock.frame(offsetUS)
        func shifted(_ us: Int64) throws -> Int64 { PCMClock.time(offset + (try PCMClock.frame(us))) }
        for track in second.tracks {
            let channel = track.channel, ch = channel.rawValue
            guard let shift = shifts[channel], try nextPartNumber(db, id, channel) == shift,
                  let position = second.positions.first(where: { $0.channel == channel }),
                  let priorEnd = try Int64.fetchOne(db, sql: """
                    SELECT max(confirmed,coalesce((SELECT max(endUS) FROM gaps WHERE meeting=t.meeting AND channel=t.channel),0))
                    FROM tracks t WHERE meeting=? AND channel=?
                    """, arguments: [original, ch]) else { throw MeetingAudioError.unavailable }
            try addGap(db, id, channel, priorEnd, offsetUS)
            let insert = try db.makeStatement(sql: "INSERT INTO parts(meeting,channel,number,startUS,samples,sha256) VALUES (?,?,?,?,?,?)")
            for file in track.parts {
                try insert.execute(arguments: [original, ch, shift + file.number, try shifted(file.startUS), file.sampleCount, file.sha256])
            }
            let gaps = try Row.fetchAll(db, sql: "SELECT * FROM gaps WHERE meeting=? AND channel=?",
                                        arguments: [part, ch])
            for gap in gaps {
                let number: Int? = gap["unreadablePart"]
                try db.execute(sql: """
                    INSERT INTO gaps(meeting,channel,startUS,endUS,kind,reason,unreadablePart)
                    VALUES (?,?,?,?,?,?,?)
                    """, arguments: [original, ch, try shifted(gap["startUS"]), try shifted(gap["endUS"]),
                                     gap["kind"] as String, gap["reason"] as String?, number.map { $0 + shift }])
            }
            let tail = max(position.confirmedUS, track.gaps.last?.endUS ?? 0)
            try addGap(db, id, channel, try shifted(tail), end)
            try db.execute(sql: """
                UPDATE tracks SET confirmed=?,closed=?,unknownTail=?,stopConfirmed=?,stopped=?,notified=?
                WHERE meeting=? AND channel=?
                """, arguments: [end, position.closed, position.unknownTail, try position.stop.map { try shifted($0.confirmedUS) },
                                 try position.stop.map { try shifted($0.stoppedUS) }, try position.stop.map { try shifted($0.notifiedUS) },
                                 original, ch])
        }
        try db.execute(sql: "UPDATE meetingDevices SET meeting=?,startUS=startUS+? WHERE meeting=? AND role='output'",
                       arguments: [original, offsetUS, part])
        if second.outcome == .partial {
            try db.execute(sql: "UPDATE meetings SET outcome='partial' WHERE id=?", arguments: [original])
        }
        let run = UUID().uuidString
        try db.execute(sql: """
            INSERT INTO runs(id,meeting,stoppedAt,mode,publication,baseRun) VALUES (?,?,?,?,?,?)
            """, arguments: [run, original, stoppedAt, DiarizationMode.recordingDefault.rawValue, publication + 1, base.id.uuidString])
        try db.execute(sql: "INSERT INTO recordingJoins(part,run,offsetUS) VALUES (?,?,?)", arguments: [part, run, offsetUS])
        if let origin = try String.fetchOne(db, sql: "SELECT origin FROM recordingRanges WHERE meeting=? LIMIT 1",
                                            arguments: [original]) {
            // Reserve new source time beyond every sibling and every hidden suffix.
            try db.execute(sql: """
                INSERT INTO recordingRanges(meeting,piece,origin,startUS,endUS,frames)
                SELECT ?,'',?,max(endUS),max(endUS)+?,? FROM recordingRanges WHERE origin=?
                """, arguments: [original, origin, end - offsetUS, try PCMClock.frame(second.durationUS), origin])
            try inheritCutRows(db, from: base.id.uuidString, to: run)
        }
        try db.execute(sql: "INSERT INTO deletedMeetings(id) VALUES (?)", arguments: [part])
        try eraseRows(in: db, meeting: second.id)
    }
}
