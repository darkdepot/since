@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import WhisprAnalysis
import WhisprCore
import WhisprMeetings

private actor ChunkLog {
    var sizes: [Int] = []
    func clean(_ mic: [Float], _ reference: [Float]) -> [Float] {
        sizes.append(mic.count)
        return Array(repeating: 0.5, count: mic.count)
    }
}

private func constantFile(in dir: URL, frames: Int, sample: Float) throws -> URL {
    let url = dir.appending(path: UUID().uuidString + ".wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
    buffer.floatChannelData![0].initialize(repeating: sample, count: 16_000)
    for start in stride(from: 0, to: frames, by: 16_000) {
        buffer.frameLength = UInt32(min(16_000, frames - start))
        try file.write(from: buffer)
    }
    return url
}

@Test func echoCleanerWarmsAdjacentChunksResetsAtEitherGapAndRebuildAndKeepsTail() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000
    let micFile = try constantFile(in: dir, frames: 70 * rate, sample: 0.25)
    let macFile = try constantFile(in: dir, frames: 69 * rate + rate / 2, sample: 0.125)
    let mic = EchoAudio.Track(file: micFile, end: 70 * rate, gaps: [66 * rate..<67 * rate])
    let mac = EchoAudio.Track(file: macFile, end: 69 * rate + rate / 2, gaps: [63 * rate..<64 * rate])
    let audio = EchoAudio(mic: mic, remote: mac, rebuilds: [65 * rate, 69 * rate], micEndUS: 70_000_000)
    let log = ChunkLog()
    let cleaner = EchoCleaner { await log.clean($0, $1) }
    let url = try await cleaner.write(audio, interval: Span(0, 70_000_000)!, leadUS: 0, in: dir)
    let file = try AVAudioFile(forReading: url)
    #expect(file.length == 70 * rate)
    let output = EchoAudio.Track(file: url, end: Int(file.length), gaps: [])
    for (second, sample) in [(62, Float(0.5)), (63, 0.25), (64, 0.5), (66, 0), (67, 0.5), (69, 0.5)] {
        #expect(try output.read(second * rate..<second * rate + 1) == [sample])
    }
    #expect(await log.sizes.sorted() == ([1, 1, 2, 7, 60].map { $0 * rate } + [rate / 2]).sorted())
    #expect(try output.read(mac.end..<mic.end) == mic.read(mac.end..<mic.end))
    #expect(try mac.read(63 * rate..<63 * rate + 2) == [0, 0])
    #expect(try mac.read(70 * rate..<70 * rate + 2) == [0, 0])
}

private let echoModelRoot = ProcessInfo.processInfo.environment["WHISPR_ECHO_TEST_KIT"].map { URL(filePath: $0) }

