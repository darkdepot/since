@preconcurrency import AVFoundation
@preconcurrency import FluidAudio
import Foundation
import WhisprCore
import WhisprMeetings

/// Two 16 kHz derivatives with frame zero at meeting time zero. All writes belong to the command.
package struct EchoAudio: Sendable {
    struct Track: Sendable {
        let file: URL?
        let end: Int
        let gaps: [Range<Int>]

        // Whole 20 ms frames touched by missing original PCM, even sub-sample gaps.
        var unrecordedFrames: [Range<Int>] = []

        func read(_ range: Range<Int>) throws -> [Float] {
            var result = [Float](repeating: 0, count: range.count)
            guard let file else { return result }
            let reader = try AVAudioFile(forReading: file)
            let lo = max(0, range.lowerBound), hi = min(end, Int(reader.length), range.upperBound)
            guard hi > lo else { return result }
            reader.framePosition = Int64(lo)
            let capacity = AVAudioFrameCount(min(8192, hi - lo))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: capacity)
            else { throw MeetingAudioError.invalidWAV }
            var cursor = lo
            while cursor < hi {
                try reader.read(into: buffer, frameCount: min(capacity, AVAudioFrameCount(hi - cursor)))
                let count = Int(buffer.frameLength)
                guard count > 0, let data = buffer.floatChannelData?[0] else { throw MeetingAudioError.invalidWAV }
                let start = cursor - range.lowerBound
                result.replaceSubrange(start..<start + count, with: UnsafeBufferPointer(start: data, count: count))
                cursor += count
            }
            for gap in gaps where gap.overlaps(range) {
                let shared = gap.clamped(to: range)
                let offset = shared.lowerBound - range.lowerBound
                result.replaceSubrange(offset..<offset + shared.count, with: repeatElement(0, count: shared.count))
            }
            return result
        }
    }

    let mic: Track
    let remote: Track
    let rebuilds: [Int]
    package let micEndUS: Int64
    var outputStartsUS: [Int64] = [0]
    var rebuildJournalComplete = true

    static func frame(_ us: Int64) -> Int { Int((us * 2 + 124) / 125) }
    static func time(_ frame: Int) -> Int64 { Int64(frame) * 125 / 2 }

    private static func prepare(_ channel: Channel, recording: StoredRecording, store: MeetingStore,
                                in directory: URL) async throws -> (Track, Int64) {
        let meeting = recording.id
        guard recording.outcome != .recording else { throw MeetingAudioError.invalidRange }
        guard let track = recording.tracks.first(where: { $0.channel == channel }),
              let position = recording.positions.first(where: { $0.channel == channel }) else {
            throw MeetingAudioError.missingMeeting
        }
        let end = max(position.confirmedUS, track.gaps.last?.endUS ?? 0)
        let file = directory.appending(path: UUID().uuidString + ".wav")
        if let range = Span(0, end) {
            let writer = try WAVWriter(url: file)
            do {
                try await store.render(meeting, channel: channel, range: range) { try await writer.append($0) }
                try await writer.close()
            } catch {
                try? await writer.close()
                throw error
            }
        }
        // render may have discovered an unreadable part on the disposable catalog.
        let refreshed = try await store.recording(meeting)
        let refreshedTrack = refreshed.tracks.first { $0.channel == channel }!
        let gaps = refreshedTrack.gaps
        var unavailable = gaps
        var lastEnd: Int64 = 0
        for part in refreshedTrack.parts {
            // Parts use a 24 kHz clock. Consecutive parts can round to adjacent microseconds.
            let start = (part.startUS * 3 + 124) / 125
            if let gap = Span(lastEnd * 125 / 3, start * 125 / 3) { unavailable.append(gap) }
            lastEnd = max(lastEnd, start + Int64(part.sampleCount))
        }
        // A rounded-up derivative sample cannot complete a partial final frame.
        let frameBoundary = ((end + 19_999) / 20_000) * 20_000
        if let tail = Span(min(end, lastEnd * 125 / 3), frameBoundary) { unavailable.append(tail) }
        return (Track(file: end > 0 ? file : nil, end: frame(end),
                      gaps: gaps.map { frame($0.startUS)..<frame($0.endUS) },
                      unrecordedFrames: unavailable.map {
                          Int($0.startUS / 20_000)..<Int(($0.endUS - 1) / 20_000 + 1)
                      }), end)
    }

    package static func quietReference(meeting: UUID, store: MeetingStore, in directory: URL) async throws -> QuietMac {
        let recording = try await store.recording(meeting)
        let (remote, _) = try await prepare(.remote, recording: recording, store: store, in: directory)
        defer { if let file = remote.file { try? FileManager.default.removeItem(at: file) } }
        return try QuietMac(track: remote)
    }

    package static func prepare(meeting: UUID, store: MeetingStore, in directory: URL) async throws -> Self {
        let recording = try await store.recording(meeting)
        let (mic, end) = try await prepare(.mic, recording: recording, store: store, in: directory)
        let (remote, _) = try await prepare(.remote, recording: recording, store: store, in: directory)
        struct Rebuild: Decodable { let positionUS: Int64; let reason: String? }
        let journal = store.root.appending(path: "Meetings/\(meeting.uuidString)/mac-rebuilds.jsonl")
        var rebuilds: [Int] = []
        var outputStarts: Set<Int64> = [0]
        var journalComplete = true
        if FileManager.default.fileExists(atPath: journal.path) {
            do {
                for line in try Data(contentsOf: journal).split(separator: 10) {
                    guard let event = try? JSONDecoder().decode(Rebuild.self, from: Data(line)), event.positionUS >= 0 else {
                        journalComplete = false
                        continue
                    }
                    let us = event.positionUS
                    if us < end {
                        rebuilds.append(frame(us))
                        if event.reason == "defaultOutput" || event.reason == "sampleRate" { outputStarts.insert(us) }
                    }
                }
            } catch { journalComplete = false }
        }
        return Self(mic: mic, remote: remote, rebuilds: rebuilds, micEndUS: end,
                    outputStartsUS: outputStarts.sorted(), rebuildJournalComplete: journalComplete)
    }

    func segments(in range: Range<Int>, extra: [Int] = []) -> [Range<Int>] {
        let gaps = (mic.gaps + remote.gaps).flatMap { [$0.lowerBound, $0.upperBound] }
        let cuts = Set((gaps + rebuilds + extra).filter { range.contains($0) } + [range.lowerBound, range.upperBound]).sorted()
        return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
    }

    package func hasMacSound(in interval: Span) throws -> Bool {
        let range = Self.frame(interval.startUS)..<Self.frame(interval.endUS)
        for start in stride(from: range.lowerBound, to: range.upperBound, by: 16_000) {
            if try remote.read(start..<min(start + 16_000, range.upperBound)).contains(where: { abs($0) > 0.001 }) {
                return true
            }
        }
        return false
    }
}

