import Foundation
import GRDB
import WhisprCore

public struct MeetingStore: Sendable {
    package var root: URL { disk.root }
    let disk: MeetingDatabase
    let deadlineClock: any RecordingDeadlineClock
    // S30 calibration: p95 was 191,313 µs across 20 synthetic phrases.
    private static let calibratedTurnLeadUS: Int64 = 200_000
    let turnLeadUS: Int64
    let outputs: PlaybackOutputs
    let levels: PlaybackLevels

    public static func open(in directory: LocalCallsDirectory, continuations: Set<UUID> = []) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), continuations: continuations)
    }

    package static func open(in directory: LocalCallsDirectory, probe: @escaping WriteProbe) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), probe: probe)
    }

    package static func open(in directory: LocalCallsDirectory, deadlineClock: any RecordingDeadlineClock,
                             databaseClock: (any RecordingDeadlineClock)? = nil,
                             probe: @escaping WriteProbe = { _, _ in }) async throws -> Self {
        try await open(in: directory, outputs: PlaybackOutputs(), deadlineClock: deadlineClock,
                       databaseClock: databaseClock, probe: probe)
    }

    static func open(in directory: LocalCallsDirectory, outputs: PlaybackOutputs, continuations: Set<UUID> = [],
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
        do {
            return try await withCheckedThrowingContinuation { reply in
                DispatchQueue.global(qos: .utility).async { reply.resume(with: Result(catching: work)) }
            }
        }
        catch let error as MeetingAudioError { throw error }
        catch let error as POSIXError where error.code == .ENOSPC { throw MeetingAudioError.diskFull }
        catch let error as CocoaError where error.code == .fileWriteOutOfSpace { throw MeetingAudioError.diskFull }
        catch let error as DatabaseError where error.resultCode == .SQLITE_FULL { throw MeetingAudioError.diskFull }
        catch { throw MeetingAudioError.unavailable }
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
                         quarantine: Bool = true) async throws -> [Int16]? {
        try await io {
            do { return try PartFile.samples(part, offset: 0, count: part.sampleCount) }
            catch {
                if part.file.deletingLastPathComponent().standardizedFileURL != disk.folder(id, channel).standardizedFileURL {
                    // Cleanup may have promoted this staged prefix or trim/restore track into the active folder.
                    let moved = AudioPart(number: part.number, startUS: part.startUS, sampleCount: part.sampleCount,
                                          file: disk.folder(id, channel).appending(path: part.file.lastPathComponent),
                                          sha256: part.sha256)
                    do {
                        guard try PartFile.inspect(moved.file, channel: channel).sha256 == part.sha256 else { return nil }
                        return try PartFile.samples(moved, offset: 0, count: moved.sampleCount)
                    } catch { return nil }
                }
                // A vanished recording folder keeps its catalog rows in case the audio returns.
                guard quarantine, FileManager.default.fileExists(atPath: disk.folder(id, channel).path) else { return nil }
                if try disk.markUnreadable(part, id, channel) { try disk.quarantine(part.file, id) }
                return nil
            }
        }
    }

    static func measure(_ track: AudioTrack, id: UUID, disk: MeetingDatabase, quarantine: Bool = true) async throws -> PlaybackLevel {
        try await PlaybackLevel.measure(track) { part in
            try await readPart(part, id: id, channel: track.channel, disk: disk, quarantine: quarantine)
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
                                                                 quarantine: quarantine)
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