@Test(.enabled(if: echoModelRoot.map { (try? ModelKit(root: $0).echoModelDirectory()) != nil } ?? false))
func echoCleanerRunsPinnedLocalModelOnGeneratedAudio() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = try constantFile(in: dir, frames: 16_000, sample: 0.03125)
    let track = EchoAudio.Track(file: file, end: 16_000, gaps: [])
    let audio = EchoAudio(mic: track, remote: track, rebuilds: [], micEndUS: 1_000_000)
    let cleaner = try EchoCleaner(kit: ModelKit(root: #require(echoModelRoot)))
    let output = try await cleaner.write(audio, interval: Span(0, 1_000_000)!, leadUS: 20_000, in: dir)
    #expect(try AVAudioFile(forReading: output).length == 16_000)
}

@Test func quietMacUsesWholeRecordedFramesAndTheSamePrerollForBothSources() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    func word(_ text: String, _ start: Int64, _ end: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(start, end)!)
    }
    let url = try constantFile(in: dir, frames: 48_001, sample: 0.001)
    // A single missing sample invalidates its whole frame [1.00, 1.02).
    let quiet = try QuietMac(track: .init(file: url, end: 48_001, gaps: [16_017..<16_018]))
    #expect(quiet.contains(word("порог", 800_000, 1_000_000)))
    #expect(!quiet.contains(word("пропуск", 800_000, 1_000_001)))
    #expect(!quiet.contains(word("хвост", 2_900_000, 3_000_001)))
    #expect(!quiet.contains(word("начало", 499_999, 530_000)))
    let loudFile = try constantFile(in: dir, frames: 48_000, sample: Float(0.001).nextUp)
    let loud = try QuietMac(track: .init(file: loudFile, end: 48_000, gaps: []))
    #expect(!loud.contains(word("порог", 800_000, 900_000)))

    let varying = dir.appending(path: "reference.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    do {
        let file = try AVAudioFile(forWriting: varying, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        let samples = buffer.floatChannelData![0]
        samples.initialize(repeating: 0, count: 48_000)
        samples.advanced(by: 16_000).update(repeating: 0.5, count: 3_200) // [1.0, 1.2)
        try file.write(from: buffer)
    }
    let reference = try QuietMac(track: .init(file: varying, end: 48_000, gaps: []))
    let taken = word("первое", 800_000, 990_000)
    let during = word("второе", 1_100_000, 1_210_000)
    let after = word("третье", 1_400_000, 1_450_000)
    let overlap = word("пересечение", 980_000, 1_010_000)
    let shifted = word("первое", 1_000_000, 1_050_000)
    let silent = word("лишнее", 2_000_000, 2_100_000)
    let output = reference.microphone(raw: [during, taken, after], copy: [silent, shifted, overlap, after])
    #expect(output.map(\.text) == ["первое", "первое", "третье"])
    #expect(output.map(\.span) == [taken.span, shifted.span, after.span])
    #expect(!reference.contains(after))
    #expect(reference.contains(word("граница", 1_700_000, 1_750_000)))
}

@Test func alignmentMeasuresBothSignsAndRejectsUnrelatedAudioPerOutput() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let section = 20 * 16_000, count = 4 * section
    var seed: UInt32 = 29
    func noise() -> Float {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Float(Int16(truncatingIfNeeded: seed >> 16)) / 65_536
    }
    let mac = (0..<count).map { _ in noise() }
    let shifts = [8000, -4800, 0]
    let mic: [Float] = (0..<count).map { frame in
        let part = frame / section
        guard part < shifts.count else { return noise() }
        let index = frame - shifts[part]
        return (part * section..<(part + 1) * section).contains(index) ? mac[index] : 0
    }
    func track(_ samples: [Float]) throws -> EchoAudio.Track {
        let url = dir.appending(path: UUID().uuidString + ".wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count))!
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        try writer.write(from: buffer)
        return EchoAudio.Track(file: url, end: samples.count, gaps: [])
    }
    let audio = try EchoAudio(mic: track(mic), remote: track(mac), rebuilds: [], micEndUS: 80_000_000,
                              outputStartsUS: [0, 20_000_000, 40_000_000, 60_000_000])
    var incomplete = audio
    incomplete.rebuildJournalComplete = false
    #expect(try EchoAlignment.measure(incomplete) == audio.outputStartsUS.map { EchoPart(startUS: $0) })
    let parts = try EchoAlignment.measure(audio)
    #expect(parts.map(\.measured) == [true, true, true, false])
    let leads: [Int64] = [-460_000, 340_000, 40_000, 40_000]
    #expect(zip(parts, leads).allSatisfy { abs($0.leadUS - $1) <= 125 })
    let cleaner = EchoCleaner { _, reference in reference }
    let url = try await cleaner.write(audio, interval: Span(0, 80_000_000)!, parts: parts, in: dir)
    let file = try AVAudioFile(forReading: url)
    #expect(file.length == count)
    let output = EchoAudio.Track(file: url, end: count, gaps: [])
    for (frame, offset) in [(section - 1, -7360), (section, 5440), (section * 2, 640)] {
        let sample = try #require(output.read(frame..<frame + 1).first)
        #expect(abs(sample - mac[frame + offset]) <= 1.0 / 32768)
    }
}

