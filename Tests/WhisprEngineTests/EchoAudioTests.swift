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
