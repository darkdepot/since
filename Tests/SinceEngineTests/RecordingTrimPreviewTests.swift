import AVFoundation
import Foundation
import GRDB
import Testing
import WhisprCore
@testable import WhisprMeetings

/// The «Trim or split» window reads the wave, long silences and a mix of both tracks.
struct RecordingTrimPreviewTests {
    let files = FileManager.default

    private func tone(_ amplitude: Double, count: Int = 24_000, period: Double = 80) -> [Int16] {
        (0..<count).map { Int16((amplitude * sin(Double($0) * 2 * .pi / period)).rounded()) }
    }

    /// Nine seconds: speech in seconds 0 and 7–8 on the Mac track, near silence between them.
    private func call(_ store: MeetingStore, micBlipSecond: Int? = nil, noiseAmplitude: Double = 20) async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        for channel in [Channel.mic, .remote] {
            for second in 0..<9 {
                let samples: [Int16]
                if channel == .remote, [0, 7, 8].contains(second) { samples = tone(6_000) }
                else if channel == .mic, second == micBlipSecond { samples = tone(3_000, count: 12_000) + tone(0, count: 12_000) }
                else if channel == .remote { samples = tone(noiseAmplitude, period: 7) }
                else { samples = Array(repeating: 0, count: 24_000) }
                try await recorder.requireAccepted(samples, channel: channel, startUS: Int64(second) * 1_000_000)
                try await recorder.requireCheckpoint(channel, atLeast: Int64(second + 1) * 1_000_000)
            }
        }
        _ = try await recorder.waitForClose(endUS: 9_000_000)
        let key = try await store.analysisRun(for: recorder.id).key
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,1000000),(?,7,7000000,9000000)", arguments: [run, run])
            try db.execute(sql: """
                INSERT INTO words VALUES (?,'remote',0,'Маяк',100000,900000),(?,'remote',1,'Причал',7100000,7900000)
                """, arguments: [run, run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',100000,900000,7,'Маяк',0,1)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-1','remote',7100000,7900000,7,'Причал',0,1)", arguments: [run])
        }
        return key
    }

    private func open() async throws -> (URL, MeetingStore) {
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        return (root, try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock()))
    }

    @Test func longSilenceNeedsNoWordsNoActivityAndQuietAudioOnBothTracks() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let quiet = try await call(store)
        #expect(try await store.longSilences(quiet.meetingID, minimumUS: 3_000_000) == [Span(1_000_000, 7_000_000)!])
        #expect(try await store.longSilences(quiet.meetingID, minimumUS: 6_000_001).isEmpty)
        // A sound on the microphone breaks the stretch: only the quiet run long enough remains.
        let blip = try await call(store, micBlipSecond: 4)
        #expect(try await store.longSilences(blip.meetingID, minimumUS: 3_000_000) == [Span(1_000_000, 4_000_000)!])
        // Noise above −55 dBFS on the Mac track is not silence.
        let noisy = try await call(store, noiseAmplitude: 200)
        #expect(try await store.longSilences(noisy.meetingID, minimumUS: 3_000_000).isEmpty)
        try await store.close()
    }

    @Test func waveHoldsThePeaksOfBothTracksOnTheRecordingTimeline() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let key = try await call(store, micBlipSecond: 4)
        let wave = try await store.wave(key.meetingID, bins: 9)
        #expect(wave.durationUS == 9_000_000)
        #expect(wave.peaks.count == 9)
        for (second, peak) in wave.peaks.enumerated() {
            switch second {
            case 0, 7, 8: #expect(abs(peak - 6_000.0 / 32_768) < 0.001)
            case 4: #expect(abs(peak - 3_000.0 / 32_768) < 0.001)
            default: #expect(peak < 0.001)
            }
        }
        try await store.close()
    }

    @Test func sourceTellsSpeechBoundsReferencesAndReadiness() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let key = try await call(store)
        var source = try await store.recordingEditSource(key.meetingID)
        #expect(!source.partsSignature.isEmpty)
        #expect(source == RecordingEditSource(durationUS: 9_000_000, firstWordUS: 100_000, lastWordUS: 7_100_000,
                                              voiceReference: false, ready: true, audioOnDisk: true,
                                              partsSignature: source.partsSignature))
        #expect(source.splitHasSpeech(at: 4_000_000) == (true, true))
        #expect(source.splitHasSpeech(at: 7_100_000) == (true, true))
        #expect(source.splitHasSpeech(at: 7_100_001) == (true, false))
        #expect(source.splitHasSpeech(at: 100_000) == (false, true))
        try await store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO voiceReferences VALUES (?)", arguments: [key.meetingID.uuidString])
        }
        source = try await store.recordingEditSource(key.meetingID)
        #expect(source.voiceReference)
        try await store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM voiceReferences")
            try db.execute(sql: "UPDATE runs SET status='running' WHERE id=?", arguments: [key.runID.uuidString])
        }
        source = try await store.recordingEditSource(key.meetingID)
        #expect(!source.voiceReference && !source.ready)
        let part = try #require(try await store.recording(key.meetingID).tracks.first?.parts.first)
        try files.removeItem(at: part.file)
        #expect(try await store.recordingEditSource(key.meetingID).audioOnDisk == false)
        try await store.close()
    }

    @Test func listeningAtTheCutPlaysBothTracks() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let key = try await call(store, micBlipSecond: 4)
        // 5 s before a cut at 5 s: the microphone sound at 4 s plays, no Mac speech ducks it.
        let before = try await store.mixSamples(key.meetingID, range: Span(0, 5_000_000)!)
        #expect(before.count == 120_000)
        func rms(_ samples: ArraySlice<Float>) -> Double {
            sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        }
        #expect(rms(before[0..<24_000]) > 0.01)                  // Mac speech
        #expect(rms(before[96_000..<108_000]) > 0.01)            // microphone sound
        #expect(rms(before[48_000..<72_000]) < 0.001)            // silence stays silent
        try await store.close()
    }

    /// The other side speaks until the excerpt starts; the echo the microphone still hears is ducked from its first sample.
    @Test func excerptRightAfterTheOtherSideSpeaksStartsWithoutEcho() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let recorder = try await store.createRecording()
        let second = 24_000, delay = 720
        let speech = tone(6_000, count: second, period: 96)
        var mac = [Int16](repeating: 0, count: 3 * second), mic = mac
        mac.replaceSubrange(0..<second, with: speech)
        mic.replaceSubrange(delay..<second + delay, with: speech.map { Int16(Double($0) * 0.316) })
        for (channel, samples) in [(Channel.mic, mic), (.remote, mac)] {
            for index in 0..<3 {
                try await recorder.requireAccepted(Array(samples[index * second..<(index + 1) * second]), channel: channel,
                                                   startUS: Int64(index) * 1_000_000)
                try await recorder.requireCheckpoint(channel, atLeast: Int64(index + 1) * 1_000_000)
            }
        }
        let id = try await recorder.waitForClose(endUS: 3_000_000).id
        for start: Int64 in [1_000_000, 1_004_170, 1_020_000] {
            let mixed = try await store.mixSamples(id, range: Span(start, 3_000_000)!)
            let head = Int(1_030_000 - start) * 24 / 1_000
            let peak = mixed[0..<head].map(abs).max() ?? 0
            let echo = Float(6_000 * 0.316 / 32_768)
            #expect(peak < echo / 10, "The echo tail at the excerpt start is at least 20 dB down")
        }
        try await store.close()
    }

    /// Opening the window must not move audio away when a part is briefly unreadable.
    @Test func previewReadsNeverQuarantineAnUnreadablePart() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let key = try await call(store)
        let parts = try await store.recording(key.meetingID).tracks.flatMap(\.parts)
        let part = try #require(parts.first)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: part.file.path)
        defer { try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: part.file.path) }
        _ = try await store.wave(key.meetingID, bins: 9)
        _ = try await store.longSilences(key.meetingID, minimumUS: 3_000_000)
        // The level of a listened excerpt is measured without quarantine too.
        _ = try await store.mixSamples(key.meetingID, range: Span(1_000_000, 3_000_000)!)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: part.file.path)
        #expect(files.fileExists(atPath: part.file.path), "The part stays where it was")
        #expect(try await store.recording(key.meetingID).tracks.flatMap(\.parts).count == parts.count)
        let gaps = try await store.disk.db.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM gaps WHERE meeting=? AND reason='unreadable'", arguments: [key.meetingID.uuidString])
        }
        #expect(gaps == 0)
        try await store.close()
    }

    /// A recovered microphone track known only up to 6 s still lets the end be heard.
    @Test func listeningPastTheEndOfAShorterTrackPlaysItsSilence() async throws {
        let (root, store) = try await open()
        defer { try? files.removeItem(at: root) }
        let key = try await call(store, micBlipSecond: 4)
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE tracks SET confirmed=6000000 WHERE meeting=? AND channel='mic'", arguments: [key.meetingID.uuidString])
            try db.execute(sql: "DELETE FROM gaps WHERE meeting=? AND channel='mic'", arguments: [key.meetingID.uuidString])
        }
        let after = try await store.mixSamples(key.meetingID, range: Span(4_000_000, 9_000_000)!)
        #expect(after.count == 120_000)
        func rms(_ samples: ArraySlice<Float>) -> Double {
            sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        }
        #expect(rms(after[0..<12_000]) > 0.01)                  // microphone up to its known end
        #expect(rms(after[72_000..<120_000]) > 0.01)            // Mac speech to the end
        try await store.close()
    }
}

