import Foundation
import GRDB
import SinceCore

public struct MeetingStore: Sendable {
    package var root: URL { disk.root }
    public var storageRoot: URL { disk.root }
    let disk: MeetingDatabase
    let deadlineClock: any RecordingDeadlineClock
    // S30 calibration: p95 was 191,313 µs across 20 synthetic phrases.
    private static let calibratedTurnLeadUS: Int64 = 200_000
    let turnLeadUS: Int64
    let outputs: PlaybackOutputs
    let levels: PlaybackLevels

    public static func open(in directory: EngineDirectory, continuations: Set<UUID> = []) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), continuations: continuations)
    }

    package static func open(in directory: EngineDirectory, probe: @escaping WriteProbe) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), probe: probe)
    }

    package static func open(in directory: EngineDirectory, deadlineClock: any RecordingDeadlineClock,
                             databaseClock: (any RecordingDeadlineClock)? = nil,
                             probe: @escaping WriteProbe = { _, _ in }) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), deadlineClock: deadlineClock,
                       databaseClock: databaseClock, probe: probe)
    }

    static func open(in directory: EngineDirectory, outputs: PlaybackOutputs, continuations: Set<UUID> = [],
                     turnLeadUS: Int64 = calibratedTurnLeadUS,
                     deadlineClock: any RecordingDeadlineClock = SuspendingClock(),
                     databaseClock: (any RecordingDeadlineClock)? = nil,
                     probe: @escaping WriteProbe = { _, _ in }) async throws -> Self {
        try await io {
            let disk = try MeetingDatabase(root: directory.root, continuations: continuations, clock: databaseClock ?? deadlineClock, probe: probe)
            return Self(disk: disk, deadlineClock: deadlineClock, turnLeadUS: turnLeadUS, outputs: outputs, levels: PlaybackLevels { id, track in
                try await measure(track, id: id, disk: disk)
            })
        }
    }

    static func io<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await ioUninterrupted(work)
    }

    /// Executes catalog work off the caller's executor without aborting if the parent Task is already cancelled.
    /// Used strictly for bounded cleanup (e.g. removing temporary archive m4a files on cancellation).
    static func ioUninterrupted<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        do {
            return try await withCheckedThrowingContinuation { reply in
                DispatchQueue.global(qos: .utility).async { reply.resume(with: Result(catching: work)) }
            }
        }
        catch let error as CancellationError { throw error }
        catch let error as MeetingAudioError { throw error }
        catch let error as POSIXError where error.code == .ENOSPC { throw MeetingAudioError.diskFull }
        catch let error as CocoaError where error.code == .fileWriteOutOfSpace { throw MeetingAudioError.diskFull }
        catch let error as DatabaseError where error.resultCode == .SQLITE_FULL { throw MeetingAudioError.diskFull }
        catch { throw MeetingAudioError.unavailable }
    }

    static func cancellableIO<T: Sendable>(
        _ work: @escaping @Sendable (@escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await Self.io {
                try work { flag.isCancelled }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Release the catalog for a subsequent open. Active recordings must be closed first.
    public func close() async throws {
        await outputs.closeAll()
        await levels.closeAll()
        try await Self.io { try disk.close() }
    }

    public func createRecording(id: UUID = UUID()) async throws -> MeetingRecorder {
        try await Self.io {
            try disk.create(id)
            return MeetingRecorder(id: id, disk: disk, deadlineClock: deadlineClock)
        }
    }

    public func recording(_ id: UUID) async throws -> StoredRecording {
        try await Self.io { try disk.snapshot(id) }
    }

    /// Consume only the interrupted recordings finalized by this catalog open.
    public func takeRecoveredRecordings() -> [StoredRecording] {
        disk.recoveredOnOpen.withLock {
            let recovered = $0
            $0.removeAll()
            return recovered
        }
    }

    /// Interrupted recordings this open couldn't read. They stay unfinished until a later open recovers them.
    public var skippedRecordings: Set<UUID> { disk.skippedOnOpen.withLock { $0 } }

    /// Incomplete audio saves. Processing has its own lifecycle.
    public func unfinishedRecordings() async throws -> [UUID] {
        try await Self.io { try disk.ids("outcome != 'saved'") }
    }

    /// `quarantine: false` for previews before any edit: an unreadable part is skipped, not moved away.
    static func readPart(_ part: AudioPart, id: UUID, channel: Channel, disk: MeetingDatabase,
                         quarantine: Bool = true, packed: PackedTrackSession? = nil) async throws -> [Int16]? {
        try await io {
            do { return try PartFile.samples(part, offset: 0, count: part.sampleCount) }
            catch {
                if !MeetingDatabase.sameFolder(part.file.deletingLastPathComponent(), disk.folder(id, channel)) {
                    // Cleanup may have promoted this staged prefix or trim/restore track into the active folder.
                    let moved = AudioPart(number: part.number, startUS: part.startUS, sampleCount: part.sampleCount,
                                          file: disk.folder(id, channel).appending(path: part.file.lastPathComponent),
                                          sha256: part.sha256)
                    do {
                        guard try PartFile.inspect(moved.file, channel: channel).sha256 == part.sha256 else { return nil }
                        return try PartFile.samples(moved, offset: 0, count: moved.sampleCount)
                    } catch { return nil }
                }
                let session = packed ?? PackedTrackSession(meeting: id, channel: channel, disk: disk)
                if let samples = try session.readPart(part) {
                    return samples
                }
                // A vanished recording folder keeps its catalog rows in case the audio returns.
                guard quarantine, FileManager.default.fileExists(atPath: disk.folder(id, channel).path) else { return nil }
                if try disk.markUnreadable(part, id, channel) { try disk.quarantine(part.file, id) }
                return nil
            }
        }
    }

    static func measure(_ track: AudioTrack, id: UUID, disk: MeetingDatabase, quarantine: Bool = true) async throws -> PlaybackLevel {
        let session = PackedTrackSession(meeting: id, channel: track.channel, disk: disk)
        return try await PlaybackLevel.measure(track) { part in
            try await readPart(part, id: id, channel: track.channel, disk: disk, quarantine: quarantine, packed: session)
        }
    }

    /// Streams bounded chunks of the shared timeline. Known gaps render as digital silence.
    public func render(_ id: UUID, channel: Channel, range: Span,
                       consume: @Sendable ([Int16]) async throws -> Void) async throws {
        let meeting = try await recording(id)
        let track = meeting.tracks.first { $0.channel == channel }!
        try await render(track, meeting: meeting, range: range, consume: consume)
    }

    func render(_ track: AudioTrack, meeting: StoredRecording, range: Span, quarantine: Bool = true,
                        consume: ([Int16]) async throws -> Void) async throws {
        let position = meeting.positions.first { $0.channel == track.channel }!
        let knownEnd = max(position.confirmedUS, track.gaps.last?.endUS ?? 0)
        guard range.endUS <= knownEnd else { throw MeetingAudioError.invalidRange }
        var cursor = try PCMClock.frame(range.startUS)
        var end = try PCMClock.frame(range.endUS)
        // Each cut can round up on its source clock. End a gap-free tail at the last actual sample.
        if let last = track.parts.last, (track.gaps.last?.endUS ?? 0) < knownEnd {
            let pcmEnd = try PCMClock.frame(last.startUS) + Int64(last.sampleCount)
            end = min(end, pcmEnd)
        }
        let packedSession = PackedTrackSession(meeting: meeting.id, channel: track.channel, disk: disk)
        var index = track.parts.partitioningEnd(before: cursor)
        var currentSamples: [Int16]?
        while cursor < end {
            try Task.checkCancellation()
            let limit = min(end, cursor + 8_192)
            if index < track.parts.count {
                let part = track.parts[index]
                let start = try PCMClock.frame(part.startUS)
                if cursor < start {
                    let count = Int(min(limit, start) - cursor)
                    try await consume(Array(repeating: 0, count: count))
                    cursor += Int64(count)
                } else {
                    let partEnd = start + Int64(part.sampleCount)
                    let count = Int(min(limit, partEnd) - cursor)
                    let offset = Int(cursor - start)
                    if currentSamples == nil {
                        currentSamples = try await Self.readPart(part, id: meeting.id, channel: track.channel, disk: disk,
                                                                 quarantine: quarantine, packed: packedSession)
                    }
                    guard let samples = currentSamples else {
                        index += 1
                        continue
                    }
                    try await consume(Array(samples[offset..<offset + count]))
                    cursor += Int64(count)
                    if cursor == partEnd {
                        currentSamples = nil
                        index += 1
                    }
                }
            } else {
                try await consume(Array(repeating: 0, count: Int(limit - cursor)))
                cursor = limit
            }
        }
    }

    /// Compresses a closed meeting's track into AAC-LC 48 kbps 24 kHz mono m4a and verifies it per U9.
    /// Never modifies local `parts`, `gaps`, or WAV files, and never overwrites an intact packed copy
    /// when source WAVs are missing or degraded. Returns `nil` when the track has no parts.
    public func packTrack(_ id: UUID, channel: Channel) async throws -> PackedTrack? {
        try await Self.cancellableIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            let snapshot = try disk.db.read { db -> (recording: StoredRecording, track: AudioTrack, position: TrackPosition, existing: PackedAudio?) in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let recording = try disk.snapshot(id, in: db)
                guard recording.outcome != .recording else { throw MeetingAudioError.recordingInProgress }
                guard let track = recording.tracks.first(where: { $0.channel == channel }),
                      let position = recording.positions.first(where: { $0.channel == channel }) else {
                    throw MeetingAudioError.missingMeeting
                }
                let existing = try MeetingDatabase.packedAudio(db, meeting: id, channel: channel, root: disk.root)
                return (recording, track, position, existing)
            }
            guard !snapshot.track.parts.isEmpty else { return nil }
            let totalFrames = try PackedAudioCodec.trackFrameCount(snapshot.track, position: snapshot.position)
            guard totalFrames > 0 else { return nil }
            let meetingDir = disk.folder(id)
            for url in [meetingDir.deletingLastPathComponent(), meetingDir] {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                    throw MeetingAudioError.unavailable
                }
            }
            guard try MeetingDatabase.hasDirectory(meetingDir) else {
                throw MeetingAudioError.unavailable
            }
            let temporaryName = ".\(channel.rawValue)-\(UUID().uuidString).tmp.m4a"
            let temporary = meetingDir.appending(path: temporaryName)
            let activeKey = MeetingDatabase.ActivePackTemporary(meeting: id, name: temporaryName)
            disk.activePackTemporaries.withLock { _ = $0.insert(activeKey) }
            defer {
                try? FileManager.default.removeItem(at: temporary)
                disk.activePackTemporaries.withLock { _ = $0.remove(activeKey) }
            }
            try disk.cleanStalePackedTemporaries(in: meetingDir, meeting: id, channel: channel)
            func existingIntact(_ existing: PackedAudio?) -> Bool {
                guard let existing, existing.state != .remote else { return false }
                return (try? PackedAudioCodec.verifyIntegrity(
                    file: existing.file,
                    expectedSHA256: existing.sha256,
                    expectedFrames: existing.frames
                )) != nil
            }
            func wouldDegrade(_ existing: PackedAudio, unreadable: Set<Int>) -> Bool {
                snapshot.track.parts.contains { part in
                    unreadable.contains(part.number)
                        && !existing.unreadableParts.contains(part.number)
                        && ((try? PCMClock.frame(part.startUS)).map { $0 + Int64(part.sampleCount) <= existing.frames } ?? false)
                }
            }
            // Distinguish two cases when WAVs are missing or mismatched:
            // (a) Timeline replaced by a peer (`.stale-<channel>` backup present), undownloaded `.remote`
            //     copy with missing/degraded parts, or ZERO WAVs on disk: refuse rather than encoding silence.
            // (b) Own recording with no other copy (`existing == nil`) where at least one WAV exists on disk
            //     and another part was lost/quarantined: allow packing with honest `.unreadable` gaps.
            let fm = FileManager.default
            if (try? MeetingDatabase.hasDirectory(disk.staleAudioFolder(id, channel))) == true {
                throw MeetingAudioError.audioNotDownloaded
            }
            var existingWAVCount = 0
            var missingNumbers = Set<Int>()
            for part in snapshot.track.parts {
                if fm.fileExists(atPath: part.file.path) {
                    existingWAVCount += 1
                    if let inspected = try? PartFile.inspect(part.file, channel: channel) {
                        if inspected.sampleCount != part.sampleCount
                            || inspected.startUS != part.startUS
                            || inspected.number != part.number {
                            // Valid sealed WAV from a pre-replacement timeline — never pack stale parts as silence.
                            throw snapshot.existing?.state == .remote
                                ? MeetingAudioError.audioNotDownloaded
                                : MeetingAudioError.invalidWAV
                        }
                        if let existing = snapshot.existing, existing.state == .remote,
                           inspected.sha256 != part.sha256,
                           !existing.unreadableParts.contains(part.number) {
                            throw MeetingAudioError.audioNotDownloaded
                        }
                    } else if let existing = snapshot.existing, existing.state == .remote,
                              !existing.unreadableParts.contains(part.number) {
                        throw MeetingAudioError.audioNotDownloaded
                    }
                } else {
                    missingNumbers.insert(part.number)
                }
            }
            if existingWAVCount == 0 {
                if let existing = snapshot.existing, existing.state != .remote {
                    throw MeetingAudioError.invalidWAV
                }
                throw MeetingAudioError.audioNotDownloaded
            }
            if let existing = snapshot.existing, existing.state == .remote,
               wouldDegrade(existing, unreadable: missingNumbers) {
                throw MeetingAudioError.audioNotDownloaded
            }
            // Fast check before encoding: if an intact packed copy exists and any WAV it covers is missing,
            // refuse rather than replacing the only surviving audio with silence (even after appendRecording).
            if let existing = snapshot.existing, existingIntact(existing),
               wouldDegrade(existing, unreadable: missingNumbers) {
                throw MeetingAudioError.invalidWAV
            }

            let encoded = try PackedAudioCodec.encode(
                parts: snapshot.track.parts,
                channel: channel,
                totalFrames: totalFrames,
                to: temporary,
                isCancelled: isCancelled
            )
            // Never commit a 100%-silent packed file when zero parts were readable.
            if encoded.unreadablePartNumbers.count == snapshot.track.parts.count {
                throw MeetingAudioError.invalidWAV
            }
            // Never degrade an existing intact packed copy with newly unreadable/missing source WAVs.
            if let existing = snapshot.existing,
               wouldDegrade(existing, unreadable: encoded.unreadablePartNumbers),
               existingIntact(existing) {
                throw MeetingAudioError.invalidWAV
            }
            try PackedAudioCodec.verifyAgainstOriginals(
                file: temporary,
                parts: snapshot.track.parts,
                channel: channel,
                totalFrames: totalFrames,
                unreadablePartNumbers: encoded.unreadablePartNumbers,
                isCancelled: isCancelled
            )
            if isCancelled() { throw CancellationError() }

            let destination = disk.packedFile(id, channel)
            let keepOriginal = !encoded.unreadableGaps.isEmpty
            let unreadablePartsJSON: String? = encoded.unreadablePartNumbers.isEmpty
                ? nil
                : String(decoding: try JSONEncoder().encode(encoded.unreadablePartNumbers.sorted()), as: UTF8.self)
            let expectedParts = snapshot.track.parts.map { ($0.number, $0.startUS, $0.sampleCount, $0.sha256) }

            let audio = try disk.db.write { db -> PackedAudio in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let current = try disk.snapshot(id, in: db)
                guard current.outcome != .recording else { throw MeetingAudioError.recordingInProgress }
                guard let currentTrack = current.tracks.first(where: { $0.channel == channel }) else {
                    throw MeetingAudioError.missingMeeting
                }
                let currentParts = currentTrack.parts.map { ($0.number, $0.startUS, $0.sampleCount, $0.sha256) }
                guard currentParts.count == expectedParts.count,
                      zip(currentParts, expectedParts).allSatisfy({ $0 == $1 }) else {
                    throw MeetingAudioError.busy
                }
                if let currentExisting = try MeetingDatabase.packedAudio(db, meeting: id, channel: channel, root: disk.root),
                   wouldDegrade(currentExisting, unreadable: encoded.unreadablePartNumbers),
                   existingIntact(currentExisting) {
                    throw MeetingAudioError.invalidWAV
                }
                guard rename(temporary.path, destination.path) == 0 else {
                    throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
                }
                try PartFile.syncDirectory(meetingDir)
                try db.execute(sql: """
                    INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                    VALUES (?, ?, ?, ?, NULL, ?, ?, ?)
                    """, arguments: [id.uuidString, channel.rawValue, encoded.sha256, totalFrames,
                                     PackedAudioState.ready.rawValue, keepOriginal ? 1 : 0, unreadablePartsJSON])
                return PackedAudio(
                    meeting: id,
                    channel: channel,
                    file: destination,
                    sha256: encoded.sha256,
                    frames: totalFrames,
                    verifiedAt: nil,
                    state: .ready,
                    keepOriginal: keepOriginal,
                    unreadableParts: encoded.unreadablePartNumbers
                )
            }
            return PackedTrack(audio: audio, unreadableGaps: encoded.unreadableGaps)
        }
    }

    public func packMeeting(_ id: UUID) async throws -> [Channel: PackedTrack] {
        var packed: [Channel: PackedTrack] = [:]
        for ch in [Channel.mic, .remote] {
            if let track = try await packTrack(id, channel: ch) {
                packed[ch] = track
            }
        }
        return packed
    }

    /// Returns the expected shared-timeline frame count for a track with at least one part, or `nil` if empty.
    public func trackFrameCount(for id: UUID, channel: Channel) async throws -> Int64? {
        try await Self.io {
            try disk.db.read { db in
                let recording = try disk.snapshot(id, in: db)
                guard let track = recording.tracks.first(where: { $0.channel == channel }),
                      let position = recording.positions.first(where: { $0.channel == channel }),
                      !track.parts.isEmpty else {
                    return nil
                }
                let frames = try PackedAudioCodec.trackFrameCount(track, position: position)
                return frames > 0 ? frames : nil
            }
        }
    }

    /// Returns an existing intact local packed track if it matches the current track frame count,
    /// avoiding redundant re-encoding (U16). Packs the track on demand if missing or outdated.
    public func ensurePackedTrack(_ id: UUID, channel: Channel) async throws -> PackedAudio? {
        let existing: PackedAudio? = try await Self.io {
            let state = try disk.db.read { db -> (recording: StoredRecording, track: AudioTrack, position: TrackPosition, packed: PackedAudio?) in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                let recording = try disk.snapshot(id, in: db)
                guard recording.outcome != .recording else { throw MeetingAudioError.recordingInProgress }
                guard let track = recording.tracks.first(where: { $0.channel == channel }),
                      let position = recording.positions.first(where: { $0.channel == channel }) else {
                    throw MeetingAudioError.missingMeeting
                }
                let packed = try MeetingDatabase.packedAudio(db, meeting: id, channel: channel, root: disk.root)
                return (recording, track, position, packed)
            }
            guard !state.track.parts.isEmpty else { return nil }
            let totalFrames = try PackedAudioCodec.trackFrameCount(state.track, position: state.position)
            guard totalFrames > 0 else { return nil }
            if let packed = state.packed,
               packed.state != .remote,
               packed.frames == totalFrames,
               (try? PartFile.digestFile(packed.file)) == packed.sha256 {
                return packed
            }
            return nil
        }
        if let existing { return existing }
        return try await packTrack(id, channel: channel)?.audio
    }

    /// Records `verifiedAt` for a local packed track after server readback SHA-256 verification (U10).
    public func markPackedAudioVerified(_ id: UUID, channel: Channel, sha256: String, at date: Date = Date()) async throws {
        let normalized = sha256.lowercased()
        guard normalized.count == 64, normalized.allSatisfy({ $0.isHexDigit }) else {
            throw MeetingAudioError.invalidPackedAudio
        }
        try await Self.io {
            try disk.db.write { db in
                guard let existing = try MeetingDatabase.packedAudio(db, meeting: id, channel: channel, root: disk.root),
                      existing.state != .remote,
                      existing.sha256.lowercased() == normalized else {
                    throw MeetingAudioError.invalidPackedAudio
                }
                try db.execute(sql: """
                    UPDATE packedAudio
                    SET verifiedAt = ?
                    WHERE meeting = ? AND channel = ? AND sha256 = ? AND state != 'remote'
                    """, arguments: [date.timeIntervalSince1970, id.uuidString, channel.rawValue, existing.sha256])
            }
        }
    }

    /// Clears `verifiedAt` across all packed tracks (e.g. after iCloud encrypted data reset, U14).
    public func clearAllPackedAudioVerifications() async throws {
        try await Self.io {
            try disk.db.write { db in
                if try db.tableExists("packedAudio") {
                    try db.execute(sql: "UPDATE packedAudio SET verifiedAt = NULL WHERE verifiedAt IS NOT NULL")
                }
            }
        }
    }

    /// Atomically verifies and installs a downloaded packed m4a file for `channel` (U10, U11, AC1, AC2).
    /// Copies into a hidden temporary file in the meeting folder, fsyncs, verifies SHA-256 and full AAC
    /// frame decode, renames into place, and marks `packedAudio` as `.ready`.
    /// Never writes or replaces the destination file or updates `packedAudio` if verification fails.
    public func installDownloadedPackedAudio(
        _ id: UUID,
        channel: Channel,
        from sourceFile: URL,
        expectedSHA256: String,
        expectedFrames: Int64
    ) async throws -> PackedAudio {
        let normalizedSHA = expectedSHA256.lowercased()
        guard expectedFrames > 0,
              normalizedSHA.count == 64,
              normalizedSHA.allSatisfy({ $0.isHexDigit }) else {
            throw MeetingAudioError.invalidPackedAudio
        }
        let installed: PackedAudio = try await Self.cancellableIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }

            try disk.db.read { db in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [id.uuidString]) else {
                    throw MeetingAudioError.missingMeeting
                }
                guard outcome != "recording" else { throw MeetingAudioError.recordingInProgress }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM tracks WHERE meeting=? AND channel=?",
                                       arguments: [id.uuidString, channel.rawValue]) != nil else {
                    throw MeetingAudioError.missingMeeting
                }
            }

            let meetingDir = disk.folder(id)
            let meetingsRoot = meetingDir.deletingLastPathComponent()
            for url in [meetingsRoot, meetingDir] {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                    throw MeetingAudioError.unavailable
                }
            }
            let createdDir = !(try MeetingDatabase.hasDirectory(meetingDir))
            if createdDir {
                try FileManager.default.createDirectory(at: meetingDir, withIntermediateDirectories: true)
                try PartFile.syncDirectory(meetingsRoot)
            }

            let temporaryName = ".\(channel.rawValue)-\(UUID().uuidString).tmp.m4a"
            let temporary = meetingDir.appending(path: temporaryName)
            let activeKey = MeetingDatabase.ActivePackTemporary(meeting: id, name: temporaryName)
            disk.activePackTemporaries.withLock { _ = $0.insert(activeKey) }
            defer {
                try? FileManager.default.removeItem(at: temporary)
                disk.activePackTemporaries.withLock { _ = $0.remove(activeKey) }
            }
            try disk.cleanStalePackedTemporaries(in: meetingDir, meeting: id, channel: channel)

            try Self.copyRegularFileDurably(from: sourceFile, to: temporary, isCancelled: isCancelled)
            try PackedAudioCodec.verifyIntegrity(
                file: temporary,
                expectedSHA256: normalizedSHA,
                expectedFrames: expectedFrames,
                isCancelled: isCancelled
            )
            if isCancelled() { throw CancellationError() }

            let destination = disk.packedFile(id, channel)
            let (installedAudio, shouldCleanStaleWAVDir) = try disk.db.write { db -> (PackedAudio, Bool) in
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString]) else {
                    throw MeetingAudioError.busy
                }
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [id.uuidString]) else {
                    throw MeetingAudioError.missingMeeting
                }
                guard outcome != "recording" else { throw MeetingAudioError.recordingInProgress }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM tracks WHERE meeting=? AND channel=?",
                                       arguments: [id.uuidString, channel.rawValue]) != nil else {
                    throw MeetingAudioError.missingMeeting
                }
                guard rename(temporary.path, destination.path) == 0 else {
                    throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
                }
                try PartFile.syncDirectory(meetingDir)
                try db.execute(sql: """
                    INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal, unreadableParts)
                    VALUES (?, ?, ?, ?, NULL, ?, 0, NULL)
                    """, arguments: [id.uuidString, channel.rawValue, normalizedSHA, expectedFrames, PackedAudioState.ready.rawValue])
                let wavDir = disk.folder(id, channel)
                var staleWAVDir = false
                if try MeetingDatabase.hasDirectory(wavDir) {
                    let rec = try disk.snapshot(id, in: db)
                    let parts = rec.tracks.first(where: { $0.channel == channel })?.parts ?? []
                    let allMatch = !parts.isEmpty && parts.allSatisfy { part in
                        guard let inspected = try? PartFile.inspect(part.file, channel: channel) else { return false }
                        return inspected.sha256 == part.sha256 && inspected.sampleCount == part.sampleCount
                    }
                    staleWAVDir = !allMatch
                }
                return (
                    PackedAudio(
                        meeting: id,
                        channel: channel,
                        file: destination,
                        sha256: normalizedSHA,
                        frames: expectedFrames,
                        verifiedAt: nil,
                        state: .ready,
                        keepOriginal: false
                    ),
                    staleWAVDir
                )
            }
            // Only remove stale backup / mismatched WAV directories AFTER the replacement m4a is written,
            // verified, renamed into place, AND committed in SQLite.
            var removedStale = false
            let staleDir = disk.staleAudioFolder(id, channel)
            if (try? MeetingDatabase.hasDirectory(staleDir)) == true {
                try? FileManager.default.removeItem(at: staleDir)
                removedStale = true
            }
            if shouldCleanStaleWAVDir {
                let wavDir = disk.folder(id, channel)
                if (try? MeetingDatabase.hasDirectory(wavDir)) == true {
                    try? FileManager.default.removeItem(at: wavDir)
                    removedStale = true
                }
            }
            if removedStale {
                try? PartFile.syncDirectory(meetingDir)
            }
            return installedAudio
        }
        await levels.close(id, channel: channel)
        return installed
    }

    private static func copyRegularFileDurably(
        from source: URL,
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws {
        guard source.isFileURL else { throw MeetingAudioError.invalidPackedAudio }
        if isCancelled() { throw CancellationError() }
        var srcInfo = stat()
        guard lstat(source.path, &srcInfo) == 0, (srcInfo.st_mode & S_IFMT) == S_IFREG else {
            throw MeetingAudioError.invalidPackedAudio
        }
        // Fast path on APFS: zero-extra-space clonefile avoids duplicating large m4a bytes on disk.
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0 {
            _ = chmod(destination.path, 0o600)
            let dstFD = Darwin.open(destination.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard dstFD >= 0 else { throw MeetingAudioError.unavailable }
            defer { Darwin.close(dstFD) }
            guard fcntl(dstFD, F_FULLFSYNC) == 0 else {
                throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
            }
            return
        }
        let srcFD = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard srcFD >= 0 else {
            if errno == ELOOP { throw MeetingAudioError.invalidPackedAudio }
            throw MeetingAudioError.unavailable
        }
        defer { Darwin.close(srcFD) }
        var info = stat()
        guard fstat(srcFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw MeetingAudioError.invalidPackedAudio
        }
        let dstFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else {
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }
        var closedDst = false
        defer { if !closedDst { Darwin.close(dstFD) } }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if isCancelled() { throw CancellationError() }
            let readCount = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(srcFD, raw.baseAddress!, raw.count)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw MeetingAudioError.unavailable
            }
            if readCount == 0 { break }
            var offset = 0
            while offset < readCount {
                if isCancelled() { throw CancellationError() }
                let written = buffer.withUnsafeBytes { raw in
                    Darwin.write(dstFD, raw.baseAddress!.advanced(by: offset), readCount - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
                }
                offset += written
            }
        }
        guard fcntl(dstFD, F_FULLFSYNC) == 0 else {
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }
        guard Darwin.close(dstFD) == 0 else {
            closedDst = true
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }
        closedDst = true
    }

    public func packedAudio(for id: UUID, channel: Channel) async throws -> PackedAudio? {
        try await Self.io { try disk.packedAudio(id, channel) }
    }

    /// Clears `packedAudio.verifiedAt` for the given meetings so the 7-day original-removal
    /// countdown restarts from zero (e.g. after an iCloud encrypted data key reset, U14).
    /// Never deletes or alters audio files or meeting rows.
    public func clearPackedAudioVerification(for meetingIDs: [UUID]) async throws {
        guard !meetingIDs.isEmpty else { return }
        try await Self.io {
            try disk.db.write { db in
                guard try db.tableExists("packedAudio") else { return }
                for id in meetingIDs {
                    try db.execute(
                        sql: "UPDATE packedAudio SET verifiedAt = NULL WHERE meeting = ?",
                        arguments: [id.uuidString]
                    )
                }
            }
        }
    }

    /// Verifies the stored packed m4a file against its recorded SHA-256 and exact frame count.
    public func verifyPackedAudio(_ id: UUID, channel: Channel) async throws {
        try await Self.io {
            guard let packed = try disk.packedAudio(id, channel) else {
                throw MeetingAudioError.invalidPackedAudio
            }
            guard packed.state != .remote else {
                throw MeetingAudioError.audioNotDownloaded
            }
            try PackedAudioCodec.verifyIntegrity(
                file: packed.file,
                expectedSHA256: packed.sha256,
                expectedFrames: packed.frames
            )
        }
    }

    /// Returns closed meetings whose published run references `externalID` as a speaker or voice name.
    public func meetingsReferencing(externalID: String) async throws -> [UUID] {
        try await Self.io {
            try disk.db.read { db in
                let rows = try String.fetchAll(db, sql: """
                    SELECT DISTINCT r.meeting
                    FROM visibleRuns r
                    JOIN meetings m ON m.id = r.meeting
                    WHERE m.outcome != 'recording'
                      AND r.meeting NOT IN (SELECT id FROM deletedMeetings)
                      AND (
                          EXISTS (SELECT 1 FROM people p WHERE p.meeting = r.meeting AND p.externalID = ?)
                          OR EXISTS (SELECT 1 FROM voiceNames v WHERE v.run = r.id AND v.externalID = ?)
                      )
                    ORDER BY r.meeting
                    """, arguments: [externalID, externalID])
                return rows.compactMap(UUID.init(uuidString:))
            }
        }
    }

    /// Returns the stored recording-side speaker names (`people`) and recognized voice `externalID`s
    /// (`voiceNames`) on the meeting's visible published run for `recordingID`.
    public func recordingSpeakerBaseline(for recordingID: UUID) async throws -> (names: [String: String], voiceNameIDs: Set<String>) {
        try await Self.io {
            try disk.db.read { db in
                var names: [String: String] = [:]
                for row in try Row.fetchAll(db, sql: """
                    SELECT externalID, name FROM people
                    WHERE meeting = ? AND externalID IS NOT NULL AND externalID <> ''
                    ORDER BY rowid
                    """, arguments: [recordingID.uuidString]) {
                    if let ext: String = row["externalID"], let name: String = row["name"] {
                        names[ext] = name
                    }
                }
                let voiceNameIDs = Set(try String.fetchAll(db, sql: """
                    SELECT DISTINCT v.externalID FROM voiceNames v
                    JOIN visibleRuns r ON r.id = v.run
                    WHERE r.meeting = ?
                    """, arguments: [recordingID.uuidString]))
                return (names, voiceNameIDs)
            }
        }
    }

    /// Registers a track whose packed m4a lives remotely and has not been downloaded yet.
    public func registerRemotePackedAudio(_ id: UUID, channel: Channel, sha256: String, frames: Int64) async throws -> PackedAudio {
        try await Self.io {
            guard frames > 0, sha256.count == 64, sha256.allSatisfy({ $0.isHexDigit }) else {
                throw MeetingAudioError.invalidPackedAudio
            }
            return try disk.db.write { db in
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [id.uuidString]) else {
                    throw MeetingAudioError.missingMeeting
                }
                guard outcome != "recording" else { throw MeetingAudioError.recordingInProgress }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state, keepOriginal)
                    VALUES (?, ?, ?, ?, NULL, ?, 0)
                    """, arguments: [id.uuidString, channel.rawValue, sha256.lowercased(), frames, PackedAudioState.remote.rawValue])
                return PackedAudio(
                    meeting: id,
                    channel: channel,
                    file: disk.packedFile(id, channel),
                    sha256: sha256.lowercased(),
                    frames: frames,
                    verifiedAt: nil,
                    state: .remote,
                    keepOriginal: false
                )
            }
        }
    }

    public struct ArchiveAudioEstimate: Equatable, Sendable {
        public let channels: [Channel]
        public let estimatedBytes: Int64
        public let hasLocalFolder: Bool

        public init(channels: [Channel], estimatedBytes: Int64, hasLocalFolder: Bool) {
            self.channels = channels
            self.estimatedBytes = estimatedBytes
            self.hasLocalFolder = hasLocalFolder
        }
    }

    /// True if a split/trim/restore/merge/expiry journal conflicts with reading or packing `id` (U6).
    public func hasConflictingJournal(for id: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try MeetingDatabase.hasConflictingJournal(db, meetings: [id.uuidString])
            }
        }
    }

    /// True if any transcription/diarization attempt is currently executing in the catalog (U4).
    public func hasActiveProcessing() async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM attempts WHERE outcome IS NULL LIMIT 1") != nil
            }
        }
    }

    /// Pure SQLite check (zero WAV reads) confirming `id` is a closed, completed, non-synthetic,
    /// non-deleted local recording without a conflicting edit journal (U1, U6).
    public func isArchiveEligible(_ id: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                let key = id.uuidString
                guard try !MeetingDatabase.hasConflictingJournal(db, meetings: [key]) else { return false }
                guard let outcome = try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [key]),
                      outcome != "recording" else { return false }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM deletedMeetings WHERE id=?", arguments: [key]) == nil else {
                    return false
                }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=?", arguments: [key]) == nil else {
                    return false
                }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM visibleRuns WHERE meeting=? AND status='complete'",
                                       arguments: [key]) != nil else {
                    return false
                }
                return true
            }
        }
    }

    /// Estimates the compressed M4A size (48 kbps AAC-LC + container margin) for one archive meeting
    /// using SQLite metadata only (zero WAV reads, U3).
    public func archiveAudioEstimate(for id: UUID) async throws -> ArchiveAudioEstimate {
        try await Self.io {
            let folderExists = FileManager.default.fileExists(atPath: disk.folder(id).path)
            let (channels, estimatedBytes) = try disk.db.read { db -> ([Channel], Int64) in
                let recording = try disk.snapshot(id, in: db)
                var activeChannels: [Channel] = []
                var totalEstimated: Int64 = 0
                for ch in [Channel.mic, .remote] {
                    guard let track = recording.tracks.first(where: { $0.channel == ch }),
                          let position = recording.positions.first(where: { $0.channel == ch }),
                          !track.parts.isEmpty else {
                        continue
                    }
                    let frames = try PackedAudioCodec.trackFrameCount(track, position: position)
                    guard frames > 0 else { continue }
                    activeChannels.append(ch)
                    // 48 kbps = 6,000 B/s at 24 kHz = 1 byte per 4 frames, plus 10% VBR/container margin + 64 KiB framing.
                    let payload = (frames + 3) / 4
                    let trackEstimate = payload + (payload / 10) + 65_536
                    totalEstimated += trackEstimate
                }
                return (activeChannels, totalEstimated)
            }
            return ArchiveAudioEstimate(
                channels: channels,
                estimatedBytes: folderExists ? estimatedBytes : 0,
                hasLocalFolder: folderExists
            )
        }
    }

    /// Checks whether `channel` has at least one intact readable WAV part file on disk (U5).
    /// Read-only: never mutates `recordings.sqlite` or quarantines damaged files.
    public func hasReadableAudioParts(for id: UUID, channel: Channel) async throws -> Bool {
        try await Self.io {
            let meetingDir = disk.folder(id)
            guard (try? MeetingDatabase.hasDirectory(meetingDir)) == true else { return false }
            let recording = try disk.snapshot(id)
            guard let track = recording.tracks.first(where: { $0.channel == channel }),
                  !track.parts.isEmpty else {
                return false
            }
            for part in track.parts {
                if let inspected = try? PartFile.inspect(part.file, channel: channel),
                   inspected.sha256 == part.sha256,
                   inspected.sampleCount == part.sampleCount {
                    return true
                }
            }
            return false
        }
    }

    /// Pure SQLite query returning meeting IDs that currently have a local `ready` packed M4A row.
    public func meetingsWithReadyPackedAudio() async throws -> [UUID] {
        try await Self.io {
            try disk.db.read { db in
                guard try db.tableExists("packedAudio") else { return [] }
                return try String.fetchAll(db, sql: """
                    SELECT DISTINCT meeting FROM packedAudio WHERE state = 'ready'
                    """).compactMap(UUID.init(uuidString:))
            }
        }
    }

    /// Returns meeting IDs that either have a `ready` `packedAudio` row OR still have a local
    /// compressed `.m4a` / stale `.tmp.m4a` file on disk in `Meetings/<id>/` (e.g. after a crash
    /// between updating `packedAudio` to `remote`/deleting the row and removing the file).
    /// Performs only shallow directory checks and never reads original WAV files.
    public func meetingsWithLocalPackedAudioFiles() async throws -> [UUID] {
        try await Self.io {
            var found = Set<UUID>()
            let readyIDs = try disk.db.read { db -> [UUID] in
                guard try db.tableExists("packedAudio") else { return [] }
                return try String.fetchAll(db, sql: """
                    SELECT DISTINCT meeting FROM packedAudio WHERE state = 'ready'
                    """).compactMap(UUID.init(uuidString:))
            }
            found.formUnion(readyIDs)

            let meetingsDir = disk.root.appending(path: "Meetings")
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: meetingsDir.path)) == nil,
               (try? MeetingDatabase.hasDirectory(meetingsDir)) == true,
               let folders = try? FileManager.default.contentsOfDirectory(
                   at: meetingsDir,
                   includingPropertiesForKeys: nil,
                   options: []
               ) {
                let packedNames: Set<String> = [
                    "\(Channel.mic.rawValue).m4a",
                    "\(Channel.remote.rawValue).m4a"
                ]
                for folder in folders {
                    guard let id = UUID(uuidString: folder.lastPathComponent), !found.contains(id) else { continue }
                    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil else { continue }
                    var folderStat = stat()
                    guard lstat(folder.path, &folderStat) == 0, (folderStat.st_mode & S_IFMT) == S_IFDIR else { continue }
                    guard let entries = try? FileManager.default.contentsOfDirectory(
                        at: folder,
                        includingPropertiesForKeys: nil,
                        options: []
                    ) else { continue }
                    for entry in entries {
                        let name = entry.lastPathComponent
                        guard packedNames.contains(name)
                            || MeetingDatabase.isTemporaryPackedFile(name, channel: .mic)
                            || MeetingDatabase.isTemporaryPackedFile(name, channel: .remote) else {
                            continue
                        }
                        var entryStat = stat()
                        if lstat(entry.path, &entryStat) == 0, (entryStat.st_mode & S_IFMT) == S_IFREG {
                            found.insert(id)
                            break
                        }
                    }
                }
            }
            return Array(found)
        }
    }

    /// Checks only the supplied archive meeting IDs for leftover local `.m4a` / `.tmp.m4a` files
    /// or `ready` `packedAudio` rows. Evicts `<ch>.m4a` only on channels that still have original WAVs
    /// on disk (so a peer-trimmed or WAV-deleted archive meeting never loses its sole local `.m4a` copy),
    /// while still cleaning any stale `.tmp.m4a` temporary files.
    public func sweepStaleArchivePackedAudio(
        for archiveMeetingIDs: [UUID],
        includeDirectoryScan: Bool = true
    ) async throws {
        guard !archiveMeetingIDs.isEmpty else { return }
        try await Self.io {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }

            var readyChannelsByMeeting: [UUID: Set<Channel>] = [:]
            try disk.db.read { db in
                guard try db.tableExists("packedAudio") else { return }
                let chunkSize = 500
                var start = 0
                while start < archiveMeetingIDs.count {
                    let end = min(start + chunkSize, archiveMeetingIDs.count)
                    let batch = Array(archiveMeetingIDs[start..<end])
                    start = end
                    let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT meeting, channel FROM packedAudio
                        WHERE state = 'ready' AND meeting IN (\(placeholders))
                        """, arguments: StatementArguments(batch.map(\.uuidString)))
                    for row in rows {
                        if let raw: String = row["meeting"],
                           let uuid = UUID(uuidString: raw),
                           let rawCh: String = row["channel"],
                           let ch = Channel(rawValue: rawCh) {
                            readyChannelsByMeeting[uuid, default: []].insert(ch)
                        }
                    }
                }
            }

            let meetingsRoot = disk.root.appending(path: "Meetings")
            let safeRoot = (try? FileManager.default.destinationOfSymbolicLink(atPath: meetingsRoot.path)) == nil
                && (try? MeetingDatabase.hasDirectory(meetingsRoot)) == true

            let packedNames: [String: Channel] = [
                "\(Channel.mic.rawValue).m4a": .mic,
                "\(Channel.remote.rawValue).m4a": .remote
            ]
            var candidates: [(id: UUID, m4aChannels: Set<Channel>, tmpChannels: Set<Channel>)] = []
            for id in archiveMeetingIDs {
                var m4aChannels = readyChannelsByMeeting[id] ?? []
                var tmpChannels = Set<Channel>()
                if safeRoot {
                    let folder = disk.folder(id)
                    if (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil {
                        var folderStat = stat()
                        if lstat(folder.path, &folderStat) == 0, (folderStat.st_mode & S_IFMT) == S_IFDIR {
                            if includeDirectoryScan {
                                if let entries = try? FileManager.default.contentsOfDirectory(
                                    at: folder,
                                    includingPropertiesForKeys: nil,
                                    options: []
                                ) {
                                    for entry in entries {
                                        let name = entry.lastPathComponent
                                        if let ch = packedNames[name], !m4aChannels.contains(ch) {
                                            var entryStat = stat()
                                            if lstat(entry.path, &entryStat) == 0, (entryStat.st_mode & S_IFMT) == S_IFREG {
                                                m4aChannels.insert(ch)
                                            }
                                        } else {
                                            for ch in [Channel.mic, .remote] {
                                                if MeetingDatabase.isTemporaryPackedFile(name, channel: ch) {
                                                    var entryStat = stat()
                                                    if lstat(entry.path, &entryStat) == 0, (entryStat.st_mode & S_IFMT) == S_IFREG {
                                                        tmpChannels.insert(ch)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            } else {
                                for ch in [Channel.mic, .remote] where !m4aChannels.contains(ch) {
                                    let file = disk.packedFile(id, ch)
                                    var entryStat = stat()
                                    if lstat(file.path, &entryStat) == 0, (entryStat.st_mode & S_IFMT) == S_IFREG {
                                        m4aChannels.insert(ch)
                                    }
                                }
                            }
                        }
                    }
                }
                if !m4aChannels.isEmpty || !tmpChannels.isEmpty {
                    candidates.append((id: id, m4aChannels: m4aChannels, tmpChannels: tmpChannels))
                }
            }
            guard !candidates.isEmpty else { return }

            let fm = FileManager.default
            for candidate in candidates {
                let id = candidate.id
                let meetingDir = disk.folder(id)
                var safeDir = safeRoot
                if safeDir, (try? FileManager.default.destinationOfSymbolicLink(atPath: meetingDir.path)) != nil {
                    safeDir = false
                }
                // Only evict `<ch>.m4a` when original WAVs still exist on disk for that channel.
                var evictableChannels: [Channel] = []
                if !candidate.m4aChannels.isEmpty,
                   let recording = try? disk.snapshot(id) {
                    for ch in [Channel.mic, .remote] where candidate.m4aChannels.contains(ch) {
                        if let track = recording.tracks.first(where: { $0.channel == ch }),
                           !track.parts.isEmpty,
                           track.parts.contains(where: { Self.partFileMatchesSizeOnDisk($0) }) {
                            evictableChannels.append(ch)
                        }
                    }
                }
                let tmpOnlyChannels = candidate.tmpChannels.subtracting(evictableChannels)

                if safeDir, (try? MeetingDatabase.hasDirectory(meetingDir)) == true {
                    var removed = false
                    for ch in evictableChannels {
                        let file = disk.packedFile(id, ch)
                        var info = stat()
                        if lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                            do {
                                try fm.removeItem(at: file)
                                removed = true
                            } catch CocoaError.fileNoSuchFile {}
                        }
                        try? disk.cleanStalePackedTemporaries(in: meetingDir, meeting: id, channel: ch)
                    }
                    for ch in tmpOnlyChannels {
                        try? disk.cleanStalePackedTemporaries(in: meetingDir, meeting: id, channel: ch)
                    }
                    if removed {
                        try? PartFile.syncDirectory(meetingDir)
                    }
                }
                if !evictableChannels.isEmpty {
                    try disk.db.write { db in
                        guard try db.tableExists("packedAudio") else { return }
                        for ch in evictableChannels {
                            try db.execute(sql: """
                                UPDATE packedAudio
                                SET state = 'remote'
                                WHERE meeting = ? AND channel = ? AND state = 'ready'
                                """, arguments: [id.uuidString, ch.rawValue])
                        }
                    }
                }
            }
        }
    }

    /// Removes local packed `.m4a` files for an archive meeting without ever touching original WAVs (U2, U7, AC3).
    /// Removes files BEFORE committing the SQLite state transition so a crash at any point leaves
    /// `state = 'ready'` discoverable by the startup sweep with zero orphaned `.m4a` files.
    /// Runs to completion even if the caller's Task was cancelled.
    public func evictArchivePackedAudio(
        _ id: UUID,
        channels: [Channel] = [.mic, .remote],
        markRemote: Bool
    ) async throws {
        try await Self.ioUninterrupted {
            guard let lease = disk.duplicateLease() else { throw MeetingAudioError.closed }
            defer { try? lease.close() }
            // Step 1: Identify channels eligible for local m4a removal (only `ready`, or `remote` on crash cleanup).
            let removableChannels: [Channel] = try disk.db.read { db in
                guard try db.tableExists("packedAudio") else { return channels }
                return try channels.filter { ch in
                    guard let packed = try MeetingDatabase.packedAudio(db, meeting: id, channel: ch, root: disk.root) else {
                        return true
                    }
                    return packed.state == .ready || (markRemote && packed.state == .remote)
                }
            }
            // Step 2: Remove `.m4a` and stale `.tmp.m4a` files FIRST, then fsync directory.
            let meetingDir = disk.folder(id)
            var safeDir = true
            for url in [meetingDir.deletingLastPathComponent(), meetingDir] {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                    safeDir = false
                    break
                }
            }
            if safeDir, (try? MeetingDatabase.hasDirectory(meetingDir)) == true {
                let fm = FileManager.default
                var removed = false
                for ch in removableChannels {
                    let file = disk.packedFile(id, ch)
                    var info = stat()
                    if lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                        do {
                            try fm.removeItem(at: file)
                            removed = true
                        } catch CocoaError.fileNoSuchFile {}
                    }
                    try? disk.cleanStalePackedTemporaries(in: meetingDir, meeting: id, channel: ch)
                }
                if removed {
                    try? PartFile.syncDirectory(meetingDir)
                }
            }
            // Step 3: Commit DB state transition AFTER file removal so a mid-eviction crash stays retryable.
            try disk.db.write { db in
                guard try db.tableExists("packedAudio") else { return }
                for ch in channels {
                    if markRemote {
                        try db.execute(sql: """
                            UPDATE packedAudio
                            SET state = 'remote'
                            WHERE meeting = ? AND channel = ? AND state = 'ready'
                            """, arguments: [id.uuidString, ch.rawValue])
                    } else {
                        try db.execute(sql: """
                            DELETE FROM packedAudio
                            WHERE meeting = ? AND channel = ? AND state = 'ready'
                            """, arguments: [id.uuidString, ch.rawValue])
                    }
                }
            }
        }
    }

    public func samples(_ id: UUID, channel: Channel, range: Span) async throws -> [Int16] {
        let buffer = SampleCollector()
        try await render(id, channel: channel, range: range) { await buffer.append($0) }
        return await buffer.samples
    }

    /// Keep the output running until this listener leaves the meeting.
    @discardableResult
    public func openPlayback(for meeting: UUID, outputDeviceID: UInt32? = nil) async throws -> UUID {
        try await outputs.open(meeting, outputDeviceID: outputDeviceID)
    }

    public func closePlayback(for meeting: UUID, listener: UUID) async {
        if await outputs.close(meeting, listener: listener) { await levels.close(meeting) }
    }

    /// End the playback lifetime of this meeting, including before a transcript exists.
    public func closePlayback(for meeting: UUID) async {
        _ = await outputs.close(meeting, listener: nil)
        await levels.close(meeting)
    }

    func playbackSamples(_ id: UUID, channel: Channel, range: Span,
                         consume: ([Float]) async throws -> Void) async throws {
        let meeting = try await recording(id)
        let track = meeting.tracks.first { $0.channel == channel }!
        let level = meeting.outcome == .recording
            ? try await Self.measure(track, id: id, disk: disk)
            : try await levels.level(for: id, track: track)
        var limiter = PlaybackLimiter(gain: level.gain)
        try await render(track, meeting: meeting, range: range) { samples in
            let output = limiter.process(samples)
            if !output.isEmpty { try await consume(output) }
        }
        let tail = limiter.process([], final: true)
        if !tail.isEmpty { try await consume(tail) }
    }

    public func play(_ id: UUID, channel: Channel, range: Span, outputDeviceID: UInt32? = nil) async throws {
        let request = try await outputs.begin(id, outputDeviceID: outputDeviceID)
        do {
            try await playbackSamples(id, channel: channel, range: range) { try await outputs.enqueue($0, for: request) }
            try await outputs.finish(request)
        } catch {
            await outputs.end(request)
            throw error
        }
    }
}

private actor SampleCollector {
    var samples: [Int16] = []
    func append(_ chunk: [Int16]) { samples.append(contentsOf: chunk) }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

private extension Array where Element == AudioPart {
    func partitioningEnd(before frame: Int64) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = low + (high - low) / 2
            let start = (self[mid].startUS * 3 + 124) / 125
            if start + Int64(self[mid].sampleCount) <= frame { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
