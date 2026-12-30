import AudioToolbox
import Darwin
import Foundation
import WhisprCore

/// AAC-LC 48 kbps 24 kHz mono encoding, U9 verification, and sample-accurate reading of packed tracks.
package enum PackedAudioCodec {
    static let bitRate: UInt32 = 48_000
    static let maxLevelDeltaDB = 3.0
    /// -80 dBFS in mean-square normalized units (10^(-80/10)).
    static let silenceFloorPower = 1e-8
    /// -50 dBFS in mean-square normalized units (10^(-50/10)).
    static let similarityFloorPower = 1e-5
    static let minimumSimilarity = 0.6

    static func pcmFormat() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(PCMClock.rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    static func floatPCMFormat() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(PCMClock.rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    static func floatToInt16(_ sample: Float) throws -> Int16 {
        guard sample.isFinite else { throw MeetingAudioError.invalidPackedAudio }
        let scaled = (sample * 32768.0).rounded()
        if scaled <= -32768.0 { return .min }
        if scaled >= 32767.0 { return .max }
        return Int16(scaled)
    }

    static func aacFormat() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(PCMClock.rate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }

    /// Computes the shared-timeline frame count for a track with at least one part.
    static func trackFrameCount(_ track: AudioTrack, position: TrackPosition) throws -> Int64 {
        guard let last = track.parts.last else { return 0 }
        let pcmEnd = try PCMClock.frame(last.startUS) + Int64(last.sampleCount)
        if let lastGapEnd = track.gaps.last?.endUS, lastGapEnd >= position.confirmedUS {
            return max(pcmEnd, try PCMClock.frame(lastGapEnd))
        }
        return pcmEnd
    }

    /// Encodes `track.parts` onto `[0, totalFrames)` in AAC-LC 48 kbps, 24 kHz, mono.
    /// Verifies each WAV via `PartFile.inspectWithSamples` without calling `readPart`, so local catalog
    /// rows and files are never mutated. Damaged source parts are written as digital silence and returned
    /// in `unreadableGaps` so sync can emit `unreadable` gaps while keeping the local originals.
    package static func encode(
        parts: [AudioPart],
        channel: Channel,
        totalFrames: Int64,
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> (sha256: String, unreadableGaps: [AudioGap], unreadablePartNumbers: Set<Int>) {
        guard totalFrames > 0 else { throw MeetingAudioError.invalidBuffer }
        var output = aacFormat()
        var handle: ExtAudioFileRef?
        let createStatus = ExtAudioFileCreateWithURL(
            destination as CFURL,
            kAudioFileM4AType,
            &output,
            nil,
            AudioFileFlags.eraseFile.rawValue,
            &handle
        )
        guard createStatus == noErr, let handle else {
            throw createStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
        }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(handle) } }

        var client = pcmFormat()
        guard ExtAudioFileSetProperty(
            handle,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &client
        ) == noErr else { throw MeetingAudioError.invalidPackedAudio }

        var converter: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        guard ExtAudioFileGetProperty(
            handle,
            kExtAudioFileProperty_AudioConverter,
            &converterSize,
            &converter
        ) == noErr, let converter else { throw MeetingAudioError.invalidPackedAudio }

        var rate = bitRate
        guard AudioConverterSetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &rate
        ) == noErr else { throw MeetingAudioError.invalidPackedAudio }

        let silenceChunk = [Int16](repeating: 0, count: 8_192)
        func writeSamples(_ slice: ArraySlice<Int16>) throws {
            var offset = slice.startIndex
            while offset < slice.endIndex {
                if isCancelled() { throw CancellationError() }
                let end = min(slice.endIndex, offset + 8_192)
                let count = end - offset
                let status = slice[offset..<end].withUnsafeBytes { bytes -> OSStatus in
                    let buffer = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(bytes.count),
                        mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)
                    )
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
                    return ExtAudioFileWrite(handle, UInt32(count), &list)
                }
                guard status == noErr else {
                    throw status == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
                }
                offset = end
            }
        }
        func writeSilence(_ frames: Int64) throws {
            var remaining = frames
            while remaining > 0 {
                let count = Int(min(Int64(silenceChunk.count), remaining))
                try writeSamples(silenceChunk[0..<count])
                remaining -= Int64(count)
            }
        }

        var cursor: Int64 = 0
        var unreadableGaps: [AudioGap] = []
        var unreadablePartNumbers: Set<Int> = []

        for part in parts {
            if isCancelled() { throw CancellationError() }
            let start = try PCMClock.frame(part.startUS)
            guard start >= cursor else { throw MeetingAudioError.invalidBuffer }
            let partEnd = start + Int64(part.sampleCount)
            guard partEnd <= totalFrames else { throw MeetingAudioError.invalidBuffer }
            if start > cursor {
                try writeSilence(start - cursor)
                cursor = start
            }
            if let inspected = try? PartFile.inspectWithSamples(part.file, channel: channel),
               inspected.part.sha256 == part.sha256,
               inspected.part.sampleCount == part.sampleCount,
               inspected.part.startUS == part.startUS,
               inspected.part.number == part.number {
                try writeSamples(inspected.samples[...])
            } else {
                try writeSilence(Int64(part.sampleCount))
                unreadablePartNumbers.insert(part.number)
                let endUS = PCMClock.time(partEnd)
                if let span = Span(part.startUS, endUS) {
                    unreadableGaps.append(AudioGap(span: span, kind: .loss, reason: .unreadable))
                }
            }
            cursor = partEnd
        }

        if cursor < totalFrames {
            try writeSilence(totalFrames - cursor)
        }

        disposed = true
        let disposeStatus = ExtAudioFileDispose(handle)
        guard disposeStatus == noErr else {
            throw disposeStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
        }

        let fd = open(destination.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw MeetingAudioError.invalidPackedAudio }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 else {
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }

        let sha256 = try PartFile.digestFile(destination)
        return (sha256, unreadableGaps, unreadablePartNumbers)
    }

    /// Verifies file integrity (SHA-256, AAC format, exact frame count, and full sequential decode).
    package static func verifyIntegrity(
        file: URL,
        expectedSHA256: String,
        expectedFrames: Int64,
        isCancelled: () -> Bool = { false }
    ) throws {
        if isCancelled() { throw CancellationError() }
        guard expectedFrames > 0 else { throw MeetingAudioError.invalidPackedAudio }
        let actualSHA256 = try PartFile.digestFile(file)
        if isCancelled() { throw CancellationError() }
        guard actualSHA256 == expectedSHA256 else { throw MeetingAudioError.invalidPackedAudio }
        let reader = try PackedAudioReader(verifiedFile: file, expectedFrames: expectedFrames)
        var decoded: Int64 = 0
        while decoded < expectedFrames {
            if isCancelled() { throw CancellationError() }
            let chunk = Int(min(Int64(PCMClock.rate), expectedFrames - decoded))
            let samples = try reader.readSequential(count: chunk)
            guard samples.count == chunk else { throw MeetingAudioError.invalidPackedAudio }
            decoded += Int64(samples.count)
        }
        // Confirm no extra frames exist past expectedFrames.
        guard try reader.readSequential(count: 1).isEmpty else {
            throw MeetingAudioError.invalidPackedAudio
        }
    }

    static let mdctBoundaryMargin = 1_024

    /// Verifies a packed m4a file against the original WAV parts according to U9:
    /// - Exact frame count matches `totalFrames`.
    /// - For each 1-second window:
    ///   - Digital silence stays below -80 dBFS (excluding 1-frame AAC MDCT overlap at an active-audio edge).
    ///   - Audible seconds (> -80 dBFS) stay within 3 dB RMS of the original.
    ///   - Loud seconds (> -50 dBFS) maintain waveform cosine similarity >= 0.6.
    package static func verifyAgainstOriginals(
        file: URL,
        parts: [AudioPart],
        channel: Channel,
        totalFrames: Int64,
        unreadablePartNumbers: Set<Int> = [],
        isCancelled: () -> Bool = { false }
    ) throws {
        if isCancelled() { throw CancellationError() }
        guard totalFrames > 0 else { throw MeetingAudioError.invalidPackedAudio }
        let reader = try PackedAudioReader(verifiedFile: file, expectedFrames: totalFrames)
        var source = TimelineSource(parts: parts, channel: channel, unreadablePartNumbers: unreadablePartNumbers)
        var cursor: Int64 = 0
        var prevHadSignal = false
        var currentOriginal: [Int16]? = try source.read(
            from: 0,
            count: Int(min(Int64(PCMClock.rate), totalFrames))
        )
        while let original = currentOriginal {
            if isCancelled() { throw CancellationError() }
            let windowFrames = original.count
            let nextStart = cursor + Int64(windowFrames)
            let nextOriginal: [Int16]? = nextStart < totalFrames
                ? try source.read(from: nextStart, count: Int(min(Int64(PCMClock.rate), totalFrames - nextStart)))
                : nil
            let nextHasSignal = nextOriginal?.contains(where: { $0 != 0 }) ?? false
            let decoded = try reader.readSequential(count: windowFrames)
            guard decoded.count == windowFrames else { throw MeetingAudioError.invalidPackedAudio }
            try verifyWindow(
                original: original,
                decoded: decoded,
                activeBefore: prevHadSignal,
                activeAfter: nextHasSignal
            )
            prevHadSignal = original.contains(where: { $0 != 0 })
            cursor = nextStart
            currentOriginal = nextOriginal
        }
        guard try reader.readSequential(count: 1).isEmpty else {
            throw MeetingAudioError.invalidPackedAudio
        }
    }

    static func verifyWindow(
        original: [Int16],
        decoded: [Int16],
        activeBefore: Bool = false,
        activeAfter: Bool = false
    ) throws {
        guard original.count == decoded.count, !original.isEmpty else {
            throw MeetingAudioError.invalidPackedAudio
        }
        let n = Double(original.count)
        let invScale = 1.0 / 32768.0
        var origSumSq = 0.0
        var decSumSq = 0.0
        var dot = 0.0
        for i in 0..<original.count {
            let a = Double(original[i]) * invScale
            let b = Double(decoded[i]) * invScale
            origSumSq += a * a
            decSumSq += b * b
            dot += a * b
        }
        let origPower = origSumSq / n
        let decPower = decSumSq / n

        if origPower == 0 {
            let lo = activeBefore ? min(mdctBoundaryMargin, decoded.count) : 0
            let hi = activeAfter ? max(lo, decoded.count - mdctBoundaryMargin) : decoded.count
            if hi > lo {
                var interiorSumSq = 0.0
                for i in lo..<hi {
                    let b = Double(decoded[i]) * invScale
                    interiorSumSq += b * b
                }
                let interiorPower = interiorSumSq / Double(hi - lo)
                guard interiorPower < silenceFloorPower else { throw MeetingAudioError.invalidPackedAudio }
                // Even with MDCT transition ringing at a loud edge, the full window stays far below speech level.
                guard decPower < similarityFloorPower else { throw MeetingAudioError.invalidPackedAudio }
            } else {
                guard decPower < similarityFloorPower else { throw MeetingAudioError.invalidPackedAudio }
            }
            return
        }
        if origPower <= silenceFloorPower {
            if decPower < silenceFloorPower { return }
            let origDB = 10.0 * log10(origPower)
            let decDB = 10.0 * log10(decPower)
            guard abs(decDB - origDB) <= maxLevelDeltaDB else { throw MeetingAudioError.invalidPackedAudio }
            return
        }
        guard decPower > 0 else { throw MeetingAudioError.invalidPackedAudio }
        let origDB = 10.0 * log10(origPower)
        let decDB = 10.0 * log10(decPower)
        guard abs(decDB - origDB) <= maxLevelDeltaDB else { throw MeetingAudioError.invalidPackedAudio }

        if origPower > similarityFloorPower {
            let denom = sqrt(origSumSq * decSumSq)
            guard denom > 0 else { throw MeetingAudioError.invalidPackedAudio }
            let similarity = dot / denom
            guard similarity.isFinite, similarity >= minimumSimilarity else {
                throw MeetingAudioError.invalidPackedAudio
            }
        }
    }

    /// Decodes an entire packed m4a sequentially into `[Int16]` samples.
    package static func decodeAll(file: URL) throws -> [Int16] {
        let reader = try PackedAudioReader(unverifiedFile: file)
        var result: [Int16] = []
        result.reserveCapacity(Int(reader.frames))
        var remaining = reader.frames
        while remaining > 0 {
            let count = Int(min(8_192, remaining))
            let chunk = try reader.readSequential(count: count)
            guard !chunk.isEmpty else { throw MeetingAudioError.invalidPackedAudio }
            result.append(contentsOf: chunk)
            remaining -= Int64(chunk.count)
        }
        return result
    }

    /// Streams verified WAV parts (with silence for gaps and unreadable parts) across the timeline.
    private struct TimelineSource {
        let parts: [AudioPart]
        let channel: Channel
        let unreadablePartNumbers: Set<Int>
        var index = 0
        var cachedPartNumber: Int?
        var cachedSamples: [Int16] = []

        mutating func read(from start: Int64, count: Int) throws -> [Int16] {
            var output = [Int16](repeating: 0, count: count)
            var cursor = start
            let end = start + Int64(count)
            while cursor < end {
                while index < parts.count {
                    let part = parts[index]
                    let partStart = try PCMClock.frame(part.startUS)
                    if partStart + Int64(part.sampleCount) <= cursor {
                        index += 1
                        cachedPartNumber = nil
                        cachedSamples = []
                    } else {
                        break
                    }
                }
                guard index < parts.count else { break }
                let part = parts[index]
                let partStart = try PCMClock.frame(part.startUS)
                if cursor < partStart {
                    cursor = min(end, partStart)
                    continue
                }
                let partEnd = partStart + Int64(part.sampleCount)
                let take = Int(min(end, partEnd) - cursor)
                if !unreadablePartNumbers.contains(part.number) {
                    if cachedPartNumber != part.number {
                        let inspected = try PartFile.inspectWithSamples(part.file, channel: channel)
                        guard inspected.part.sha256 == part.sha256,
                              inspected.part.sampleCount == part.sampleCount,
                              inspected.part.startUS == part.startUS,
                              inspected.part.number == part.number else {
                            throw MeetingAudioError.invalidWAV
                        }
                        cachedPartNumber = part.number
                        cachedSamples = inspected.samples
                    }
                    let srcOffset = Int(cursor - partStart)
                    let dstOffset = Int(cursor - start)
                    output.replaceSubrange(dstOffset..<(dstOffset + take),
                                           with: cachedSamples[srcOffset..<(srcOffset + take)])
                }
                cursor += Int64(take)
            }
            return output
        }
    }
}