@Test func echoCleanerZerosAlmostSilenceBeyondMarginAndKeepsSpeechEdgesAndBypass() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000
    let frame = 320 // 20 ms
    let total = 4 * rate // 4.0 s: [0, 3.0) cleaned, [3.0, 4.0) bypass (past remote.end)
    let minus80: Float = 0.0001 // -80 dBFS (~3.28 LSB in PCM16, non-zero)
    let minus60: Float = 0.001  // -60 dBFS (at threshold)
    let minus50: Float = 0.0031622776 // -50 dBFS (speech)

    var micSamples = [Float](repeating: minus80, count: total)
    // Speech at [1.0s, 1.4s) -> frames 50..<70. 200 ms edges are [0.8s, 1.0s) and [1.4s, 1.6s).
    for i in (50 * frame)..<(70 * frame) { micSamples[i] = minus50 }
    // Exact -60 dBFS plateau far from speech at [2.2s, 2.6s) -> frames 110..<130.
    for i in (110 * frame)..<(130 * frame) { micSamples[i] = minus60 }

    func writeFloatWAV(_ samples: [Float]) throws -> URL {
        let url = dir.appending(path: UUID().uuidString + ".wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count))!
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        try writer.write(from: buffer)
        return url
    }

    let micURL = try writeFloatWAV(micSamples)
    let macURL = try writeFloatWAV([Float](repeating: 0, count: 3 * rate))
    let audio = EchoAudio(
        mic: EchoAudio.Track(file: micURL, end: total, gaps: []),
        remote: EchoAudio.Track(file: macURL, end: 3 * rate, gaps: []),
        rebuilds: [],
        micEndUS: 4_000_000
    )
    let cleaner = EchoCleaner { mic, _ in mic }
    let outURL = try await cleaner.write(audio, interval: Span(0, 4_000_000)!, leadUS: 0, in: dir)
    let output = EchoAudio.Track(file: outURL, end: total, gaps: [])
    let quantized: (Float) -> Float = { Float((Double($0) * 32_768).rounded()) / 32_768 }

    // [0.0s, 0.8s): > 200 ms before speech -> all zeros.
    #expect(try output.read(0..<(40 * frame)).allSatisfy { $0 == 0 })
    // [0.8s, 1.0s): 200 ms pre-roll edge -> matches cleaner output (non-zero -80 dBFS).
    let preEdge = try output.read((40 * frame)..<(50 * frame))
    #expect(preEdge.allSatisfy { abs($0 - quantized(minus80)) <= 1.0 / 32_768 && $0 != 0 })
    // [1.0s, 1.4s): -50 dBFS speech -> matches cleaner output.
    let speech = try output.read((50 * frame)..<(70 * frame))
    #expect(speech.allSatisfy { abs($0 - quantized(minus50)) <= 1.0 / 32_768 })
    // [1.4s, 1.6s): 200 ms post-roll edge -> matches cleaner output (non-zero -80 dBFS).
    let postEdge = try output.read((70 * frame)..<(80 * frame))
    #expect(postEdge.allSatisfy { abs($0 - quantized(minus80)) <= 1.0 / 32_768 && $0 != 0 })
    // [1.6s, 2.2s): > 200 ms after speech (-80 dBFS) -> all zeros.
    #expect(try output.read((80 * frame)..<(110 * frame)).allSatisfy { $0 == 0 })
    // [2.2s, 2.6s): exact -60 dBFS far from speech -> all zeros.
    #expect(try output.read((110 * frame)..<(130 * frame)).allSatisfy { $0 == 0 })
    // [2.6s, 3.0s): -80 dBFS far from speech -> all zeros.
    #expect(try output.read((130 * frame)..<(150 * frame)).allSatisfy { $0 == 0 })
    // [3.0s, 4.0s): bypass region (cleanup not applied) -> -80 dBFS NOT zeroed.
    let bypass = try output.read((3 * rate)..<(4 * rate))
    #expect(bypass.allSatisfy { abs($0 - quantized(minus80)) <= 1.0 / 32_768 && $0 != 0 })
}

