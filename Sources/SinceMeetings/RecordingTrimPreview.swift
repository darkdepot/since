import Accelerate
import Foundation
import GRDB
import WhisprCore

/// What the «Trim or split» window and its entries need to know about one recording.
public struct RecordingEditSource: Equatable, Sendable {
    /// The recording's own timeline, which the window shows (not the calendar).
    public let durationUS: Int64
    /// Earliest and latest word start of the words a split counts as speech (`validateSplit`).
    public let firstWordUS: Int64?
    public let lastWordUS: Int64?
    /// A voice reference or a synthetic voice meeting: no entry at all.
    public let voiceReference: Bool
    /// Recording and processing are finished and the visible run is complete.
    public let ready: Bool
    /// Every audio part of both tracks is on this Mac.
    public let audioOnDisk: Bool
    /// Digest of `parts` rows at the time these edit facts were loaded, used to reject stale boundaries
    /// if a remote trim/split replaced the timeline while the trim editor was open (P2 #10).
    public let partsSignature: String

    public init(durationUS: Int64, firstWordUS: Int64?, lastWordUS: Int64?, voiceReference: Bool, ready: Bool, audioOnDisk: Bool, partsSignature: String = "") {
        self.durationUS = durationUS; self.firstWordUS = firstWordUS; self.lastWordUS = lastWordUS
        self.voiceReference = voiceReference; self.ready = ready; self.audioOnDisk = audioOnDisk
        self.partsSignature = partsSignature
    }

    /// A split needs a word starting on each side of the cut, as the engine checks it.
    public func splitHasSpeech(at cut: Int64) -> (before: Bool, after: Bool) {
        (firstWordUS.map { $0 < cut } ?? false, lastWordUS.map { $0 >= cut } ?? false)
    }
}

/// A word a split or trim counts, for showing exactly what stays on each side of a cut.
public struct RecordingEditWord: Equatable, Sendable {
    public let channel: Channel
    public let startUS: Int64
    public let text: String

    public init(channel: Channel, startUS: Int64, text: String) {
        self.channel = channel; self.startUS = startUS; self.text = text
    }
}

/// Peaks of both tracks by windows of the recording timeline.
public struct RecordingWave: Equatable, Sendable {
    public let durationUS: Int64
    /// Largest absolute sample of either track in each window, 0…1 of full scale.
    public let peaks: [Float]

    public init(durationUS: Int64, peaks: [Float]) {
        self.durationUS = durationUS
        self.peaks = peaks
    }
}

/// Mixes the Mac and microphone tracks for listening at a cut. The microphone is
/// turned down while the Mac track speaks: on speakers it carries the Mac sound again as echo.
struct PlaybackMix {
    /// 10 ms blocks decide whether the Mac track speaks.
    static let block = PCMClock.rate / 100
    /// −55 dBFS in mean-square units, the speech floor used by playback levels and silences.
    static let speechFloor = 0.000003162277660168379
    /// −24 dB on the microphone while the Mac track speaks.
    static let duckGain: Float = 0.063
    /// The echo tail and room reverb follow the Mac sound by a few hundred milliseconds.
    static let holdBlocks = 25
    /// Back to full level over 50 ms after the hold.
    static let releaseBlocks = 5

    /// Per-block microphone gain: 1 or `duckGain`, held after Mac speech and released smoothly.
    static func micGains(mac: [Int16]) -> [Float] {
        let blocks = (mac.count + block - 1) / block
        var gains = [Float](repeating: 1, count: blocks)
        var since = Int.max
        for index in 0..<blocks {
            let start = index * block, end = min(mac.count, start + block)
            var energy = 0.0
            for sample in mac[start..<end] { energy += Double(sample) * Double(sample) }
            let speaking = energy / Double(end - start) / (32768 * 32768) > speechFloor
            since = speaking ? 0 : (since == Int.max ? Int.max : since + 1)
            if since <= holdBlocks { gains[index] = duckGain }
            else if since <= holdBlocks + releaseBlocks {
                let step = Float(since - holdBlocks) / Float(releaseBlocks)
                gains[index] = duckGain + (1 - duckGain) * step
            }
        }
        return gains
    }