/// Sample-accurate reader for a single packed AAC-LC m4a track.
package final class PackedAudioReader {
    let frames: Int64
    private var handle: ExtAudioFileRef?
    private var cursor: Int64 = 0

    /// Opens a packed m4a after verifying its SHA-256 digest and exact frame count.
    package convenience init(file: URL, expectedSHA256: String, expectedFrames: Int64) throws {
        guard expectedFrames > 0 else { throw MeetingAudioError.invalidPackedAudio }
        let actual = try PartFile.digestFile(file)
        guard actual == expectedSHA256 else { throw MeetingAudioError.invalidPackedAudio }
        try self.init(verifiedFile: file, expectedFrames: expectedFrames)
    }

    convenience init(verifiedFile file: URL, expectedFrames: Int64) throws {
        try self.init(unverifiedFile: file)
        guard frames == expectedFrames else {
            dispose()
            throw MeetingAudioError.invalidPackedAudio
        }
    }

    init(unverifiedFile file: URL) throws {
        var opened: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(file as CFURL, &opened) == noErr, let opened else {
            throw MeetingAudioError.invalidPackedAudio
        }
        var fileFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileDataFormat, &formatSize, &fileFormat) == noErr,
              fileFormat.mFormatID == kAudioFormatMPEG4AAC,
              fileFormat.mChannelsPerFrame == 1,
              Int(fileFormat.mSampleRate.rounded()) == PCMClock.rate else {
            ExtAudioFileDispose(opened)
            throw MeetingAudioError.invalidPackedAudio
        }
        var fileLength: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        guard ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &fileLength) == noErr,
              fileLength > 0 else {
            ExtAudioFileDispose(opened)
            throw MeetingAudioError.invalidPackedAudio
        }
        // Decode in native Float32 to avoid Core Audio's non-deterministic Int16 dither on seeks.
        var client = PackedAudioCodec.floatPCMFormat()
        guard ExtAudioFileSetProperty(
            opened,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &client
        ) == noErr else {
            ExtAudioFileDispose(opened)
            throw MeetingAudioError.invalidPackedAudio
        }
        self.handle = opened
        self.frames = fileLength
    }

    deinit { dispose() }

    private func dispose() {
        if let opened = handle {
            handle = nil
            ExtAudioFileDispose(opened)
        }
    }

    /// Reads `count` samples starting at exact timeline frame `offset`.
    package func samples(offset: Int64, count: Int) throws -> [Int16] {
        guard let handle else { throw MeetingAudioError.closed }
        guard offset >= 0, count >= 0 else { throw MeetingAudioError.invalidRange }
        let (end, overflow) = offset.addingReportingOverflow(Int64(count))
        guard !overflow, end <= frames else { throw MeetingAudioError.invalidRange }
        if count == 0 { return [] }
        if cursor != offset {
            guard ExtAudioFileSeek(handle, offset) == noErr else {
                cursor = -1
                throw MeetingAudioError.invalidPackedAudio
            }
            cursor = offset
        }
        let result = try readSequential(count: count)
        guard result.count == count else {
            cursor = -1
            throw MeetingAudioError.invalidPackedAudio
        }
        return result
    }

    func readSequential(count: Int) throws -> [Int16] {
        guard let handle else { throw MeetingAudioError.closed }
        guard count > 0 else { return [] }
        var output = [Int16](repeating: 0, count: count)
        var scratch = [Float](repeating: 0, count: min(8_192, count))
        var got = 0
        while got < count {
            var request = UInt32(min(scratch.count, count - got))
            let status = scratch.withUnsafeMutableBytes { bytes -> OSStatus in
                let buffer = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: request * 4,
                    mData: bytes.baseAddress
                )
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
                return ExtAudioFileRead(handle, &request, &list)
            }
            guard status == noErr else {
                cursor = -1
                throw MeetingAudioError.invalidPackedAudio
            }
            if request == 0 { break }
            let readCount = Int(request)
            for i in 0..<readCount {
                output[got + i] = try PackedAudioCodec.floatToInt16(scratch[i])
            }
            got += readCount
            cursor += Int64(readCount)
        }
        if got < count { output.removeSubrange(got..<count) }
        return output
    }
}

