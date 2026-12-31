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
        var unreadableGaps: [AudioGap] = []
        var unreadablePartNumbers: Set<Int> = []
        let sha256 = try runEncoder(totalFrames: totalFrames, to: destination, isCancelled: isCancelled) { writeSamples, writeSilence in
            var cursor: Int64 = 0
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
        }
        return (sha256, unreadableGaps, unreadablePartNumbers)
    }

    /// One timeline segment supplied directly in PCM or lazily from an existing `PackedAudioReader` (U16).
    package struct SegmentSource {
        let startFrame: Int64
        let sampleCount: Int
        let read: () throws -> [Int16]
    }

    /// Encodes `segments` (sorted by `startFrame`, non-overlapping, within `[0, totalFrames)`) onto
    /// `[0, totalFrames)` in AAC-LC 48 kbps 24 kHz mono, fsyncs, verifies per U9 against the exact
    /// same PCM segments, and returns the resulting file's lowercase hex SHA-256.
    package static func encodeAndVerify(
        segments: [SegmentSource],
        totalFrames: Int64,
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> String {
        let sha256 = try runEncoder(totalFrames: totalFrames, to: destination, isCancelled: isCancelled) { writeSamples, writeSilence in
            var cursor: Int64 = 0
            for segment in segments {
                if isCancelled() { throw CancellationError() }
                guard segment.startFrame >= cursor else { throw MeetingAudioError.invalidBuffer }
                let segEnd = segment.startFrame + Int64(segment.sampleCount)
                guard segEnd <= totalFrames else { throw MeetingAudioError.invalidBuffer }
                if segment.startFrame > cursor {
                    try writeSilence(segment.startFrame - cursor)
                    cursor = segment.startFrame
                }
                let samples = try segment.read()
                guard samples.count == segment.sampleCount else { throw MeetingAudioError.invalidPackedAudio }
                try writeSamples(samples[...])
                cursor = segEnd
            }
            if cursor < totalFrames {
                try writeSilence(totalFrames - cursor)
            }
        }
        try verifyAgainstSegments(
            file: destination,
            segments: segments,
            totalFrames: totalFrames,
            isCancelled: isCancelled
        )
        return sha256
    }

    private struct RawAACStream {
        let asbd: AudioStreamBasicDescription
        let cookie: Data
        let primingFrames: Int64
        let validFrames: Int64
        let packets: [Data]
    }

    private static func readRawAAC(_ file: URL, isCancelled: () -> Bool = { false }) throws -> RawAACStream {
        var af: AudioFileID?
        guard AudioFileOpenURL(file as CFURL, .readPermission, kAudioFileM4AType, &af) == noErr, let af else {
            throw MeetingAudioError.invalidPackedAudio
        }
        defer { AudioFileClose(af) }
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(af, kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr,
              asbd.mFormatID == kAudioFormatMPEG4AAC,
              asbd.mChannelsPerFrame == 1,
              asbd.mFramesPerPacket > 0,
              Int(asbd.mSampleRate.rounded()) == PCMClock.rate else {
            throw MeetingAudioError.invalidPackedAudio
        }
        var cookieSize: UInt32 = 0
        guard AudioFileGetPropertyInfo(af, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr,
              cookieSize > 0 else {
            throw MeetingAudioError.invalidPackedAudio
        }
        var cookie = Data(count: Int(cookieSize))
        let cookieStatus = cookie.withUnsafeMutableBytes {
            AudioFileGetProperty(af, kAudioFilePropertyMagicCookieData, &cookieSize, $0.baseAddress!)
        }
        guard cookieStatus == noErr else { throw MeetingAudioError.invalidPackedAudio }

        var pti = AudioFilePacketTableInfo()
        var ptiSize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        guard AudioFileGetProperty(af, kAudioFilePropertyPacketTableInfo, &ptiSize, &pti) == noErr,
              pti.mNumberValidFrames > 0,
              pti.mPrimingFrames >= 0 else {
            throw MeetingAudioError.invalidPackedAudio
        }

        var packetCount: UInt64 = 0
        var countSize = UInt32(MemoryLayout<UInt64>.size)
        guard AudioFileGetProperty(af, kAudioFilePropertyAudioDataPacketCount, &countSize, &packetCount) == noErr,
              packetCount > 0 else {
            throw MeetingAudioError.invalidPackedAudio
        }
        var maxPacket: UInt32 = 0
        var maxSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioFileGetProperty(af, kAudioFilePropertyMaximumPacketSize, &maxSize, &maxPacket) == noErr,
              maxPacket > 0 else {
            throw MeetingAudioError.invalidPackedAudio
        }

        var buffer = [UInt8](repeating: 0, count: Int(maxPacket) + 64)
        var packets: [Data] = []
        packets.reserveCapacity(Int(packetCount))
        for index in 0..<Int64(packetCount) {
            if isCancelled() { throw CancellationError() }
            var ioBytes = UInt32(buffer.count)
            var ioPackets: UInt32 = 1
            var desc = AudioStreamPacketDescription()
            let status = AudioFileReadPacketData(af, false, &ioBytes, &desc, index, &ioPackets, &buffer)
            guard status == noErr, ioPackets == 1, Int(desc.mDataByteSize) <= buffer.count else {
                throw MeetingAudioError.invalidPackedAudio
            }
            packets.append(Data(buffer[0..<Int(desc.mDataByteSize)]))
        }
        return RawAACStream(
            asbd: asbd,
            cookie: cookie,
            primingFrames: Int64(pti.mPrimingFrames),
            validFrames: pti.mNumberValidFrames,
            packets: packets
        )
    }

    private static func writeRawAAC(
        asbd: AudioStreamBasicDescription,
        cookie: Data,
        primingFrames: Int64,
        validFrames: Int64,
        packets: [Data],
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> String {
        guard validFrames > 0, primingFrames >= 0, !packets.isEmpty else {
            throw MeetingAudioError.invalidPackedAudio
        }
        let totalRaw = Int64(packets.count) * Int64(asbd.mFramesPerPacket)
        let remainder = totalRaw - primingFrames - validFrames
        guard remainder >= 0,
              primingFrames <= Int64(Int32.max),
              remainder <= Int64(Int32.max) else {
            throw MeetingAudioError.invalidPackedAudio
        }
        var asbdCopy = asbd
        var af: AudioFileID?
        let createStatus = AudioFileCreateWithURL(destination as CFURL, kAudioFileM4AType, &asbdCopy, [.eraseFile], &af)
        guard createStatus == noErr, let af else {
            throw createStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
        }
        var closed = false
        defer { if !closed { AudioFileClose(af) } }

        let cookieStatus = cookie.withUnsafeBytes {
            AudioFileSetProperty(af, kAudioFilePropertyMagicCookieData, UInt32(cookie.count), $0.baseAddress!)
        }
        guard cookieStatus == noErr else { throw MeetingAudioError.invalidPackedAudio }

        for (index, packet) in packets.enumerated() {
            if isCancelled() { throw CancellationError() }
            var desc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(packet.count)
            )
            var count: UInt32 = 1
            let writeStatus = packet.withUnsafeBytes {
                AudioFileWritePackets(af, false, UInt32(packet.count), &desc, Int64(index), &count, $0.baseAddress!)
            }
            guard writeStatus == noErr, count == 1 else {
                throw writeStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
            }
        }

        var pti = AudioFilePacketTableInfo(
            mNumberValidFrames: validFrames,
            mPrimingFrames: Int32(primingFrames),
            mRemainderFrames: Int32(remainder)
        )
        let ptiStatus = AudioFileSetProperty(
            af,
            kAudioFilePropertyPacketTableInfo,
            UInt32(MemoryLayout<AudioFilePacketTableInfo>.size),
            &pti
        )
        guard ptiStatus == noErr else { throw MeetingAudioError.invalidPackedAudio }

        closed = true
        let closeStatus = AudioFileClose(af)
        guard closeStatus == noErr else {
            throw closeStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
        }
        try syncWrittenFile(destination)
        let sha = try PartFile.digestFile(destination)
        try verifyIntegrity(file: destination, expectedSHA256: sha, expectedFrames: validFrames, isCancelled: isCancelled)
        return sha
    }

    /// Losslessly slices `[startFrame, startFrame + frameCount)` from an existing AAC `.m4a` by copying
    /// raw compressed AAC packets without decoding or re-encoding untouched audio (U16).
    package static func sliceLossless(
        from sourceFile: URL,
        expectedSHA256: String,
        expectedFrames: Int64,
        startFrame: Int64,
        frameCount: Int64,
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> String {
        guard startFrame >= 0, frameCount > 0, startFrame + frameCount <= expectedFrames else {
            throw MeetingAudioError.invalidRange
        }
        let actualSHA = try PartFile.digestFile(sourceFile)
        guard actualSHA == expectedSHA256 else { throw MeetingAudioError.invalidPackedAudio }
        let stream = try readRawAAC(sourceFile, isCancelled: isCancelled)
        guard stream.validFrames == expectedFrames else { throw MeetingAudioError.invalidPackedAudio }
        let fpp = Int64(stream.asbd.mFramesPerPacket)
        let rawStart = stream.primingFrames + startFrame
        let rawEnd = rawStart + frameCount
        // Keep 2 leading AAC packets for MDCT overlap-add priming so every sample decodes bit-for-bit identically.
        let firstPacket = max(0, Int(rawStart / fpp) - 2)
        let lastPacket = min(stream.packets.count - 1, Int((rawEnd - 1) / fpp))
        guard firstPacket <= lastPacket else { throw MeetingAudioError.invalidPackedAudio }
        let newPriming = rawStart - Int64(firstPacket) * fpp
        return try writeRawAAC(
            asbd: stream.asbd,
            cookie: stream.cookie,
            primingFrames: newPriming,
            validFrames: frameCount,
            packets: Array(stream.packets[firstPacket...lastPacket]),
            to: destination,
            isCancelled: isCancelled
        )
    }

    /// Encodes `pcm` with leading zero padding so that `alignOffset` (relative to `pcm[0]`) lands on an
    /// exact `fpp`-frame AAC packet boundary, returning the encoded stream and actual `leadPad` frames.
    private static func encodeAlignedBridge(
        pcm: [Int16],
        alignOffset: Int64,
        fpp: Int64,
        near destination: URL,
        isCancelled: () -> Bool
    ) throws -> (stream: RawAACStream, leadPad: Int64) {
        let tempURL = destination.deletingLastPathComponent()
            .appending(path: ".bridge-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var expectedPriming: Int64 = 2_112
        for _ in 0..<2 {
            let leadPad = (fpp - ((expectedPriming + alignOffset) % fpp)) % fpp
            let total = leadPad + Int64(pcm.count)
            _ = try runEncoder(totalFrames: total, to: tempURL, isCancelled: isCancelled) { writeSamples, writeSilence in
                if leadPad > 0 { try writeSilence(leadPad) }
                if !pcm.isEmpty { try writeSamples(pcm[...]) }
            }
            let raw = try readRawAAC(tempURL, isCancelled: isCancelled)
            if (raw.primingFrames + leadPad + alignOffset) % fpp == 0 {
                return (raw, leadPad)
            }
            expectedPriming = raw.primingFrames
        }
        throw MeetingAudioError.invalidPackedAudio
    }

    /// Joins two packed `.m4a` files (`left` + `right`) while keeping untouched compressed AAC packets
    /// bit-for-bit intact (P1 #7, U16):
    /// 1. Exact contiguous seam (`leftMod == rightMod` + matching overlap packets): 100% raw packet passthrough (0 packets re-encoded).
    /// 2. Same 1024-frame packet grid, non-contiguous gap (`leftMod == rightMod`): preserves untouched packets on BOTH sides, re-encoding only the ~4-packet bridge across the seam.
    /// 3. Cross-grid gap (`leftMod != rightMod`): preserves ALL untouched packets of the larger side bit-for-bit, re-encoding only the smaller shifted side + seam.
    /// Returns `nil` only when tracks are too short or have incompatible formats so the caller can fall back.
    package static func trySpliceLossless(
        leftFile: URL,
        leftSHA256: String,
        leftFrames: Int64,
        rightFile: URL,
        rightSHA256: String,
        rightFrames: Int64,
        to destination: URL,
        isCancelled: () -> Bool = { false }
    ) throws -> String? {
        guard leftFrames > 0, rightFrames > 0 else { return nil }
        guard try PartFile.digestFile(leftFile) == leftSHA256,
              try PartFile.digestFile(rightFile) == rightSHA256 else {
            throw MeetingAudioError.invalidPackedAudio
        }
        let left = try readRawAAC(leftFile, isCancelled: isCancelled)
        let right = try readRawAAC(rightFile, isCancelled: isCancelled)
        guard left.validFrames == leftFrames,
              right.validFrames == rightFrames,
              left.asbd.mFormatID == right.asbd.mFormatID,
              left.asbd.mSampleRate == right.asbd.mSampleRate,
              left.asbd.mChannelsPerFrame == right.asbd.mChannelsPerFrame,
              left.asbd.mFramesPerPacket == right.asbd.mFramesPerPacket else {
            return nil
        }
        let fpp = Int64(left.asbd.mFramesPerPacket)
        let totalFrames = leftFrames + rightFrames
        let leftRawEnd = left.primingFrames + left.validFrames
        let leftMod = leftRawEnd % fpp
        let rightMod = right.primingFrames % fpp

        // Tier 1: Exact contiguous seam — 0 packets re-encoded, bit-for-bit identical everywhere.
        if leftMod == rightMod {
            if leftMod != 0 {
                let leftOverlap = Int((leftRawEnd - 1) / fpp)
                let rightStart = Int(right.primingFrames / fpp)
                if leftOverlap < left.packets.count, rightStart < right.packets.count {
                    let overlapCount = min(leftOverlap + 1, rightStart + 1)
                    if (0..<overlapCount).allSatisfy({ left.packets[leftOverlap - $0] == right.packets[rightStart - $0] }) {
                        let mergedPackets = Array(left.packets[0...leftOverlap]) + Array(right.packets[(rightStart + 1)...])
                        return try writeRawAAC(
                            asbd: left.asbd,
                            cookie: left.cookie,
                            primingFrames: left.primingFrames,
                            validFrames: totalFrames,
                            packets: mergedPackets,
                            to: destination,
                            isCancelled: isCancelled
                        )
                    }
                }
            } else {
                let leftLast = Int(leftRawEnd / fpp) - 1
                let rightFirst = Int(right.primingFrames / fpp)
                if leftLast >= 0, leftLast < left.packets.count, rightFirst >= 1, rightFirst <= right.packets.count {
                    let overlapCount = min(leftLast + 1, rightFirst)
                    if (0..<overlapCount).allSatisfy({ left.packets[leftLast - $0] == right.packets[rightFirst - 1 - $0] }) {
                        let mergedPackets = Array(left.packets[0...leftLast]) + Array(right.packets[rightFirst...])
                        return try writeRawAAC(
                            asbd: left.asbd,
                            cookie: left.cookie,
                            primingFrames: left.primingFrames,
                            validFrames: totalFrames,
                            packets: mergedPackets,
                            to: destination,
                            isCancelled: isCancelled
                        )
                    }
                }
            }
        }

        // Decode helpers for Tier 2 / Tier 3 hybrid passthrough (preserving untouched AAC packets).
        let leftReader = try PackedAudioReader(verifiedFile: leftFile, expectedFrames: leftFrames)
        let rightReader = try PackedAudioReader(verifiedFile: rightFile, expectedFrames: rightFrames)

        func readCombinedWindow(start: Int64, count: Int) throws -> [Int16] {
            var out: [Int16] = []
            out.reserveCapacity(count)
            var cursor = start
            let end = start + Int64(count)
            if cursor < leftFrames {
                let take = Int(min(end, leftFrames) - cursor)
                out.append(contentsOf: try leftReader.samples(offset: cursor, count: take))
                cursor += Int64(take)
            }
            if cursor < end {
                let take = Int(end - cursor)
                out.append(contentsOf: try rightReader.samples(offset: cursor - leftFrames, count: take))
            }
            return out
        }

        // Tier 2: Same 1024-frame packet grid, non-contiguous gap — keep untouched packets on BOTH sides.
        if leftMod == rightMod {
            let leftKeepPkt = Int((leftRawEnd - 2 * fpp) / fpp)
            let rightKeepPkt = Int((right.primingFrames + 2 * fpp) / fpp)
            if leftKeepPkt >= 3, leftKeepPkt < left.packets.count,
               rightKeepPkt >= 1, rightKeepPkt < right.packets.count {
                let leftKeepFrame = Int64(leftKeepPkt) * fpp - left.primingFrames
                let rightKeepFrame = Int64(rightKeepPkt) * fpp - right.primingFrames
                if leftKeepFrame > 0, leftKeepFrame < leftFrames, rightKeepFrame > 0, rightKeepFrame < rightFrames {
                    let bridgeStart = max(Int64(0), leftKeepFrame - 2 * fpp)
                    let bridgeEnd = min(rightFrames, rightKeepFrame + 2 * fpp)
                    let bridgePCM = try leftReader.samples(offset: bridgeStart, count: Int(leftFrames - bridgeStart))
                        + rightReader.samples(offset: 0, count: Int(bridgeEnd))
                    let alignOffset = leftKeepFrame - bridgeStart
                    let (enc, leadPad) = try encodeAlignedBridge(
                        pcm: bridgePCM, alignOffset: alignOffset, fpp: fpp, near: destination, isCancelled: isCancelled
                    )
                    let encLeftPkt = Int((enc.primingFrames + leadPad + alignOffset) / fpp)
                    let bridgeFrames = (leftFrames - leftKeepFrame) + rightKeepFrame
                    let bridgePackets = Int(bridgeFrames / fpp)
                    let encRightPkt = encLeftPkt + bridgePackets
                    if bridgeFrames % fpp == 0, encLeftPkt >= 0, encRightPkt <= enc.packets.count {
                        let mergedPackets = Array(left.packets[0..<leftKeepPkt])
                            + Array(enc.packets[encLeftPkt..<encRightPkt])
                            + Array(right.packets[rightKeepPkt...])
                        let sha = try writeRawAAC(
                            asbd: left.asbd,
                            cookie: left.cookie,
                            primingFrames: left.primingFrames,
                            validFrames: totalFrames,
                            packets: mergedPackets,
                            to: destination,
                            isCancelled: isCancelled
                        )
                        try verifyWindows(file: destination, totalFrames: totalFrames, isCancelled: isCancelled,
                                          readOriginal: readCombinedWindow)
                        return sha
                    }
                }
            }
        }

        // Tier 3: Different 1024-frame packet grid (e.g. non-1024-multiple gap skipped) — preserve ALL
        // untouched compressed AAC packets of the larger side bit-for-bit (`maxDiff == 0`).
        if rightFrames >= leftFrames {
            let rightKeepPkt = Int((right.primingFrames + 2 * fpp) / fpp)
            guard rightKeepPkt >= 1, rightKeepPkt < right.packets.count else { return nil }
            let rightKeepFrame = Int64(rightKeepPkt) * fpp - right.primingFrames
            guard rightKeepFrame > 0, rightKeepFrame < rightFrames else { return nil }
            let outKeepFrame = leftFrames + rightKeepFrame
            let bridgeEnd = min(rightFrames, rightKeepFrame + 2 * fpp)
            let prefixPCM = try leftReader.samples(offset: 0, count: Int(leftFrames))
                + rightReader.samples(offset: 0, count: Int(bridgeEnd))
            let (enc, leadPad) = try encodeAlignedBridge(
                pcm: prefixPCM, alignOffset: outKeepFrame, fpp: fpp, near: destination, isCancelled: isCancelled
            )
            let actualPriming = enc.primingFrames + leadPad
            let splitPkt = Int((actualPriming + outKeepFrame) / fpp)
            guard splitPkt > 0, splitPkt <= enc.packets.count else { return nil }
            let mergedPackets = Array(enc.packets[0..<splitPkt]) + Array(right.packets[rightKeepPkt...])
            let sha = try writeRawAAC(
                asbd: right.asbd,
                cookie: right.cookie,
                primingFrames: actualPriming,
                validFrames: totalFrames,
                packets: mergedPackets,
                to: destination,
                isCancelled: isCancelled
            )
            try verifyWindows(file: destination, totalFrames: totalFrames, isCancelled: isCancelled,
                              readOriginal: readCombinedWindow)
            return sha
        } else {
            let leftKeepPkt = Int((leftRawEnd - 2 * fpp) / fpp)
            guard leftKeepPkt >= 3, leftKeepPkt < left.packets.count else { return nil }
            let leftKeepFrame = Int64(leftKeepPkt) * fpp - left.primingFrames
            guard leftKeepFrame > 0, leftKeepFrame < leftFrames else { return nil }
            let bridgeStart = max(Int64(0), leftKeepFrame - 2 * fpp)
            let suffixPCM = try leftReader.samples(offset: bridgeStart, count: Int(leftFrames - bridgeStart))
                + rightReader.samples(offset: 0, count: Int(rightFrames))
            let alignOffset = leftKeepFrame - bridgeStart
            let (enc, leadPad) = try encodeAlignedBridge(
                pcm: suffixPCM, alignOffset: alignOffset, fpp: fpp, near: destination, isCancelled: isCancelled
            )
            let encStartPkt = Int((enc.primingFrames + leadPad + alignOffset) / fpp)
            guard encStartPkt >= 0, encStartPkt < enc.packets.count else { return nil }
            let mergedPackets = Array(left.packets[0..<leftKeepPkt]) + Array(enc.packets[encStartPkt...])
            let sha = try writeRawAAC(
                asbd: left.asbd,
                cookie: left.cookie,
                primingFrames: left.primingFrames,
                validFrames: totalFrames,
                packets: mergedPackets,
                to: destination,
                isCancelled: isCancelled
            )
            try verifyWindows(file: destination, totalFrames: totalFrames, isCancelled: isCancelled,
                              readOriginal: readCombinedWindow)
            return sha
        }
    }

    private static func syncWrittenFile(_ destination: URL) throws {
        let fd = open(destination.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw MeetingAudioError.invalidPackedAudio }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 else {
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }
    }

    private static func runEncoder(
        totalFrames: Int64,
        to destination: URL,
        isCancelled: () -> Bool,
        feed: (
            _ writeSamples: (ArraySlice<Int16>) throws -> Void,
            _ writeSilence: (Int64) throws -> Void
        ) throws -> Void
    ) throws -> String {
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
        try withoutActuallyEscaping(isCancelled) { cancelled in
            func writeSamples(_ slice: ArraySlice<Int16>) throws {
                var offset = slice.startIndex
                while offset < slice.endIndex {
                    if cancelled() { throw CancellationError() }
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

            try feed(writeSamples, writeSilence)
        }

        disposed = true
        let disposeStatus = ExtAudioFileDispose(handle)
        guard disposeStatus == noErr else {
            throw disposeStatus == OSStatus(ENOSPC) ? MeetingAudioError.diskFull : .invalidPackedAudio
        }
        try syncWrittenFile(destination)
        return try PartFile.digestFile(destination)
    }

    private static func verifyWindows(
        file: URL,
        totalFrames: Int64,
        isCancelled: () -> Bool,
        readOriginal: (_ start: Int64, _ count: Int) throws -> [Int16]
    ) throws {
        if isCancelled() { throw CancellationError() }
        guard totalFrames > 0 else { throw MeetingAudioError.invalidPackedAudio }
        let reader = try PackedAudioReader(verifiedFile: file, expectedFrames: totalFrames)
        var cursor: Int64 = 0
        var prevHadSignal = false
        var currentOriginal: [Int16]? = try readOriginal(0, Int(min(Int64(PCMClock.rate), totalFrames)))
        while let original = currentOriginal {
            if isCancelled() { throw CancellationError() }
            let windowFrames = original.count
            let nextStart = cursor + Int64(windowFrames)
            let nextOriginal: [Int16]? = nextStart < totalFrames
                ? try readOriginal(nextStart, Int(min(Int64(PCMClock.rate), totalFrames - nextStart)))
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

    private static func verifyAgainstSegments(
        file: URL,
        segments: [SegmentSource],
        totalFrames: Int64,
        isCancelled: () -> Bool = { false }
    ) throws {
        var index = 0
        var cachedIndex: Int?
        var cachedSamples: [Int16] = []
        try verifyWindows(file: file, totalFrames: totalFrames, isCancelled: isCancelled) { start, count in
            var output = [Int16](repeating: 0, count: count)
            var cursor = start
            let end = start + Int64(count)
            while cursor < end {
                while index < segments.count {
                    let seg = segments[index]
                    if seg.startFrame + Int64(seg.sampleCount) <= cursor {
                        index += 1
                        cachedIndex = nil
                        cachedSamples = []
                    } else {
                        break
                    }
                }
                guard index < segments.count else { break }
                let seg = segments[index]
                if cursor < seg.startFrame {
                    cursor = min(end, seg.startFrame)
                    continue
                }
                let segEnd = seg.startFrame + Int64(seg.sampleCount)
                let take = Int(min(end, segEnd) - cursor)
                if cachedIndex != index {
                    let samples = try seg.read()
                    guard samples.count == seg.sampleCount else { throw MeetingAudioError.invalidPackedAudio }
                    cachedIndex = index
                    cachedSamples = samples
                }
                let srcOffset = Int(cursor - seg.startFrame)
                let dstOffset = Int(cursor - start)
                output.replaceSubrange(dstOffset..<(dstOffset + take),
                                       with: cachedSamples[srcOffset..<(srcOffset + take)])
                cursor += Int64(take)
            }
            return output
        }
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
        var source = TimelineSource(parts: parts, channel: channel, unreadablePartNumbers: unreadablePartNumbers)
        try verifyWindows(file: file, totalFrames: totalFrames, isCancelled: isCancelled) { start, count in
            try source.read(from: start, count: count)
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