@Test func echoCleanerSilenceGatePreservesMarginAcrossSixtySecondChunkBoundary() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000
    let frame = 320 // 20 ms
    let total = 62 * rate
    let minus80: Float = 0.0001
    let minus50: Float = 0.0031622776
    var micSamples = [Float](repeating: minus80, count: total)
    // Loud frame right at [60.0s, 60.02s) (start of second 60s chunk):
    // must keep 200 ms pre-roll [59.8s, 60.0s) in chunk 1 AND 200 ms post-roll [60.02s, 60.22s) in chunk 2.
    for i in (60 * rate)..<(60 * rate + frame) { micSamples[i] = minus50 }

    let micURL = dir.appending(path: "mic.wav")
    let macURL = dir.appending(path: "mac.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    for (url, samples) in [(micURL, micSamples), (macURL, [Float](repeating: 0.05, count: total))] {
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count))!
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        try writer.write(from: buffer)
    }
    let audio = EchoAudio(
        mic: EchoAudio.Track(file: micURL, end: total, gaps: []),
        remote: EchoAudio.Track(file: macURL, end: total, gaps: []),
        rebuilds: [],
        micEndUS: 62_000_000
    )
    let cleaner = EchoCleaner { mic, _ in mic }
    let outURL = try await cleaner.write(audio, interval: Span(0, 62_000_000)!, leadUS: 0, in: dir)
    let output = EchoAudio.Track(file: outURL, end: total, gaps: [])

    #expect(try output.read(0..<(60 * rate - 10 * frame)).allSatisfy { $0 == 0 })
    #expect(try output.read((60 * rate - 10 * frame)..<(60 * rate)).allSatisfy { $0 != 0 })
    #expect(try output.read((60 * rate + frame)..<(60 * rate + 11 * frame)).allSatisfy { $0 != 0 })
    #expect(try output.read((60 * rate + 11 * frame)..<total).allSatisfy { $0 == 0 })
}

@Test func echoCleanerSilenceGatePreservesMarginAcrossShortMacGap() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000
    let frame = 320 // 20 ms
    let total = 5 * rate
    let minus80: Float = 0.0001
    let minus50: Float = 0.0031622776
    var micSamples = [Float](repeating: minus80, count: total)
    // Post-roll test: loud frame [1.98s, 2.00s) (frame 99), short Mac gap [2.00s, 2.04s) (frames 100..<102).
    // Frames 102..<110 ([2.04s, 2.20s)) stay within 200 ms of frame 99 and must NOT be zeroed.
    for i in (99 * frame)..<(100 * frame) { micSamples[i] = minus50 }
    // Pre-roll test: short Mac gap [3.00s, 3.04s) (frames 150..<152), loud frame [3.04s, 3.06s) (frame 152).
    // Frames 142..<150 ([2.84s, 3.00s)) stay within 200 ms before frame 152 and must NOT be zeroed.
    for i in (152 * frame)..<(153 * frame) { micSamples[i] = minus50 }

    let micURL = dir.appending(path: "mic.wav")
    let macURL = dir.appending(path: "mac.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    for (url, samples) in [(micURL, micSamples), (macURL, [Float](repeating: 0.05, count: total))] {
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count))!
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        try writer.write(from: buffer)
    }
    let audio = EchoAudio(
        mic: EchoAudio.Track(file: micURL, end: total, gaps: []),
        remote: EchoAudio.Track(file: macURL, end: total, gaps: [(100 * frame)..<(102 * frame), (150 * frame)..<(152 * frame)]),
        rebuilds: [],
        micEndUS: 5_000_000
    )
    let cleaner = EchoCleaner { mic, _ in mic }
    let outURL = try await cleaner.write(audio, interval: Span(0, 5_000_000)!, leadUS: 0, in: dir)
    let output = EchoAudio.Track(file: outURL, end: total, gaps: [])

    // Post-roll across [2.00s, 2.04s) Mac gap:
    #expect(try output.read((102 * frame)..<(110 * frame)).allSatisfy { $0 != 0 })
    #expect(try output.read((110 * frame)..<(142 * frame)).allSatisfy { $0 == 0 })
    // Pre-roll across [3.00s, 3.04s) Mac gap:
    #expect(try output.read((142 * frame)..<(150 * frame)).allSatisfy { $0 != 0 })
    #expect(try output.read((163 * frame)..<total).allSatisfy { $0 == 0 })
}