    /// Mac sound read before the excerpt so an echo tail at its start stays ducked (hold + release).
    static let prerollFrames = (holdBlocks + releaseBlocks) * block

    /// Both tracks at their playback gains, the microphone ducked under Mac speech, then limited.
    /// `mac` may start `preroll` frames (whole blocks) before `mic`; only the excerpt is played.
    static func mix(mac: [Int16], macGain: Float, mic: [Int16], micGain: Float, preroll: Int = 0) -> [Float] {
        let lead = min(max(0, preroll), mac.count) / block * block
        let count = max(mac.count - lead, mic.count)
        let gains = micGains(mac: mac)
        var mixed = [Float](repeating: 0, count: count)
        var previous: Float = lead / block < gains.count ? gains[lead / block] : 1
        if lead > 0, lead / block - 1 < gains.count { previous = gains[lead / block - 1] }
        for index in 0..<count {
            let source = index + lead
            let block = source / Self.block
            let target = block < gains.count ? gains[block] : 1
            // Attack within the block, so a Mac onset is never louder than the ducked echo.
            let offset = Float(source % Self.block) / Float(Self.block)
            let gain = target < previous ? target : previous + (target - previous) * offset
            if source % Self.block == Self.block - 1 { previous = target }
            let a = source < mac.count ? Float(mac[source]) * (macGain / 32768) : 0
            let b = index < mic.count ? Float(mic[index]) * (micGain / 32768) * gain : 0
            mixed[index] = a + b
        }
        var limiter = PlaybackLimiter(gain: 1)
        return limiter.process(scaled: mixed, final: true)
    }
}

extension MeetingStore {
    /// True when `recordingRanges` shows this meeting was split from another origin meeting.
    /// Returns the parent recording UUID if `id` is a split second part (has active `recordingRanges`
    /// referencing a different `origin` meeting), or `nil` for a standalone/origin recording.
    public func splitParent(of id: UUID) async throws -> UUID? {
        try await Self.io {
            try disk.db.read { db in
                try String.fetchOne(db, sql: """
                    SELECT origin FROM recordingRanges WHERE meeting=? AND piece='' AND origin!=? LIMIT 1
                    """, arguments: [id.uuidString, id.uuidString]).flatMap(UUID.init(uuidString:))
            }
        }
    }

    public func isSplitChild(_ id: UUID) async throws -> Bool {
        try await splitParent(of: id) != nil
    }