package struct EchoCleaner: Sendable {
    package static let silenceThresholdDBFS: Double = -60

    private struct SilenceGate {
        static let frameSamples = 320 // 20 ms at 16 kHz
        static let marginFrames = 10 // 200 ms before and after loud frames
        static let powerLimit: Double = {
            let linear = Double(Float(pow(10.0, EchoCleaner.silenceThresholdDBFS / 20.0)))
            return linear * linear
        }()

        private struct Frame {
            var samples: [Float]
            var cleaned: [Bool]
        }

        private var pendingSamples: [Float] = []
        private var pendingCleaned: [Bool] = []
        private var buffered: [Frame] = []
        private var framesSinceLoud = marginFrames + 1

        private static func isLoud(_ samples: [Float]) -> Bool {
            let excess = samples.reduce(0.0) { sum, sample in
                sum + (Double(sample) * Double(sample) - powerLimit)
            }
            return excess > 0
        }

        private static func appendMuted(_ frame: Frame, to out: inout [Float]) {
            for index in frame.samples.indices {
                out.append(frame.cleaned[index] ? 0 : frame.samples[index])
            }
        }

        private mutating func consume(_ frame: Frame, into out: inout [Float]) {
            if Self.isLoud(frame.samples) {
                for kept in buffered { out.append(contentsOf: kept.samples) }
                buffered.removeAll(keepingCapacity: true)
                out.append(contentsOf: frame.samples)
                framesSinceLoud = 0
            } else {
                framesSinceLoud += 1
                if framesSinceLoud <= Self.marginFrames {
                    out.append(contentsOf: frame.samples)
                } else {
                    buffered.append(frame)
                    if buffered.count > Self.marginFrames {
                        Self.appendMuted(buffered.removeFirst(), to: &out)
                    }
                }
            }
        }

        mutating func push(_ samples: [Float], bypass: Bool, write: ([Float]) throws -> Void) throws {
            guard !samples.isEmpty else { return }
            let isCleaned = !bypass
            var out: [Float] = []
            out.reserveCapacity(samples.count)
            var cursor = 0
            if !pendingSamples.isEmpty {
                let need = min(Self.frameSamples - pendingSamples.count, samples.count)
                pendingSamples.append(contentsOf: samples[0..<need])
                pendingCleaned.append(contentsOf: repeatElement(isCleaned, count: need))
                cursor = need
                if pendingSamples.count == Self.frameSamples {
                    consume(Frame(samples: pendingSamples, cleaned: pendingCleaned), into: &out)
                    pendingSamples.removeAll(keepingCapacity: true)
                    pendingCleaned.removeAll(keepingCapacity: true)
                }
            }
            while cursor + Self.frameSamples <= samples.count {
                let slice = Array(samples[cursor..<(cursor + Self.frameSamples)])
                let mask = [Bool](repeating: isCleaned, count: Self.frameSamples)
                consume(Frame(samples: slice, cleaned: mask), into: &out)
                cursor += Self.frameSamples
            }
            if cursor < samples.count {
                let rest = samples.count - cursor
                pendingSamples.append(contentsOf: samples[cursor..<samples.count])
                pendingCleaned.append(contentsOf: repeatElement(isCleaned, count: rest))
            }
            if !out.isEmpty { try write(out) }
        }

        mutating func flush(write: ([Float]) throws -> Void) throws {
            var out: [Float] = []
            if !pendingSamples.isEmpty {
                let frame = Frame(samples: pendingSamples, cleaned: pendingCleaned)
                pendingSamples.removeAll(keepingCapacity: true)
                pendingCleaned.removeAll(keepingCapacity: true)
                consume(frame, into: &out)
            }
            for dropped in buffered { Self.appendMuted(dropped, to: &out) }
            buffered.removeAll(keepingCapacity: true)
            framesSinceLoud = Self.marginFrames + 1
            if !out.isEmpty { try write(out) }
        }
    }

    let enhance: @Sendable ([Float], [Float]) async throws -> [Float]

    package init(kit: ModelKit) throws {
        let directory = try kit.echoModelDirectory()
        let model = try LocalVqeManager(config: .init(variant: .v12, chunk: .batch256ms, computeUnits: .cpuOnly),
                                        modelDirectory: directory)
        enhance = { try await model.process(mic: $0, reference: $1) }
    }

    init(enhance: @escaping @Sendable ([Float], [Float]) async throws -> [Float]) { self.enhance = enhance }

    package func write(_ audio: EchoAudio, interval: Span, leadUS: Int64, in directory: URL) async throws -> URL {
        guard (-1_000_000...1_000_000).contains(leadUS) else { throw MeetingAudioError.invalidRange }
        return try await write(audio, interval: interval, parts: [EchoPart(startUS: 0, lagUS: 40_000 - leadUS)], in: directory)
    }

    package func write(_ audio: EchoAudio, interval: Span, parts: [EchoPart], in directory: URL) async throws -> URL {
        guard interval.endUS <= audio.micEndUS, parts.first?.startUS == 0,
              parts.allSatisfy({ (-1_000_000...1_000_000).contains($0.leadUS) }),
              zip(parts, parts.dropFirst()).allSatisfy({ $0.startUS < $1.startUS })
        else { throw MeetingAudioError.invalidRange }
        struct Chunk {
            let input: Range<Int>
            let output: Range<Int>
            let bypass: Bool
            let lead: Int
        }
        var chunks: [Chunk] = []
        for (part, nextUS) in zip(parts, parts.dropFirst().map(\.startUS) + [audio.micEndUS]) {
            let lo = max(part.startUS, interval.startUS), hi = min(nextUS, interval.endUS)
            guard lo < hi else { continue }
            let region = EchoAudio.frame(lo)..<EchoAudio.frame(hi)
            let lead = Int((Double(part.leadUS) * 0.016).rounded())
            let shifted = audio.remote.gaps.map { ($0.lowerBound - lead)..<($0.upperBound - lead) }
            let extra = shifted.flatMap { [$0.lowerBound, $0.upperBound] } + audio.rebuilds.map { $0 - lead }
                + [audio.remote.end, audio.remote.end - lead, -lead]
            for span in audio.segments(in: region, extra: extra) {
                let referenceStart = span.lowerBound + lead
                let bypass = span.lowerBound >= audio.remote.end || referenceStart < 0 || referenceStart >= audio.remote.end
                    || (audio.mic.gaps + audio.remote.gaps + shifted).contains { $0.contains(span.lowerBound) }
                for start in stride(from: span.lowerBound, to: span.upperBound, by: 60 * 16_000) {
                    let end = min(start + 60 * 16_000, span.upperBound)
                    let warm = bypass ? start : max(span.lowerBound, start - 4 * 16_000)
                    chunks.append(Chunk(input: warm..<end, output: start..<end, bypass: bypass, lead: lead))
                }
            }
        }
        @Sendable func process(_ chunk: Chunk) async throws -> [Float] {
            try Task.checkCancellation()
            let mic = try audio.mic.read(chunk.input)
            if chunk.bypass { return mic }
            // Positive L advances the reference: output[t] reads Mac[t + L].
            let ref = try audio.remote.read((chunk.input.lowerBound + chunk.lead)..<(chunk.input.upperBound + chunk.lead))
            let linearCleaned = try LinearEchoSubtractor.subtract(mic: mic, reference: ref)
            let output = try await enhance(linearCleaned, ref)
            guard output.count == mic.count else { throw MeetingAudioError.invalidWAV }
            return Array(output.suffix(chunk.output.count))
        }
        let url = directory.appending(path: UUID().uuidString + ".wav")
        let pcm16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: pcm16.settings)
        func append(_ samples: [Float]) throws {
            guard !samples.isEmpty else { return }
            let count = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
                  let target = buffer.floatChannelData?[0] else { throw MeetingAudioError.invalidWAV }
            target.update(from: samples, count: samples.count)
            buffer.frameLength = count
            try file.write(from: buffer)
        }
        var gate = SilenceGate()
        do {
            for i in stride(from: 0, to: chunks.count, by: 2) {
                let first = chunks[i]
                async let left = process(first)
                if i + 1 < chunks.count {
                    let second = chunks[i + 1]
                    async let right = process(second)
                    try await gate.push(left, bypass: first.bypass, write: append)
                    try await gate.push(right, bypass: second.bypass, write: append)
                } else { try await gate.push(left, bypass: first.bypass, write: append) }
            }
            try gate.flush(write: append)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Drops recognized words whose cleaned audio interval (expanded by 100 ms on each side)
    /// contains no 20 ms frame louder than `silenceThresholdDBFS` (-60 dBFS).
    package static func dropSilentWords(_ words: [TimedWord], in url: URL, startUS: Int64 = 0) throws -> [TimedWord] {
        guard !words.isEmpty else { return [] }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let totalSamples = Int(file.length)
        guard totalSamples > 0 else { return [] }

        let frameSamples = SilenceGate.frameSamples // 320 samples (20 ms at 16 kHz)
        let frameUS: Int64 = 20_000
        let marginUS: Int64 = 100_000
        let powerLimit = SilenceGate.powerLimit
        let frameCount = (totalSamples + frameSamples - 1) / frameSamples
        var loud = [Bool](repeating: false, count: frameCount)

        let blockFrames = 500 // 10 s per streaming read
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(blockFrames * frameSamples)
        ) else { throw MeetingAudioError.invalidWAV }

        var frameIndex = 0
        var inFrame = 0
        var excess = 0.0
        var remaining = totalSamples
        while remaining > 0 {
            try Task.checkCancellation()
            let request = min(Int(buffer.frameCapacity), remaining)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(request))
            let readCount = Int(buffer.frameLength)
            guard readCount > 0, let channel = buffer.floatChannelData?[0] else { throw MeetingAudioError.invalidWAV }
            for i in 0..<readCount {
                let s = Double(channel[i])
                excess += s * s - powerLimit
                inFrame += 1
                if inFrame == frameSamples {
                    loud[frameIndex] = excess > 0
                    frameIndex += 1
                    inFrame = 0
                    excess = 0
                }
            }
            remaining -= readCount
        }
        if inFrame > 0 && frameIndex < loud.count {
            loud[frameIndex] = excess > 0
        }

        return words.filter { word in
            let expandedStart = word.span.startUS - startUS - marginUS
            let expandedEnd = word.span.endUS - startUS + marginUS
            guard expandedEnd > 0 else { return false }
            let clampedStart = max(0, expandedStart)
            let first = Int(clampedStart / frameUS)
            let last = Int((expandedEnd - 1) / frameUS)
            guard first < loud.count, last >= 0 else { return false }
            let lo = max(0, first)
            let hi = min(loud.count - 1, last)
            return loud[lo...hi].contains(true)
        }
    }
}