private func deterministicNoise(count: Int, seed initial: UInt32, scale: Float = 0.25) -> [Float] {
    var state = initial
    return (0..<count).map { _ in
        state = state &* 1_664_525 &+ 1_013_904_223
        let unit = Float(Int16(truncatingIfNeeded: state >> 16)) / 32_768.0
        return unit * scale
    }
}

private func applyRoomImpulse(reference: [Float], taps: [(lag: Int, gain: Float)]) -> [Float] {
    var echo = [Float](repeating: 0, count: reference.count)
    for (lag, gain) in taps {
        for i in 0..<reference.count {
            let src = i - lag
            if src >= 0 && src < reference.count {
                echo[i] += gain * reference[src]
            }
        }
    }
    return echo
}

private func segmentEnergy(_ samples: [Float], in range: Range<Int>) -> Double {
    var total = 0.0
    for i in range {
        let v = Double(samples[i])
        total += v * v
    }
    return total
}

@Test func linearEchoSubtractorAttenuatesRoomEchoByAtLeast15dBAndPreservesOverlappingVoiceWithin1dB() throws {
    let rate = 16_000
    let total = 30 * rate // 30 s exercises 20 s windows stepped every 10 s with triangular blending.

    // Broadband far-end reference with speech-like amplitude modulation.
    var reference = deterministicNoise(count: total, seed: 101, scale: 0.22)
    for i in 0..<total {
        let sec = Double(i) / Double(rate)
        let envelope: Float = (sin(sec * 2.1) > -0.3) ? 1.0 : 0.05
        reference[i] *= envelope
    }

    // Synthetic room impulse response: 40 ms direct path + early reflections + decaying reverb tail.
    var taps: [(lag: Int, gain: Float)] = [
        (640, 0.45),
        (740, -0.22),
        (910, 0.16),
        (1_240, -0.11),
        (1_680, 0.08),
        (2_250, -0.05),
        (3_100, 0.03)
    ]
    for k in stride(from: 800, to: 3_600, by: 173) {
        let decay = Float(exp(-Double(k - 640) / 900.0)) * 0.04
        taps.append((k, (k % 2 == 0) ? decay : -decay))
    }
    let echo = applyRoomImpulse(reference: reference, taps: taps)

    // Independent near-end voice active during two double-talk intervals.
    var voice = [Float](repeating: 0, count: total)
    let rawVoice = deterministicNoise(count: total, seed: 709, scale: 0.18)
    let doubleTalkRanges = [
        (5 * rate)..<(8 * rate),
        (17 * rate)..<(20 * rate)
    ]
    for range in doubleTalkRanges {
        for i in range {
            voice[i] = rawVoice[i]
        }
    }

    var mic = [Float](repeating: 0, count: total)
    for i in 0..<total { mic[i] = echo[i] + voice[i] }

    let cleaned = try LinearEchoSubtractor.subtract(mic: mic, reference: reference)
    #expect(cleaned.count == total)

    // Measure echo suppression on echo-only regions (away from the initial 0.25 s reverb transient).
    let echoOnlyRanges = [
        (1 * rate)..<(5 * rate),
        (9 * rate)..<(16 * rate),
        (21 * rate)..<(29 * rate)
    ]
    var echoBefore = 0.0
    var echoAfter = 0.0
    for range in echoOnlyRanges {
        echoBefore += segmentEnergy(echo, in: range)
        echoAfter += segmentEnergy(cleaned, in: range)
    }
    let attenuationDB = 10.0 * log10(echoBefore / max(echoAfter, 1e-18))
    #expect(attenuationDB >= 15.0)

    // Measure near-end voice preservation during simultaneous speech.
    var voiceBefore = 0.0
    var outputDuringVoice = 0.0
    var residualDuringVoice = 0.0
    for range in doubleTalkRanges {
        voiceBefore += segmentEnergy(voice, in: range)
        outputDuringVoice += segmentEnergy(cleaned, in: range)
        for i in range {
            let diff = Double(cleaned[i] - voice[i])
            residualDuringVoice += diff * diff
        }
    }
    let voiceLevelDeltaDB = abs(10.0 * log10(outputDuringVoice / voiceBefore))
    let voiceResidualRatioDB = 10.0 * log10(residualDuringVoice / voiceBefore)
    #expect(voiceLevelDeltaDB <= 1.0)
    #expect(voiceResidualRatioDB <= -12.0)

    // Verify acausal echo (within 512 samples before zero) is also attenuated >= 15 dB.
    let acausalEcho = applyRoomImpulse(reference: reference, taps: [(-120, 0.35), (40, -0.2)])
    let acausalCleaned = try LinearEchoSubtractor.subtract(mic: acausalEcho, reference: reference)
    let acausalRange = (1 * rate)..<(29 * rate)
    let acausalAttenuationDB = 10.0 * log10(
        segmentEnergy(acausalEcho, in: acausalRange) / max(segmentEnergy(acausalCleaned, in: acausalRange), 1e-18)
    )
    #expect(acausalAttenuationDB >= 15.0)
}