    /// True if `operation` (a split UUID) was tracked in `meeting`'s schema-26 `meetingTimeline.history`.
    /// Pre-v26 legacy splits have no `meetingTimeline` row and return `false`.
    public func timelineTrackedOperation(_ operation: String, on meeting: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                guard try db.tableExists("meetingTimeline"),
                      let row = try Row.fetchOne(db, sql: "SELECT editID, history FROM meetingTimeline WHERE meeting=?",
                                                 arguments: [meeting.uuidString]) else { return false }
                if (row["editID"] as String?) == operation { return true }
                if let raw: String = row["history"],
                   let decoded = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)),
                   decoded.contains(operation) {
                    return true
                }
                return false
            }
        }
    }

    /// True if any active `recordingRanges` (`piece = ''`) of `first` overlap any active `recordingRanges` of `second`.
    public func activeRecordingRangesOverlap(_ first: UUID, with second: UUID) async throws -> Bool {
        try await Self.io {
            try disk.db.read { db in
                try Int.fetchOne(db, sql: """
                    SELECT 1 FROM recordingRanges a
                    JOIN recordingRanges b ON a.origin = b.origin
                    WHERE a.meeting=? AND a.piece=''
                      AND b.meeting=? AND b.piece=''
                      AND a.startUS < b.endUS AND b.startUS < a.endUS
                    LIMIT 1
                    """, arguments: [first.uuidString, second.uuidString]) != nil
            }
        }
    }

    /// Returns the IDs of `cutPieces` currently retained in `localcalls.sqlite` for `meeting`.
    public func cutPieceIDs(for meeting: UUID) async throws -> Set<String> {
        try await Self.io {
            try disk.db.read { db in
                guard try db.tableExists("cutPieces") else { return [] }
                return Set(try String.fetchAll(db, sql: "SELECT id FROM cutPieces WHERE meeting=?",
                                               arguments: [meeting.uuidString]))
            }
        }
    }

    public func recordingEditSource(_ id: UUID) async throws -> RecordingEditSource {
        let rec = try await recording(id)
        let onDisk = try await Self.io {
            try disk.db.read { db in
                let fm = FileManager.default
                var totalParts = 0
                for track in rec.tracks {
                    guard !track.parts.isEmpty else { continue }
                    totalParts += track.parts.count
                    if track.parts.allSatisfy({ fm.fileExists(atPath: $0.file.path) }) {
                        continue
                    }
                    guard let packed = try MeetingDatabase.packedAudio(db, meeting: id, channel: track.channel, root: disk.root),
                          packed.state != .remote,
                          fm.fileExists(atPath: packed.file.path) else {
                        return false
                    }
                    let position = rec.positions.first(where: { $0.channel == track.channel })
                        ?? TrackPosition(channel: track.channel, confirmedUS: 0, closed: true, unknownTail: false, stop: nil)
                    let expectedFrames = try PackedAudioCodec.trackFrameCount(track, position: position)
                    guard packed.frames >= expectedFrames else { return false }
                }
                return totalParts > 0
            }
        }
        let partsSig = (try? await partsSignature(for: id)) ?? ""
        return try await Self.io {
            try disk.db.read { db in
                let key = id.uuidString
                guard let duration = try Int64.fetchOne(db, sql: """
                    SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n WHERE n.meeting=?
                    """, arguments: [key]) else { throw MeetingAudioError.missingMeeting }
                let reference = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM voiceReferences WHERE meeting=:id UNION SELECT 1 FROM syntheticVoiceMeetings WHERE meeting=:id
                    """, arguments: ["id": key]) != nil
                let ready = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM meetings m JOIN visibleRuns r ON r.meeting=m.id
                    WHERE m.id=? AND m.outcome!='recording' AND r.status='complete'
                    AND NOT EXISTS (SELECT 1 FROM runs WHERE meeting=m.id AND status IN ('running','queued'))
                    """, arguments: [key]) != nil
                let words = try Row.fetchOne(db, sql: """
                    SELECT min(w.startUS) AS first, max(w.startUS) AS last FROM words w JOIN visibleRuns r ON r.id=w.run
                    WHERE r.meeting=? AND w.channel IN ('remote', CASE WHEN coalesce(r.echo,'')='' THEN 'mic' ELSE 'micClean' END)
                    """, arguments: [key])
                return RecordingEditSource(durationUS: duration, firstWordUS: words?["first"], lastWordUS: words?["last"],
                                           voiceReference: reference, ready: ready, audioOnDisk: onDisk, partsSignature: partsSig)
            }
        }
    }

    /// Words of the visible run on the channels a split counts (`validateSplit`), by start.
    public func editWords(_ id: UUID) async throws -> [RecordingEditWord] {
        try await Self.io {
            try disk.db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT w.channel AS channel, w.startUS AS startUS, w.text AS text FROM words w JOIN visibleRuns r ON r.id=w.run
                    WHERE r.meeting=? AND w.channel IN ('remote', CASE WHEN coalesce(r.echo,'')='' THEN 'mic' ELSE 'micClean' END)
                    ORDER BY w.startUS, w.channel, w.ordinal
                    """, arguments: [id.uuidString]).map { row in
                    let channel: String = row["channel"]
                    return RecordingEditWord(channel: channel == "remote" ? .remote : .mic, startUS: row["startUS"], text: row["text"])
                }
            }
        }
    }

    /// Peaks of both tracks in `bins` equal windows of the recording, read from the PCM parts.
    public func wave(_ id: UUID, bins: Int) async throws -> RecordingWave {
        let meeting = try await recording(id)
        let duration = meeting.durationUS
        let total = max(1, try PCMClock.frame(duration))
        var peaks = [Float](repeating: 0, count: max(0, bins))
        guard bins > 0 else { return RecordingWave(durationUS: duration, peaks: []) }
        for track in meeting.tracks {
            let packedSession = PackedTrackSession(meeting: id, channel: track.channel, disk: disk)
            for part in track.parts {
                try Task.checkCancellation()
                guard let samples = try await Self.readPart(part, id: id, channel: track.channel, disk: disk,
                                                            quarantine: false, packed: packedSession) else { continue }
                let pcm = vDSP.integerToFloatingPoint(samples, floatingPointType: Float.self)
                let start = try PCMClock.frame(part.startUS)
                var offset = 0
                while offset < pcm.count {
                    let frame = start + Int64(offset)
                    let bin = min(bins - 1, Int(frame * Int64(bins) / total))
                    let next = (Int64(bin + 1) * total + Int64(bins) - 1) / Int64(bins)
                    let count = bin == bins - 1 ? pcm.count - offset : min(pcm.count - offset, max(1, Int(next - frame)))
                    let peak = pcm[offset..<offset + count].withUnsafeBufferPointer { vDSP.maximumMagnitude($0) }
                    peaks[bin] = max(peaks[bin], min(1, peak / 32768))
                    offset += count
                }
            }
        }
        return RecordingWave(durationUS: duration, peaks: peaks)
    }

    /// Stretches of at least `minimumUS` without words or voice activity on both tracks, where
    /// every second of both tracks stays below −55 dBFS (a known gap counts as silence).
    public func longSilences(_ id: UUID, minimumUS: Int64) async throws -> [Span] {
        let (duration, busy) = try await Self.io {
            try disk.db.read { db -> (Int64, [Span]) in
                let key = id.uuidString
                guard let duration = try Int64.fetchOne(db, sql: """
                    SELECT \(ReviewMetrics.durationSQL) FROM meetingNumbers n WHERE n.meeting=?
                    """, arguments: [key]) else { throw MeetingAudioError.missingMeeting }
                let spans = try Row.fetchAll(db, sql: """
                    SELECT w.startUS AS s, w.endUS AS e FROM words w JOIN visibleRuns r ON r.id=w.run WHERE r.meeting=:id
                    UNION ALL SELECT a.startUS, a.endUS FROM activity a JOIN visibleRuns r ON r.id=a.run WHERE r.meeting=:id
                    ORDER BY 1
                    """, arguments: ["id": key]).compactMap { Span($0["s"], $0["e"]) }
                return (duration, spans)
            }
        }
        var candidates: [Span] = []
        var cursor: Int64 = 0
        for span in busy + [Span(duration, duration + 1)!] {
            if span.startUS - cursor >= minimumUS, let free = Span(cursor, min(span.startUS, duration)) { candidates.append(free) }
            cursor = max(cursor, span.endUS)
        }
        guard !candidates.isEmpty else { return [] }
        let meeting = try await recording(id)
        var silences: [Span] = []
        for candidate in candidates {
            silences += try await quietRuns(in: candidate, meeting: meeting, minimumUS: minimumUS)
        }
        return silences
    }

    /// One-second windows from the candidate start: quiet when both tracks stay under the speech floor.
    private func quietRuns(in candidate: Span, meeting: StoredRecording, minimumUS: Int64) async throws -> [Span] {
        let window: Int64 = 1_000_000
        let count = Int((candidate.durationUS + window - 1) / window)
        var loud = [Bool](repeating: false, count: count)
        for track in meeting.tracks {
            guard let position = meeting.positions.first(where: { $0.channel == track.channel }) else { continue }
            let knownEnd = max(position.confirmedUS, track.gaps.last?.endUS ?? 0)
            guard let range = Span(candidate.startUS, min(candidate.endUS, knownEnd)) else { continue }
            let size = PCMClock.rate
            let energy = WindowEnergy(count: count)
            try await render(track, meeting: meeting, range: range, quarantine: false) { samples in
                await energy.add(samples, size: size)
            }
            for (index, value) in await energy.meanSquares().enumerated() where value > PlaybackMix.speechFloor {
                loud[index] = true
            }
        }
        var runs: [Span] = []
        var start: Int?
        for index in 0...count {
            if index < count, !loud[index] { if start == nil { start = index }; continue }
            if let first = start {
                let from = candidate.startUS + Int64(first) * window
                let to = min(candidate.endUS, candidate.startUS + Int64(index) * window)
                if to - from >= minimumUS, let span = Span(from, to) { runs.append(span) }
                start = nil
            }
        }
        return runs
    }

    /// Plays both tracks of `range` together, the microphone ducked while the Mac track speaks.
    /// Only the excerpt is heard: a line of this meeting still playing stops.
    public func playMix(_ id: UUID, range: Span, outputDeviceID: UInt32? = nil) async throws {
        let request = try await outputs.begin(id, outputDeviceID: outputDeviceID, exclusive: true)
        do {
            let mixed = try await mixSamples(id, range: range)
            var offset = 0
            while offset < mixed.count {
                let end = min(mixed.count, offset + 8_192)
                try await outputs.enqueue(Array(mixed[offset..<end]), for: request)
                offset = end
            }
            try await outputs.finish(request)
        } catch {
            await outputs.end(request)
            throw error
        }
    }

    func mixSamples(_ id: UUID, range: Span) async throws -> [Float] {
        let meeting = try await recording(id)
        let preroll = Int64(min(PlaybackMix.prerollFrames, Int(try PCMClock.frame(range.startUS)) / PlaybackMix.block * PlaybackMix.block))
        var tracks: [Channel: (samples: [Int16], gain: Float)] = [:]
        for track in meeting.tracks {
            // Listening before a confirmed edit never moves an unreadable part to quarantine.
            let cached = meeting.outcome == .recording ? nil : await levels.measured(for: id, channel: track.channel)
            let level = if let cached { cached } else { try await Self.measure(track, id: id, disk: disk, quarantine: false) }
            let lead = track.channel == .remote ? preroll : 0
            let from = range.startUS - lead * 1_000_000 / Int64(PCMClock.rate)
            // A recovered track may end before the other: read what it holds, the rest stays silent.
            guard let position = meeting.positions.first(where: { $0.channel == track.channel }) else { continue }
            let knownEnd = max(position.confirmedUS, track.gaps.last?.endUS ?? 0)
            var samples: [Int16] = []
            if let readable = Span(from, min(range.endUS, knownEnd)) {
                try await render(track, meeting: meeting, range: readable, quarantine: false) { samples.append(contentsOf: $0) }
            }
            tracks[track.channel] = (samples, level.gain)
        }
        return PlaybackMix.mix(mac: tracks[.remote]?.samples ?? [], macGain: tracks[.remote]?.gain ?? 1,
                               mic: tracks[.mic]?.samples ?? [], micGain: tracks[.mic]?.gain ?? 1,
                               preroll: tracks[.remote] == nil ? 0 : Int(preroll))
    }
}

/// Mean-square energy of consecutive windows of a streamed range.
private actor WindowEnergy {
    private var sums: [Double]
    private var frames: [Int]
    private var cursor = 0

    init(count: Int) {
        sums = Array(repeating: 0, count: count)
        frames = Array(repeating: 0, count: count)
    }

    func add(_ samples: [Int16], size: Int) {
        for sample in samples {
            let index = cursor / size
            if index < sums.count {
                sums[index] += Double(sample) * Double(sample)
                frames[index] += 1
            }
            cursor += 1
        }
    }

    func meanSquares() -> [Double] {
        zip(sums, frames).map { $1 == 0 ? 0 : $0 / Double($1) / (32768 * 32768) }
    }
}