/// Thread-safe lazy holder that opens and SHA-256-verifies a track's packed m4a once per render/measure pass.
final class PackedTrackSession: @unchecked Sendable {
    private let lock = NSLock()
    private let meeting: UUID
    private let channel: Channel
    private let disk: MeetingDatabase
    private enum State {
        case unopened
        case none
        case remote(unreadableParts: Set<Int>)
        case ready(PackedAudioReader)
        case failed(Error)
    }
    private var state: State = .unopened

    init(meeting: UUID, channel: Channel, disk: MeetingDatabase) {
        self.meeting = meeting
        self.channel = channel
        self.disk = disk
    }

    /// Returns `nil` when this track has no `packedAudio` row.
    /// For `.remote` tracks, parts already recorded in `unreadableParts` render as digital silence
    /// (matching the remote m4a) so local playback measurement on the origin Mac never aborts healthy parts
    /// or quarantines the original WAV. Other missing parts throw `.audioNotDownloaded`.
    func readPart(_ part: AudioPart) throws -> [Int16]? {
        try lock.withLock {
            let reader: PackedAudioReader
            switch state {
            case .none:
                return nil
            case .remote(let unreadableParts):
                if unreadableParts.contains(part.number) {
                    return Array(repeating: 0, count: part.sampleCount)
                }
                throw MeetingAudioError.audioNotDownloaded
            case .failed(let error):
                throw error
            case .ready(let existing):
                reader = existing
            case .unopened:
                guard let packed = try disk.packedAudio(meeting, channel) else {
                    state = .none
                    return nil
                }
                if packed.state == .remote {
                    state = .remote(unreadableParts: packed.unreadableParts)
                    if packed.unreadableParts.contains(part.number) {
                        return Array(repeating: 0, count: part.sampleCount)
                    }
                    throw MeetingAudioError.audioNotDownloaded
                }
                do {
                    let opened = try PackedAudioReader(
                        file: packed.file,
                        expectedSHA256: packed.sha256,
                        expectedFrames: packed.frames
                    )
                    state = .ready(opened)
                    reader = opened
                } catch let error as MeetingAudioError {
                    state = .failed(error)
                    throw error
                } catch {
                    state = .failed(MeetingAudioError.invalidPackedAudio)
                    throw MeetingAudioError.invalidPackedAudio
                }
            }
            let offset = try PCMClock.frame(part.startUS)
            return try reader.samples(offset: offset, count: part.sampleCount)
        }
    }
}