@Test func linearEchoSubtractorPreservesSilentReferenceShortChunksAndChunkBoundaries() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000

    func writeFloatWAV(_ samples: [Float]) throws -> URL {
        let url = dir.appending(path: UUID().uuidString + ".wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(min(samples.count, 64_000)))!
        var offset = 0
        while offset < samples.count {
            let n = min(Int(buffer.frameCapacity), samples.count - offset)
            samples.withUnsafeBufferPointer { src in
                buffer.floatChannelData![0].update(from: src.baseAddress!.advanced(by: offset), count: n)
            }
            buffer.frameLength = UInt32(n)
            try writer.write(from: buffer)
            offset += n
        }
        return url
    }

    // 1. Silent reference: microphone passes through bit-for-bit unchanged.
    let voiceShort = deterministicNoise(count: 10 * rate, seed: 33, scale: 0.2)
    let zeroRef = [Float](repeating: 0, count: voiceShort.count)
    #expect(try LinearEchoSubtractor.subtract(mic: voiceShort, reference: zeroRef) == voiceShort)

    // 1b. Partially silent reference (first 20 s silent, last 10 s active): silent region passes unchanged.
    let mixedCount = 30 * rate
    var mixedRef = [Float](repeating: 0, count: mixedCount)
    let tailNoise = deterministicNoise(count: 10 * rate, seed: 44, scale: 0.2)
    mixedRef.replaceSubrange((20 * rate)..<mixedCount, with: tailNoise)
    let mixedVoice = deterministicNoise(count: mixedCount, seed: 66, scale: 0.15)
    let mixedEcho = applyRoomImpulse(reference: mixedRef, taps: [(640, 0.4)])
    var mixedMic = [Float](repeating: 0, count: mixedCount)
    for i in 0..<mixedCount { mixedMic[i] = mixedVoice[i] + mixedEcho[i] }
    let mixedOut = try LinearEchoSubtractor.subtract(mic: mixedMic, reference: mixedRef)
    #expect(Array(mixedOut[0..<(10 * rate)]) == Array(mixedMic[0..<(10 * rate)]))
    #expect(mixedOut.allSatisfy { $0.isFinite })

    // 2. Chunks shorter than 20 seconds (including shorter than one FFT window): exact length, no NaN/Inf.
    for seconds in [0.5, 1.0, 4.0, 14.0] {
        let n = Int(seconds * Double(rate))
        let ref = deterministicNoise(count: n, seed: 55, scale: 0.2)
        let echo = applyRoomImpulse(reference: ref, taps: [(640, 0.4), (1_100, -0.15)])
        let out = try LinearEchoSubtractor.subtract(mic: echo, reference: ref)
        #expect(out.count == n)
        #expect(out.allSatisfy { $0.isFinite })
        if seconds >= 4.0 {
            let inner = (rate / 2)..<(n - rate / 2)
            let dropDB = 10.0 * log10(segmentEnergy(echo, in: inner) / max(segmentEnergy(out, in: inner), 1e-18))
            #expect(dropDB >= 15.0)
        }
    }

    // 3. EchoCleaner.write passes subtracted mic and original ref to enhance, keeps bypass unchanged,
    // and produces no sample loss or discontinuity across the 60 s chunk boundary.
    let total = 65 * rate
    let ref = deterministicNoise(count: total, seed: 88, scale: 0.2)
    let echo = applyRoomImpulse(reference: ref, taps: [(640, 0.45), (960, -0.2)])
    let toneFreq = 440.0
    let voiceTone: [Float] = (0..<total).map { i in
        0.15 * Float(sin(2.0 * .pi * toneFreq * Double(i) / Double(rate)))
    }
    var mic = [Float](repeating: 0, count: total)
    for i in 0..<total { mic[i] = echo[i] + voiceTone[i] }

    let micURL = try writeFloatWAV(mic)
    let macURL = try writeFloatWAV(ref)
    let audio = EchoAudio(
        mic: EchoAudio.Track(file: micURL, end: total, gaps: []),
        remote: EchoAudio.Track(file: macURL, end: total, gaps: []),
        rebuilds: [],
        micEndUS: Int64(total) * 125 / 2
    )

    actor RefCheck {
        var sawOriginalRef = true
        var sawReducedMic = true
        var callCount = 0
        func record(mic: [Float], ref: [Float], fullRef: [Float]) {
            callCount += 1
            // Chunk 1 is [0, 60s) (960,000 samples); chunk 2 is [56s, 65s) (144,000 samples).
            let expectedSlice: ArraySlice<Float> = mic.count == 60 * 16_000
                ? fullRef[0..<mic.count]
                : fullRef[(fullRef.count - mic.count)..<fullRef.count]
            if ref.count != expectedSlice.count {
                sawOriginalRef = false
            } else {
                var maxDiff: Float = 0
                for (a, b) in zip(ref, expectedSlice) {
                    maxDiff = max(maxDiff, abs(a - b))
                }
                if maxDiff > 1e-4 { sawOriginalRef = false }
            }
            let micRMS = sqrt(segmentEnergy(mic, in: 0..<mic.count) / Double(mic.count))
            // Pure tone RMS is ~0.106; uncleaned echo+tone RMS would be ~0.145+.
            if micRMS > 0.125 { sawReducedMic = false }
        }
        func result() -> (Int, Bool, Bool) { (callCount, sawOriginalRef, sawReducedMic) }
    }
    let check = RefCheck()
    let cleaner = EchoCleaner { cleanedMic, passedRef in
        await check.record(mic: cleanedMic, ref: passedRef, fullRef: ref)
        return cleanedMic
    }
    let outURL = try await cleaner.write(audio, interval: Span(0, audio.micEndUS)!, leadUS: 0, in: dir)
    let outFile = try AVAudioFile(forReading: outURL)
    #expect(Int(outFile.length) == total)
    let (calls, sawOriginalRef, sawReducedMic) = await check.result()
    #expect(calls == 2 && sawOriginalRef && sawReducedMic)

    // Verify continuity right across the 60 s chunk boundary (frame 960,000).
    let boundary = 60 * rate
    let outputTrack = EchoAudio.Track(file: outURL, end: total, gaps: [])
    let window = try outputTrack.read((boundary - 200)..<(boundary + 200))
    let expectedWindow = Array(voiceTone[(boundary - 200)..<(boundary + 200)])
    let errEnergy = zip(window, expectedWindow).reduce(0.0) { $0 + Double($1.0 - $1.1) * Double($1.0 - $1.1) }
    let sigEnergy = segmentEnergy(expectedWindow, in: 0..<expectedWindow.count)
    #expect(10.0 * log10(errEnergy / sigEnergy) <= -15.0)
    // Sample-to-sample step right at the boundary matches the smooth 440 Hz tone without a click.
    let stepAtBoundary = abs(window[200] - window[199])
    let maxExpectedStep = Float(0.15 * 2.0 * .pi * toneFreq / Double(rate)) + 0.02
    #expect(stepAtBoundary <= maxExpectedStep)
}

