import AVFoundation
import Foundation
import Testing
import WhisprCore
@testable import WhisprMeetings

private extension PlaybackLevel {
    static func measure(_ track: AudioTrack) async throws -> Self {
        try await measure(track) { part in
            try await MeetingStore.io { try PartFile.samples(part, offset: 0, count: part.sampleCount) }
        }
    }
}

private actor PlayedSamples {
    var values: [Float] = []
    func append(_ samples: [Float]) { values.append(contentsOf: samples) }
}

private func played(_ store: MeetingStore, _ id: UUID, _ channel: Channel, _ range: Span) async throws -> [Float] {
    let result = PlayedSamples()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
    try await store.playbackSamples(id, channel: channel, range: range) { samples in
        let buffer = try RangePlayer.buffer(samples, format: format)
        await result.append(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: samples.count)))
    }
    return await result.values
}

@Test func playbackBringsEighteenDecibelDifferenceWithinThree() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    let range = Span(4_500_000, 4_520_000)!
    var levels: [Double] = []
    for (channel, amplitude) in [(Channel.mic, 655.0), (.remote, 5203.0)] {
        let wave = (0..<24_000).map { Int16((amplitude * sin(Double($0) * .pi / 24)).rounded()) }
        for second in [0, 1, 4] {
            let stop = try await writer.accept(wave, channel: channel, startUS: Int64(second) * 1_000_000)
            try #require(stop == .accepted)
            _ = try await writer.waitForCheckpoint(channel)
        }
    }
    let recording = try await writer.waitForClose(endUS: 5_000_000)
    for track in recording.tracks {
        let raw = try await store.samples(writer.id, channel: track.channel, range: range)
        let original = try track.parts.map { try Data(contentsOf: $0.file) }
        let amplitude = track.channel == .mic ? 655.0 : 5203.0
        let expected = (12000..<12480).map { Int16((amplitude * sin(Double($0) * .pi / 24)).rounded()) }
        #expect(raw == expected)
        let output = try await played(store, writer.id, track.channel, range)
        #expect(raw.count == 480 && output.count == raw.count)
        let rms = sqrt(output.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(output.count))
        levels.append(20 * log10(rms))
        #expect(abs(20 * log10(rms) + 20) < 0.01)
        #expect(try track.parts.map { try Data(contentsOf: $0.file) } == original)
    }
    let difference = abs(levels[0] - levels[1])
    print("Synthetic speech difference (dB):", difference)
    #expect(difference <= 3)
}

private func signalPart(in root: URL, number: Int = 0, start: Int64 = 0, samples: [Int16]) throws -> AudioPart {
    let file = root.appending(path: "synthetic-\(number).wav")
    var data = PartFile.header(samples: samples.count)
    samples.withUnsafeBytes { data.append(contentsOf: $0) }
    try data.write(to: file)
    return AudioPart(number: number, startUS: start, sampleCount: samples.count, file: file, sha256: "")
}

@Test func speechWindowsCrossPartsAndExcludeMissingFrames() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    // Each 100 ms window contains 50 ms of PCM and a 50 ms gap. Padding the gap
    // would reduce the measured RMS or count missing frames as speech.
    var parts: [AudioPart] = []
    for i in 0..<60 {
        parts.append(try signalPart(in: root, number: i, start: Int64(i) * 100_000,
                                    samples: Array(repeating: 256, count: 1200)))
    }
    func track(_ parts: [AudioPart]) -> AudioTrack { AudioTrack(channel: .mic, parts: parts, gaps: []) }
    let levels = PlaybackLevels { _, track in try await PlaybackLevel.measure(track) }
    let id = UUID()
    let under = try await PlaybackLevel.measure(track(Array(parts.dropLast())))
    #expect(under.speechDB == nil && under.gain == 1)
    let measured = try await levels.level(for: id, track: track(parts))
    #expect(abs(try #require(measured.speechDB) - 20 * log10(256.0 / 32768)) < 0.001)
    try FileManager.default.removeItem(at: parts[0].file)
    #expect(try await levels.level(for: id, track: track(parts)).gain == measured.gain)
    await levels.close(id)
    await #expect(throws: MeetingAudioError.self) { try await levels.level(for: id, track: track(parts)) }
}

@Test func limiterHoldsPeaksAndPreservesSilenceAcrossBufferBoundaries() {
    let ceiling = Float(pow(10.0, -1.0 / 20))
    for gain: Float in [1, 8] {
        let tone = (0..<720).map { Int16((32022 * sin(Double($0) * .pi / 120)).rounded()) }
        let source = [Int16](repeating: 64, count: 480) + tone
            + [Int16](repeating: 0, count: 720) + [Int16](repeating: -64, count: 7200)
        var limiter = PlaybackLimiter(gain: gain)
        var output: [Float] = []
        for start in stride(from: 0, to: source.count, by: 53) {
            output += limiter.process(Array(source[start..<min(start + 53, source.count)]))
        }
        output += limiter.process([], final: true)
        #expect(output.count == source.count)
        let peak = output.map { abs($0) }.max()!
        #expect(peak <= ceiling && peak > ceiling - 0.001)
        #expect(output[1200..<1920].allSatisfy { $0 == 0 })
        #expect(output[1920...].allSatisfy { abs($0) <= 64 * gain / 32768 })
        #expect(abs(output.last! + 64 * gain / 32768) < 0.0001)
        #expect(output[0].bitPattern == (64 * gain / 32768).bitPattern)
        // A limiter reduces quiet neighbours before an overload. Hard clipping
        // would leave them unchanged and flatten adjacent samples at the crest.
        #expect(output[479] < output[0])
        #expect(output[539] < output[540] && output[540] > output[541])
        print("Synthetic limited peak (dBFS):", 20 * log10(peak))
    }
}