/// The window's excerpt is the only sound of its meeting; a line still playing stops without a failure.
struct ExclusivePlaybackTests {
    private final class Holding: PlaybackDevice, PlaybackRange, @unchecked Sendable {
        private let engine = AVAudioEngine()
        lazy var completions = PlaybackCompletions(engine: engine)
        var running = false
        func start() { running = true }
        func stop() { running = false }
        func observeRoute(_ changed: @escaping @Sendable () -> Void) {}
        func makeRange() throws -> any PlaybackRange { Holding() }
        func schedule(_ buffer: AVAudioPCMBuffer) {}
        func play() {}
        func close() { completions.stop() }
    }

    @Test func anExclusiveRequestEndsTheOtherRequestsOfItsMeetingOnly() async throws {
        let outputs = PlaybackOutputs { _ in Holding() }
        let meeting = UUID(), other = UUID()
        let line = try await outputs.begin(meeting)
        let elsewhere = try await outputs.begin(other)
        try await outputs.enqueue([0.1], for: line)
        let playing = Task { try await outputs.finish(line) }
        try await Task.sleep(for: .milliseconds(50))
        let excerpt = try await outputs.begin(meeting, exclusive: true)
        await #expect(throws: CancellationError.self) { try await playing.value }
        await #expect(throws: CancellationError.self) { try await outputs.enqueue([0.1], for: line) }
        try await outputs.enqueue([0.1], for: excerpt)
        try await outputs.enqueue([0.1], for: elsewhere)
        await outputs.closeAll()
    }
}