@Test func dropSilentWordsRemovesWordsOnSilenceAndKeepsQuietAndBoundaryWords() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let rate = 16_000
    let total = 6 * rate
    var samples = [Float](repeating: 0, count: total)

    // [1.0s, 1.4s): exact -60 dBFS (at threshold, NOT louder than -60 dBFS).
    for i in (1 * rate)..<(1 * rate + 6_400) { samples[i] = 0.001 }
    // [2.0s, 2.4s): quiet speech louder than threshold (-56 dBFS ~= 0.00158).
    for i in (2 * rate)..<(2 * rate + 6_400) { samples[i] = 0.0016 }
    // [4.0s, 4.4s): normal speech (-30 dBFS ~= 0.0316).
    for i in (4 * rate)..<(4 * rate + 6_400) { samples[i] = 0.032 }

    let url = dir.appending(path: "cleaned.wav")
    do {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(total))!
        buffer.floatChannelData![0].update(from: samples, count: total)
        buffer.frameLength = UInt32(total)
        try writer.write(from: buffer)
    }

    func w(_ text: String, _ startUS: Int64, _ endUS: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(startUS, endUS)!)
    }

    let words = [
        w("мм", 200_000, 350_000),            // pure digital silence -> drop
        w("окей", 1_100_000, 1_300_000),      // exact -60 dBFS -> drop
        w("тихо", 2_100_000, 2_300_000),      // -56 dBFS (louder than -60 dBFS) -> keep
        w("далеко-до", 3_700_000, 3_880_000), // ends 120 ms before 4.0s -> drop
        w("рядом-до", 3_800_000, 3_920_000),  // ends 80 ms before 4.0s (within 100 ms) -> keep
        w("рядом-после", 4_480_000, 4_600_000), // starts 80 ms after 4.4s (within 100 ms) -> keep
        w("далеко-после", 4_520_000, 4_700_000) // starts 120 ms after 4.4s -> drop
    ]

    let kept = try EchoCleaner.dropSilentWords(words, in: url)
    #expect(kept.map(\.text) == ["тихо", "рядом-до", "рядом-после"])
}