@Test func percentileAndGainBounds() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for (value, expected) in [(Int16(60), 24.0), (32767, -12.0), (1000, 20 * log10(3276.8 / 1000))] {
        let speech = Array(repeating: value, count: 27 * 2400) + Array(repeating: Int16.max, count: 3 * 2400)
        let a = try signalPart(in: root, samples: Array(speech.prefix(1000)))
        let b = try signalPart(in: root, number: 1, start: PCMClock.time(1000), samples: Array(speech.dropFirst(1000)))
        let level = try await PlaybackLevel.measure(AudioTrack(channel: .remote, parts: [a,b], gaps: []))
        #expect(abs(20 * log10(Double(level.gain)) - expected) < 0.001)
    }
}

@Test func measuresSyntheticHourFromRecordedParts() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let samples = (0..<72_000).map { Int16((500 * sin(Double($0) * .pi / 24)).rounded()) }
    var parts: [AudioPart] = []
    for i in 0..<1200 {
        parts.append(try signalPart(in: root, number: i, start: Int64(i) * 3_000_000, samples: samples))
    }
    let track = AudioTrack(channel: .mic, parts: parts, gaps: [])
    let start = ContinuousClock.now
    let measured = try await PlaybackLevel.measure(track)
    print("Synthetic hour (1200 parts, 86400000 samples):", start.duration(to: .now))
    #expect(abs(try #require(measured.speechDB) - 20 * log10(500 / sqrt(2.0) / 32768)) < 0.01)
}

@Test func sparseSpeechUsesUnityGainAndStillLimitsItsLonePeak() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    var pcm = (0..<24000).map { Int16($0 % 541 - 270) }
    pcm[12_000] = -32_022
    _ = try await writer.accept(pcm, channel: .mic, startUS: 0)
    _ = try await writer.waitForClose(endUS: 1_000_000)
    let output = try await played(store, writer.id, .mic, Span(0, 1_000_000)!)
    #expect(output.count == pcm.count)
    #expect(output.prefix(10_000).map(\.bitPattern) == pcm.prefix(10_000).map { (Float($0) / 32768).bitPattern })
    #expect(abs(output[12_000]) <= pow(Float(10), -1 / 20))
    #expect(abs(output[12_000]) > 0.89)
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(0, 1_000_000)!) == pcm)
}

private extension PlaybackLevels {
    func join(_ id: UUID, _ track: AudioTrack, entered: AsyncStream<Void>.Continuation) async throws {
        entered.yield(())
        _ = try await level(for: id, track: track)
    }

    func cancelListener(_ task: Task<Void, Never>) { task.cancel() }
}

@Test func cancelledPlaybackStopsWaitingWhileAnotherListenerFinishesTheSameScan() async throws {
    let (started, signalStart) = AsyncStream<Void>.makeStream()
    let (finish, release) = AsyncStream<Void>.makeStream()
    let levels = PlaybackLevels { _, _ in
        signalStart.yield(())
        for await _ in finish { break }
        try Task.checkCancellation()
        return PlaybackLevel(speechDB: -37)
    }
    let track = AudioTrack(channel: .mic, parts: [], gaps: [])
    let id = UUID()
    let first = Task { try await levels.level(for: id, track: track) }
    await started.first { _ in true }
    defer { release.finish() }
    let (events, signal) = AsyncStream<String>.makeStream()
    let (joining, entered) = AsyncStream<Void>.makeStream()
    let second = Task {
        do {
            try await levels.join(id, track, entered: entered)
            signal.yield("completed")
        } catch is CancellationError { signal.yield("cancelled") }
        catch { signal.yield("unexpected error") }
    }
    // Cancel on the level actor so its second listener has reached suspension.
    await joining.first { _ in true }
    await levels.cancelListener(second)
    let event = try await withTestWatchdog("cancelled listener to finish while the scan is held") {
        await events.first { _ in true }
    }
    release.finish()
    #expect(event == "cancelled")
    #expect(try await first.value.speechDB == -37)
    await second.value
    signalStart.finish()
    var scans = 0
    for await _ in started { scans += 1 }
    #expect(scans == 0) // The first start was already consumed.
}

@Test func cancellingLastPlaybackCancelsTheScanAndAllowsRetry() async throws {
    let (started, signalStart) = AsyncStream<Void>.makeStream()
    let (stopped, signalStop) = AsyncStream<Void>.makeStream()
    let (finish, release) = AsyncStream<Void>.makeStream()
    let levels = PlaybackLevels { _, _ in
        signalStart.yield(())
        for await _ in finish { break }
        if Task.isCancelled { signalStop.yield(()) }
        try Task.checkCancellation()
        return PlaybackLevel(speechDB: -37)
    }
    let track = AudioTrack(channel: .mic, parts: [], gaps: [])
    let id = UUID()
    let first = Task { try await levels.level(for: id, track: track) }
    await started.first { _ in true }
    defer { release.finish() }
    first.cancel()
    let scanStopped: Void? = try await withTestWatchdog("last listener cancellation to stop the scan") {
        await stopped.first { _ in true }
    }
    release.finish()
    #expect(scanStopped != nil)
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(try await levels.level(for: id, track: track).speechDB == -37)
}