/// On speakers the microphone records the Mac sound again; the mix turns it down while the Mac speaks.
struct PlaybackMixTests {
    private func wave(_ amplitude: Double, count: Int, period: Double = 96) -> [Int16] {
        (0..<count).map { Int16((amplitude * sin(Double($0) * 2 * .pi / period)).rounded()) }
    }

    private func db(_ samples: ArraySlice<Float>) -> Double {
        20 * log10(sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)))
    }

    @Test func echoOfTheMacTrackIsDuckedAndOwnerSpeechPasses() {
        let second = 24_000
        // Mac speech 1–2 s at −20 dBFS; the microphone hears it 30 ms later at −30 dBFS
        // and the owner speaks alone 3–4 s at −20 dBFS.
        var mac = [Int16](repeating: 0, count: 5 * second)
        var mic = [Int16](repeating: 0, count: 5 * second)
        let speech = wave(4_634, count: second)
        mac.replaceSubrange(second..<2 * second, with: speech)
        let delay = 720
        let echo = speech.map { Int16(Double($0) * 0.316) }
        mic.replaceSubrange(second + delay..<2 * second + delay, with: echo)
        mic.replaceSubrange(3 * second..<4 * second, with: wave(4_634, count: second, period: 60))
        let mixed = PlaybackMix.mix(mac: mac, macGain: 1, mic: mic, micGain: 1)
        let macOnly = PlaybackMix.mix(mac: mac, macGain: 1, mic: [Int16](repeating: 0, count: mic.count), micGain: 1)
        let micOnly = PlaybackMix.mix(mac: [Int16](repeating: 0, count: mac.count), macGain: 1, mic: mic, micGain: 1)
        #expect(mixed.count == mac.count)
        // During Mac speech the echo left in the mix is at least 20 dB under the echo itself.
        let window = (second + delay + 240)..<(2 * second)
        let residual = zip(mixed[window], macOnly[window]).map { $0 - $1 }
        let echoLevel = db(micOnly[window]), residualLevel = db(residual[...])
        print("Echo in mix (dBFS):", residualLevel, "echo alone:", echoLevel)
        #expect(echoLevel - residualLevel >= 20)
        // The echo tail after the Mac stops is held down too: no second voice.
        let tail = (2 * second)..<(2 * second + delay)
        #expect(db(mixed[tail]) < db(micOnly[tail]) - 20)
        // The owner alone plays at full level, and the Mac speech is unchanged.
        let owner = (3 * second + 240)..<(4 * second)
        #expect(abs(db(mixed[owner]) - db(micOnly[owner])) < 0.01)
        #expect(abs(db(mixed[owner]) + 20) < 0.5)
        let mac1 = (second + 240)..<(2 * second)
        #expect(abs(db(mixed[mac1]) - db(macOnly[mac1])) < 0.5)
    }

    /// An excerpt that starts right after Mac speech keeps its echo tail ducked.
    @Test func excerptStartKeepsTheDuckingOfMacSpeechJustBeforeIt() {
        let second = 24_000, delay = 720
        var mac = [Int16](repeating: 0, count: 2 * second)
        var mic = [Int16](repeating: 0, count: 2 * second)
        let speech = wave(4_634, count: second)
        mac.replaceSubrange(0..<second, with: speech)
        mic.replaceSubrange(delay..<second + delay, with: speech.map { Int16(Double($0) * 0.316) })
        let excerptMic = Array(mic[second...])
        let preroll = PlaybackMix.prerollFrames
        let withPreroll = PlaybackMix.mix(mac: Array(mac[(second - preroll)...]), macGain: 1, mic: excerptMic, micGain: 1,
                                          preroll: preroll)
        let without = PlaybackMix.mix(mac: Array(mac[second...]), macGain: 1, mic: excerptMic, micGain: 1)
        #expect(withPreroll.count == second)
        let tail = 0..<delay
        #expect(db(withPreroll[tail]) < db(without[tail]) - 20, "The echo tail at the excerpt start stays ducked")
    }

    @Test func gainsRampWithoutClicks() {
        var mac = [Int16](repeating: 0, count: 24_000)
        mac.replaceSubrange(2_400..<4_800, with: wave(4_634, count: 2_400))
        let gains = PlaybackMix.micGains(mac: mac)
        #expect(gains[9] == 1 && gains[10] == PlaybackMix.duckGain)
        let releaseStart = 20 + PlaybackMix.holdBlocks
        #expect(gains[releaseStart - 1] == PlaybackMix.duckGain)
        let release = gains[(releaseStart - 1)..<(releaseStart + PlaybackMix.releaseBlocks)]
        #expect(zip(release, release.dropFirst()).allSatisfy { $0 < $1 })
        #expect(gains.last == 1)
    }
}