@Test func linearEchoSubtractorProcessesSixtySecondsWithinOneSecondInRelease() throws {
    let rate = 16_000
    let total = 60 * rate
    let ref = deterministicNoise(count: total, seed: 202, scale: 0.22)
    let echo = applyRoomImpulse(reference: ref, taps: [(640, 0.45), (960, -0.2), (1_500, 0.12), (2_400, -0.06)])
    let voice = deterministicNoise(count: total, seed: 303, scale: 0.15)
    var mic = [Float](repeating: 0, count: total)
    for i in 0..<total {
        // Double-talk in [20s, 30s), echo-only elsewhere.
        mic[i] = echo[i] + (((20 * rate)..<(30 * rate)).contains(i) ? voice[i] : 0)
    }

    // Warm up FFT/window static initialization, then measure 60-second subtraction.
    _ = try LinearEchoSubtractor.subtract(mic: Array(mic.prefix(2 * rate)), reference: Array(ref.prefix(2 * rate)))
    let clock = ContinuousClock()
    let start = clock.now
    let cleaned = try LinearEchoSubtractor.subtract(mic: mic, reference: ref)
    let elapsed = start.duration(to: clock.now)
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18

    #expect(cleaned.count == total)
    let echoDropDB = 10.0 * log10(
        segmentEnergy(echo, in: (2 * rate)..<(18 * rate)) / max(segmentEnergy(cleaned, in: (2 * rate)..<(18 * rate)), 1e-18)
    )
    #expect(echoDropDB >= 15.0)
    #if !DEBUG
    print(String(format: "LinearEchoSubtractor 60s release elapsed: %.4f s (%.1f ms)", seconds, seconds * 1000))
    #expect(seconds < 1.0)
    #else
    _ = seconds
    #endif
}
