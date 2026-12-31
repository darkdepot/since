@preconcurrency import AVFoundation
import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private let secUS: Int64 = 1_000_000

private struct PackedFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "packed-audio-\(UUID().uuidString)")
    var dir: LocalCallsDirectory { get throws { try TestCatalog.directory(at: root) } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Deterministic speech-like formant tone at 24 kHz mono for synthetic tests.
private func formantSignal(frames: Int, startFrame: Int = 0, fundamental: Double, amplitude: Double) -> [Int16] {
    let rate = Double(PCMClock.rate)
    return (0..<frames).map { i in
        let t = Double(startFrame + i) / rate
        let envelope = 0.55 + 0.45 * sin(2 * .pi * 3.0 * t)
        let wave = 0.5 * sin(2 * .pi * fundamental * t)
            + 0.3 * sin(2 * .pi * fundamental * 2.5 * t)
            + 0.2 * sin(2 * .pi * fundamental * 5.0 * t)
        return Int16((envelope * wave * amplitude).rounded())
    }
}

/// Records a closed multi-part synthetic meeting with distinct mic & remote tracks and an interior gap.
private func recordSyntheticMeeting(
    _ store: MeetingStore,
    durationSeconds: Int = 12,
    gapAtSecond: Int? = 4
) async throws -> StoredRecording {
    let writer = try await store.createRecording()
    let rate = PCMClock.rate
    for second in 0..<durationSeconds {
        if second == gapAtSecond { continue }
        let startFrame = second * rate
        let startUS = PCMClock.time(Int64(startFrame))
        let mic = formantSignal(frames: rate, startFrame: startFrame, fundamental: 190 + Double(second) * 17, amplitude: 7_500)
        let remote = formantSignal(frames: rate, startFrame: startFrame, fundamental: 310 + Double(second) * 23, amplitude: 9_500)
        try await writer.requireAccepted(mic, channel: .mic, startUS: startUS)
        try await writer.requireAccepted(remote, channel: .remote, startUS: startUS)
        let confirmed = PCMClock.time(Int64(startFrame + rate))
        try await writer.requireCheckpoint(.mic, atLeast: confirmed)
        try await writer.requireCheckpoint(.remote, atLeast: confirmed)
    }
    return try await writer.waitForClose(endUS: Int64(durationSeconds) * secUS)
}

/// Removes all sealed WAV files inside the meeting's `mic/` and `remote/` folders without touching SQLite or `.m4a`.
private func removeAllWAVs(_ store: MeetingStore, meeting: UUID) throws {
    let fm = FileManager.default
    for ch in [Channel.mic, .remote] {
        let dir = store.disk.folder(meeting, ch)
        for item in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where item.pathExtension == "wav" {
            try fm.removeItem(at: item)
        }
    }
}

/// Allows at most 1 LSB (1/32768 of full scale) rounding difference between Core Audio AAC decodes.
private func samplesMatchWithinOneLSB(_ actual: [Int16], _ expected: ArraySlice<Int16>) -> Bool {
    guard actual.count == expected.count else { return false }
    return zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
}

/// 1000+ random slices read from packed m4a match full sequential decode within 1/32768
/// (1 Int16 LSB) and still catch a 1-sample shift.
@Test func packedAudioRandomSlicesMatchFullDecodeSampleForSample() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 12, gapAtSecond: 4)
    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    #expect(packed.audio.state == .ready)
    #expect(packed.audio.keepOriginal == false)
    #expect(packed.unreadableGaps.isEmpty)
    #expect(packed.audio.frames == Int64(12 * PCMClock.rate))

    let full = try PackedAudioCodec.decodeAll(file: packed.audio.file)
    #expect(full.count == Int(packed.audio.frames))

    let reader = try PackedAudioReader(
        file: packed.audio.file,
        expectedSHA256: packed.audio.sha256,
        expectedFrames: packed.audio.frames
    )

    var rng: UInt64 = 0x5eed1234abcd5678
    func nextInt(_ upper: Int) -> Int {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        return Int((rng >> 33) % UInt64(upper))
    }

    let total = full.count
    // Include boundary-crossing cases and 1000+ random slices across AAC packet boundaries.
    let explicitSlices: [(Int, Int)] = [
        (0, 1),
        (0, 1024),
        (1023, 3),
        (2047, 1026),
        (4 * PCMClock.rate - 10, 40),
        (total - 1, 1),
        (total - 1025, 1025),
    ]
    for (offset, count) in explicitSlices {
        let got = try reader.samples(offset: Int64(offset), count: count)
        #expect(samplesMatchWithinOneLSB(got, full[offset..<(offset + count)]))
    }

    for _ in 0..<1_000 {
        let count = 1 + nextInt(min(72_000, total - 1))
        let offset = nextInt(total - count)
        let got = try reader.samples(offset: Int64(offset), count: count)
        #expect(samplesMatchWithinOneLSB(got, full[offset..<(offset + count)]))
    }

    // Tolerance accepts +/-1 LSB (1/32768), rejects +/-2 LSB, and still catches a 1-sample shift.
    let audibleOffset = 1_024
    let audibleCount = 1_024
    let audibleSlice = try reader.samples(offset: Int64(audibleOffset), count: audibleCount)
    let plusOneLSB = audibleSlice.map { $0 == Int16.max ? Int16.max - 1 : $0 + 1 }
    let minusOneLSB = audibleSlice.map { $0 == Int16.min ? Int16.min + 1 : $0 - 1 }
    let plusTwoLSB = audibleSlice.map { $0 >= Int16.max - 1 ? Int16.max - 2 : $0 + 2 }
    #expect(samplesMatchWithinOneLSB(plusOneLSB, audibleSlice[...]))
    #expect(samplesMatchWithinOneLSB(minusOneLSB, audibleSlice[...]))
    #expect(!samplesMatchWithinOneLSB(plusTwoLSB, audibleSlice[...]))
    #expect(!samplesMatchWithinOneLSB(audibleSlice, full[(audibleOffset + 1)..<(audibleOffset + 1 + audibleCount)]))
    #expect(!samplesMatchWithinOneLSB(audibleSlice, full[(audibleOffset - 1)..<(audibleOffset - 1 + audibleCount)]))
}

/// Compares reading a synthetic meeting with WAVs vs without WAVs (packed m4a fallback).
@Test func readingWithoutWAVMatchesPackedAudioAndKeepsPartsUnchanged() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 8, gapAtSecond: 3)
    let beforeParts = recording.tracks.flatMap(\.parts).map { ($0.number, $0.startUS, $0.sampleCount, $0.sha256) }
    let span = Span(500_000, 7_500_000)!

    // Reading while WAVs exist prefers WAVs.
    let wavRemote = try await store.samples(recording.id, channel: .remote, range: span)
    let wavMic = try await store.samples(recording.id, channel: .mic, range: span)

    let packed = try await store.packMeeting(recording.id)
    #expect(Set(packed.keys) == [.mic, .remote])

    // While WAVs are still on disk, reading still returns exact WAV samples.
    #expect(try await store.samples(recording.id, channel: .remote, range: span) == wavRemote)
    #expect(try await store.samples(recording.id, channel: .mic, range: span) == wavMic)

    // Remove all WAVs — playback/samples now read from verified m4a without modifying parts/gaps.
    try removeAllWAVs(store, meeting: recording.id)

    let m4aRemote = try await store.samples(recording.id, channel: .remote, range: span)
    let m4aMic = try await store.samples(recording.id, channel: .mic, range: span)
    #expect(m4aRemote.count == wavRemote.count)
    #expect(m4aMic.count == wavMic.count)

    // Packed audio matches original WAV within U9 fidelity thresholds across every second.
    for s in stride(from: 0, to: wavRemote.count, by: PCMClock.rate) {
        let end = min(wavRemote.count, s + PCMClock.rate)
        let prev = s > 0
        let next = end < wavRemote.count
        try PackedAudioCodec.verifyWindow(original: Array(wavRemote[s..<end]), decoded: Array(m4aRemote[s..<end]),
                                          activeBefore: prev, activeAfter: next)
        try PackedAudioCodec.verifyWindow(original: Array(wavMic[s..<end]), decoded: Array(m4aMic[s..<end]),
                                          activeBefore: prev, activeAfter: next)
    }

    // Parts table and their SHA-256 digests stay untouched; no quarantine directory created.
    let afterRecording = try await store.recording(recording.id)
    let afterParts = afterRecording.tracks.flatMap(\.parts).map { ($0.number, $0.startUS, $0.sampleCount, $0.sha256) }
    #expect(afterParts.count == beforeParts.count)
    #expect(zip(afterParts, beforeParts).allSatisfy { $0 == $1 })
    #expect(!FileManager.default.fileExists(atPath: store.disk.folder(recording.id).appending(path: "Quarantine").path))

    // States `removing` and `removed` also continue reading transparently from the verified m4a.
    for state in [PackedAudioState.removing, .removed] {
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE packedAudio SET state=? WHERE meeting=? AND channel='remote'",
                           arguments: [state.rawValue, recording.id.uuidString])
        }
        #expect(try await store.samples(recording.id, channel: .remote, range: span) == m4aRemote)
    }
}

/// AC2: Without WAVs, the meeting plays, reprocesses cleanly, and preserves and computes voice fingerprints.
@Test func withoutWAVMeetingPlaysReprocessesAndPreservesVoiceFingerprint() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    // Record a 20-second synthetic meeting with two distinct voice amplitudes on remote track.
    let durationSec = 20
    let writer = try await store.createRecording()
    let rate = PCMClock.rate
    for second in 0..<durationSec {
        let startFrame = second * rate
        let startUS = PCMClock.time(Int64(startFrame))
        let mic = formantSignal(frames: rate, startFrame: startFrame, fundamental: 200, amplitude: 6_000)
        // Voice 1 speaks seconds 0..19 with strong formant signal (~10000 amplitude).
        let remote = formantSignal(frames: rate, startFrame: startFrame, fundamental: 320, amplitude: 10_000)
        try await writer.requireAccepted(mic, channel: .mic, startUS: startUS)
        try await writer.requireAccepted(remote, channel: .remote, startUS: startUS)
        let confirmed = PCMClock.time(Int64(startFrame + rate))
        try await writer.requireCheckpoint(.mic, atLeast: confirmed)
        try await writer.requireCheckpoint(.remote, atLeast: confirmed)
    }
    let meetingID = writer.id
    _ = try await writer.waitForClose(endUS: Int64(durationSec) * secUS)

    // Amplitude-based deterministic embedder (invariant to AAC lossy rounding).
    let embedder: @Sendable ([Int16]) throws -> [Float]? = { samples in
        guard !samples.isEmpty else { return nil }
        let meanAbs = Double(samples.reduce(0) { $0 + abs(Int($1)) }) / Double(samples.count)
        let bucket = meanAbs > 1_500 ? 0 : 1
        var vec = [Float](repeating: 0, count: 2)
        vec[bucket] = 1
        return VoiceMatching.normalized(vec)
    }

    let activity = [Activity(group: 1, span: Span(0, 18 * secUS)!)]
    let remoteWords = [TimedWord(text: "Привет", span: Span(1 * secUS, 17 * secUS)!)]
    let micWords = [TimedWord(text: "Слушаю", span: Span(1 * secUS, 3 * secUS)!)]

    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
        diarize: { _, _, _ in activity },
        embedVoice: embedder,
        voiceNamingEnabled: true
    )

    // Initial processing + owner signs voice 1 + sync fingerprint while WAVs exist.
    try await queue.process(meeting: meetingID)
    let originalKey = try await store.analysisRun(for: meetingID).key
    try await store.assign(.new("Аглая"), to: .group(1), in: originalKey, externalID: "aglaya-synthetic")
    try await queue.syncVoiceFingerprints()

    let fingerprintsBefore = try await store.storedVoiceFingerprints()
    try #require(fingerprintsBefore.count == 1)
    let memoryBefore = try await store.voiceMemory()
    try #require(memoryBefore["aglaya-synthetic"] != nil)

    // Pack both tracks and delete all WAV files.
    let packed = try await store.packMeeting(meetingID)
    #expect(packed[.mic]?.audio.state == .ready)
    #expect(packed[.remote]?.audio.state == .ready)
    try removeAllWAVs(store, meeting: meetingID)

    // 1. Voice fingerprint survives WAV removal without pruning or recomputation (parts & inputHash unchanged).
    let pendingWork = try await store.voiceFingerprintPlan()
    #expect(pendingWork.isEmpty)
    #expect(try await store.storedVoiceFingerprints() == fingerprintsBefore)
    #expect(try await store.voiceMemory() == memoryBefore)

    // 2. Playback without WAVs renders non-silent Float32 buffers and mixed preview cleanly.
    var renderedFrames = 0
    var maxSample: Float = 0
    try await store.playbackSamples(meetingID, channel: .remote, range: Span(1 * secUS, 5 * secUS)!) { chunk in
        renderedFrames += chunk.count
        for sample in chunk { maxSample = max(maxSample, abs(sample)) }
    }
    #expect(renderedFrames == 4 * rate)
    #expect(maxSample > 0.05)

    let mixed = try await store.mixSamples(meetingID, range: Span(1 * secUS, 4 * secUS)!)
    #expect(mixed.count == 3 * rate)
    #expect(mixed.contains { abs($0) > 0.05 })

    let wave = try await store.wave(meetingID, bins: 20)
    #expect(wave.peaks.count == 20 && wave.peaks.contains { $0 > 0.05 })

    // 3. Reprocessing (trial run) without WAVs succeeds and reads derived audio + voice naming from m4a.
    let trial = try await store.createTrial(for: meetingID, mode: .offline, cleanEcho: false)
    try await queue.processTrial(trial)
    let trialReview = try await store.review(trial)
    #expect(trialReview.meeting.turns.count == 2)
    #expect(trialReview.voiceNames[1] == "aglaya-synthetic")

    // 4. Computing a voice fingerprint from scratch without WAVs succeeds via SignedVoices.remoteSamples.
    try await store.disk.db.write { try $0.execute(sql: "DELETE FROM voiceFingerprints") }
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    let recomputed = try await store.storedVoiceFingerprints()
    #expect(recomputed.count == 1)
    #expect(recomputed[0].inputHash == fingerprintsBefore[0].inputHash)
    #expect(recomputed[0].vector == fingerprintsBefore[0].vector)

    // 5. Direct SignedVoices.remoteSamples reads from packed m4a when WAVs are gone.
    let signed = try await store.disk.db.read { try MeetingStore.signedVoices($0, audioRoot: store.root).voices }
    let voice = try #require(signed.first)
    let direct = MeetingStore.remoteSamples(voice.parts, spans: [Span(1 * secUS, 3 * secUS)!], packed: voice.packedAudio)
    #expect(direct.unreadable == 0)
    #expect(direct.samples.count == 2 * rate)
}

/// AC3: Every intentional corruption (1-bit flip, swapped parts, swapped tracks, wrong length,
/// noise in digital silence, level attenuation) is detected by verification.
@Test func everyIntentionalCorruptionIsDetectedByVerification() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 8, gapAtSecond: 3)
    let micTrack = try #require(recording.tracks.first { $0.channel == .mic })
    let remoteTrack = try #require(recording.tracks.first { $0.channel == .remote })
    let totalFrames = Int64(8 * PCMClock.rate)

    let packed = try await store.packMeeting(recording.id)
    let micPacked = try #require(packed[.mic])
    let remotePacked = try #require(packed[.remote])

    // Baseline passes verification.
    try await store.verifyPackedAudio(recording.id, channel: .mic)
    try await store.verifyPackedAudio(recording.id, channel: .remote)

    // 1. Swapped tracks (verify mic.m4a against remote WAVs and remote.m4a against mic WAVs).
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: micPacked.audio.file,
            parts: remoteTrack.parts,
            channel: .remote,
            totalFrames: totalFrames
        )
    }
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: remotePacked.audio.file,
            parts: micTrack.parts,
            channel: .mic,
            totalFrames: totalFrames
        )
    }

    // 2. Swapped parts (encode parts with two parts swapped in time, then verify against real parts).
    let swappedURL = f.root.appending(path: "swapped-parts.m4a")
    let p0 = remoteTrack.parts[0], p1 = remoteTrack.parts[1]
    // Encode using raw samples in swapped order directly via temporary WAVs.
    let swapDir = f.root.appending(path: "swap-wavs")
    try FileManager.default.createDirectory(at: swapDir, withIntermediateDirectories: true)
    let s0 = try PartFile.samples(p0, offset: 0, count: p0.sampleCount)
    let s1 = try PartFile.samples(p1, offset: 0, count: p1.sampleCount)
    let fake0 = try PartFile.seal(samples: s1, channel: .remote, number: p0.number, start: try PCMClock.frame(p0.startUS), directory: swapDir, probe: { _, _ in })
    let fake1 = try PartFile.seal(samples: s0, channel: .remote, number: p1.number, start: try PCMClock.frame(p1.startUS), directory: swapDir, probe: { _, _ in })
    var encodedSwappedParts = remoteTrack.parts
    encodedSwappedParts[0] = fake0
    encodedSwappedParts[1] = fake1
    _ = try PackedAudioCodec.encode(parts: encodedSwappedParts, channel: .remote, totalFrames: totalFrames, to: swappedURL)
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: swappedURL,
            parts: remoteTrack.parts,
            channel: .remote,
            totalFrames: totalFrames
        )
    }

    // 3. Wrong sample count (truncated m4a).
    let shortURL = f.root.appending(path: "truncated.m4a")
    _ = try PackedAudioCodec.encode(parts: Array(remoteTrack.parts.prefix(2)), channel: .remote,
                                    totalFrames: Int64(2 * PCMClock.rate), to: shortURL)
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: shortURL,
            parts: remoteTrack.parts,
            channel: .remote,
            totalFrames: totalFrames
        )
    }

    // 4. Noise injected into digital silence gap (> -80 dBFS).
    let noisyGapURL = f.root.appending(path: "noisy-gap.m4a")
    let noiseSamples = formantSignal(frames: PCMClock.rate, fundamental: 440, amplitude: 300) // ~ -41 dBFS
    let gapPart = try PartFile.seal(samples: noiseSamples, channel: .remote, number: 99,
                                    start: Int64(3 * PCMClock.rate), directory: swapDir, probe: { _, _ in })
    var withNoise = remoteTrack.parts
    withNoise.insert(gapPart, at: 3)
    _ = try PackedAudioCodec.encode(parts: withNoise, channel: .remote, totalFrames: totalFrames, to: noisyGapURL)
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: noisyGapURL,
            parts: remoteTrack.parts,
            channel: .remote,
            totalFrames: totalFrames
        )
    }

    // 5. Level mismatch (> 3 dB attenuation on one part).
    let quietURL = f.root.appending(path: "attenuated.m4a")
    let quietDir = f.root.appending(path: "quiet-wavs")
    try FileManager.default.createDirectory(at: quietDir, withIntermediateDirectories: true)
    let halfSamples = s0.map { $0 / 2 } // -6 dB
    let quietPart0 = try PartFile.seal(samples: halfSamples, channel: .remote, number: p0.number,
                                       start: try PCMClock.frame(p0.startUS), directory: quietDir, probe: { _, _ in })
    var withQuiet = remoteTrack.parts
    withQuiet[0] = quietPart0
    _ = try PackedAudioCodec.encode(parts: withQuiet, channel: .remote, totalFrames: totalFrames, to: quietURL)
    #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try PackedAudioCodec.verifyAgainstOriginals(
            file: quietURL,
            parts: remoteTrack.parts,
            channel: .remote,
            totalFrames: totalFrames
        )
    }

    // 6. Single-bit flip in the stored m4a (start, middle, and end of file) caught by verification and reading.
    let originalBytes = try Data(contentsOf: remotePacked.audio.file)
    try removeAllWAVs(store, meeting: recording.id)
    for flipIndex in [0, originalBytes.count / 2, originalBytes.count - 1] {
        var tampered = originalBytes
        tampered[flipIndex] ^= 0x01
        try tampered.write(to: remotePacked.audio.file)

        await #expect(throws: MeetingAudioError.invalidPackedAudio) {
            try await store.verifyPackedAudio(recording.id, channel: .remote)
        }
        await #expect(throws: MeetingAudioError.invalidPackedAudio) {
            _ = try await store.samples(recording.id, channel: .remote, range: Span(0, secUS)!)
        }
        let remoteRead = MeetingStore.remoteSamples(remoteTrack.parts, spans: [Span(0, secUS)!], packed: remotePacked.audio)
        #expect(remoteRead.samples.isEmpty && remoteRead.unreadable > 0)
    }
    // Restore clean m4a -> verification and reading succeed again.
    try originalBytes.write(to: remotePacked.audio.file)
    try await store.verifyPackedAudio(recording.id, channel: .remote)
    let clean = try await store.samples(recording.id, channel: .remote, range: Span(0, secUS)!)
    #expect(clean.count == PCMClock.rate)
}

/// Damaged source WAV during packing: m4a is produced with silence for the damaged part,
/// `unreadableGaps` reports it for sync, `keepOriginal` is true, and local DB + Quarantine stay untouched.
@Test func damagedSourceWAVPacksWithSilenceAndMarksKeepOriginalWithoutMutatingLocalCatalog() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 6, gapAtSecond: nil)
    let remoteTrack = try #require(recording.tracks.first { $0.channel == .remote })
    let damagedPart = remoteTrack.parts[2]

    // Corrupt 1 byte in the middle of part 2's WAV data so its SHA-256 no longer matches `parts`.
    var bytes = try Data(contentsOf: damagedPart.file)
    bytes[bytes.count / 2] ^= 0xFF
    try bytes.write(to: damagedPart.file)

    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    #expect(packed.audio.state == .ready)
    #expect(packed.audio.keepOriginal == true)
    #expect(packed.unreadableGaps == [
        AudioGap(span: Span(damagedPart.startUS, damagedPart.startUS + secUS)!, kind: .loss, reason: .unreadable)
    ])

    // Local catalog `parts`, `gaps`, `outcome`, and Quarantine are untouched; original WAV remains on disk.
    let after = try await store.recording(recording.id)
    #expect(after.outcome == .saved)
    let afterRemote = try #require(after.tracks.first { $0.channel == .remote })
    #expect(afterRemote.parts.count == remoteTrack.parts.count)
    #expect(afterRemote.audioGaps.isEmpty)
    #expect(FileManager.default.fileExists(atPath: damagedPart.file.path))
    #expect(!FileManager.default.fileExists(atPath: store.disk.folder(recording.id).appending(path: "Quarantine").path))

    // In the packed m4a, part 2 is silence (< -80 dBFS) while healthy parts still carry signal.
    let reader = try PackedAudioReader(file: packed.audio.file, expectedSHA256: packed.audio.sha256, expectedFrames: packed.audio.frames)
    let silentSlice = try reader.samples(offset: Int64(2 * PCMClock.rate), count: PCMClock.rate)
    let silentPower = silentSlice.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(silentSlice.count) / (32768 * 32768)
    #expect(silentPower < PackedAudioCodec.silenceFloorPower)

    let healthySlice = try reader.samples(offset: Int64(1 * PCMClock.rate), count: PCMClock.rate)
    let healthyPower = healthySlice.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(healthySlice.count) / (32768 * 32768)
    #expect(healthyPower > PackedAudioCodec.similarityFloorPower)
}

/// AC4: Undownloaded (`remote`) packed audio fails reading cleanly without modifying `gaps`, `parts`, or `Quarantine/`.
@Test func remoteUndownloadedAudioFailsWithoutChangingGapsOrCreatingQuarantine() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    let remoteTrack = try #require(recording.tracks.first { $0.channel == .remote })
    let dummySHA = String(repeating: "a", count: 64)
    let frames = Int64(4 * PCMClock.rate)

    let registered = try await store.registerRemotePackedAudio(recording.id, channel: .remote, sha256: dummySHA, frames: frames)
    #expect(registered.state == .remote)
    _ = try await store.registerRemotePackedAudio(recording.id, channel: .mic, sha256: dummySHA, frames: frames)

    // Remove WAV files while keeping the `mic/` and `remote/` folders on disk (the exact case where
    // an unpacked missing WAV would normally mark unreadable and touch Quarantine).
    try removeAllWAVs(store, meeting: recording.id)
    #expect(FileManager.default.fileExists(atPath: store.disk.folder(recording.id, .remote).path))

    let range = Span(0, 2 * secUS)!
    await #expect(throws: MeetingAudioError.audioNotDownloaded) {
        _ = try await store.samples(recording.id, channel: .remote, range: range)
    }
    await #expect(throws: MeetingAudioError.audioNotDownloaded) {
        try await store.playbackSamples(recording.id, channel: .remote, range: range) { _ in }
    }
    await #expect(throws: MeetingAudioError.audioNotDownloaded) {
        try await store.verifyPackedAudio(recording.id, channel: .remote)
    }

    // SignedVoices.remoteSamples reports unreadable without writing anything to DB or disk.
    let direct = MeetingStore.remoteSamples(remoteTrack.parts, spans: [range], packed: registered)
    #expect(direct.samples.isEmpty && direct.unreadable == 2)

    // ProcessingQueue fails cleanly on undownloaded audio without creating gaps or Quarantine.
    let queue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in [] }
    )
    await #expect(throws: ProcessingError.failed) {
        try await queue.process(meeting: recording.id)
    }

    // Verify `gaps` table, `parts` table, `outcome`, and `Quarantine/` are completely untouched.
    let after = try await store.recording(recording.id)
    #expect(after.outcome == .saved)
    for track in after.tracks {
        #expect(track.audioGaps.isEmpty)
        #expect(track.parts.count == 4)
    }
    #expect(!FileManager.default.fileExists(atPath: store.disk.folder(recording.id).appending(path: "Quarantine").path))
}

/// AC5: A pre-existing v22 catalog opens cleanly through v23 and v24 with backup copies for both steps.
@Test func migrationFromV22CreatesPackedAudioTableAndBackupCopy() async throws {
    let f = PackedFixture()
    defer { f.remove() }

    // Seed a valid catalog and roll it back to v22 (dropping `packedAudio` and restoring v22 `recordingJoins`).
    let meetingID: UUID
    do {
        let seed = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let recording = try await recordSyntheticMeeting(seed, durationSeconds: 3, gapAtSecond: nil)
        meetingID = recording.id
        try await seed.disk.db.write { db in
            try db.execute(sql: """
                DROP TABLE IF EXISTS cut_packedAudio;
                DROP TABLE IF EXISTS meetingTimeline;
                DROP TABLE packedAudio;
                DROP TABLE recordingJoins;
                CREATE TABLE recordingJoins(
                  part TEXT PRIMARY KEY NOT NULL,
                  run TEXT NOT NULL UNIQUE REFERENCES runs(id) ON DELETE CASCADE,
                  offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
                PRAGMA user_version=22;
                """)
        }
        try await seed.close()
    }

    let backupsDir = f.root.appending(path: "Backups")
    let beforeBackups = Set(try FileManager.default.contentsOfDirectory(atPath: backupsDir.path))

    let migrated = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await migrated.close() } }

    let addedBackups = Set(try FileManager.default.contentsOfDirectory(atPath: backupsDir.path)).subtracting(beforeBackups)
    let before23Name = try #require(addedBackups.first { $0.hasPrefix("before-23-") })
    let before24Name = try #require(addedBackups.first { $0.hasPrefix("before-24-") })
    let before25Name = try #require(addedBackups.first { $0.hasPrefix("before-25-") })
    let before26Name = try #require(addedBackups.first { $0.hasPrefix("before-26-") })
    #expect(addedBackups.count == 4)
    #expect(!before25Name.isEmpty)
    #expect(!before26Name.isEmpty)

    // `before-23-*` holds the exact v22 schema and existing meeting data.
    let v22Backup = try DatabaseQueue(path: backupsDir.appending(path: before23Name).path)
    try await v22Backup.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 22)
        #expect(try !db.tableExists("packedAudio"))
        #expect(try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [meetingID.uuidString]) == "saved")
    }
    try v22Backup.close()

    // `before-24-*` holds v23 (after recordingJoins_v23, before packedAudio).
    let v23Backup = try DatabaseQueue(path: backupsDir.appending(path: before24Name).path)
    try await v23Backup.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 23)
        #expect(try !db.tableExists("packedAudio"))
        #expect(try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [meetingID.uuidString]) == "saved")
    }
    try v23Backup.close()

    // Migrated DB is v26 with `packedAudio` table and preserves existing meeting & audio.
    try await migrated.disk.db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 26)
        #expect(try db.tableExists("packedAudio"))
    }
    let loaded = try await migrated.recording(meetingID)
    #expect(loaded.outcome == .saved && loaded.tracks.allSatisfy { $0.parts.count == 3 })

    // Deleting a meeting that has `packedAudio` rows cleans up cleanly without foreign-key failure.
    _ = try await migrated.packMeeting(meetingID)
    try await migrated.deleteMeeting(meetingID)
    #expect(try await migrated.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM packedAudio") } == 0)
}

/// AC5 (v23 from main): A catalog already at version 23 (with main's non-unique `recordingJoins` rows
/// and an old recording) migrates to v24, adds `packedAudio`, keeps its rows, and writes a `before-24-*` copy.
@Test func migrationFromV23InMainShapeCreatesPackedAudioKeepsRecordingJoinsAndBackupCopy() async throws {
    let f = PackedFixture()
    defer { f.remove() }

    let meetingID: UUID
    let runID: UUID
    let partA = UUID().uuidString
    let partB = UUID().uuidString
    do {
        let seed = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let recording = try await recordSyntheticMeeting(seed, durationSeconds: 3, gapAtSecond: nil)
        meetingID = recording.id
        runID = try await seed.analysisRun(for: meetingID).key.runID
        try await seed.disk.db.write { db in
            // Two joins on the same run verify main's v23 schema shape (no UNIQUE on `run`).
            try db.execute(sql: "INSERT INTO recordingJoins(part, run, offsetUS) VALUES (?, ?, 3000000), (?, ?, 6000000)",
                           arguments: [partA, runID.uuidString, partB, runID.uuidString])
            try db.execute(sql: "DROP TABLE IF EXISTS cut_packedAudio; DROP TABLE IF EXISTS meetingTimeline; DROP TABLE packedAudio; PRAGMA user_version=23")
        }
        try await seed.close()
    }

    let backupsDir = f.root.appending(path: "Backups")
    let beforeBackups = Set(try FileManager.default.contentsOfDirectory(atPath: backupsDir.path))

    let migrated = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await migrated.close() } }

    let addedBackups = Set(try FileManager.default.contentsOfDirectory(atPath: backupsDir.path)).subtracting(beforeBackups)
    let backupName = try #require(addedBackups.first { $0.hasPrefix("before-24-") })
    #expect(addedBackups.count == 3)

    let backupDB = try DatabaseQueue(path: backupsDir.appending(path: backupName).path)
    try await backupDB.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 23)
        #expect(try !db.tableExists("packedAudio"))
        #expect(try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [meetingID.uuidString]) == "saved")
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingJoins WHERE run=?", arguments: [runID.uuidString]) == 2)
    }
    try backupDB.close()

    try await migrated.disk.db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 26)
        #expect(try db.tableExists("packedAudio"))
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingJoins WHERE run=?", arguments: [runID.uuidString]) == 2)
        #expect(try String.fetchAll(db, sql: "SELECT part FROM recordingJoins WHERE run=? ORDER BY offsetUS",
                                    arguments: [runID.uuidString]) == [partA, partB])
    }
    let loaded = try await migrated.recording(meetingID)
    #expect(loaded.outcome == .saved && loaded.tracks.allSatisfy { $0.parts.count == 3 })
}

/// Regression (P1 #1): Re-packing after WAV deletion must not overwrite an intact packed m4a with silence.
@Test func repackingWithoutWAVsPreservesExistingPackedCopy() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    let originalBytes = try Data(contentsOf: packed.audio.file)
    try removeAllWAVs(store, meeting: recording.id)

    await #expect(throws: MeetingAudioError.invalidWAV) {
        _ = try await store.packTrack(recording.id, channel: .remote)
    }
    let afterPacked = try #require(try await store.packedAudio(for: recording.id, channel: .remote))
    #expect(afterPacked == packed.audio)
    #expect(try Data(contentsOf: packed.audio.file) == originalBytes)
    let samples = try await store.samples(recording.id, channel: .remote, range: Span(0, 2 * secUS)!)
    #expect(samples.contains { abs(Int($0)) > 1_000 })
}

/// Regression (P1 #2 + P1 #3): Packing does not block trim(.before) or split rollback, and confirmed
/// split/trim/restore clears stale packedAudio rows and m4a files so no deleted audio lingers.
@Test func packedMeetingSupportsTrimBeforeSplitRollbackAndRemovesStaleAudioOnCommit() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 6, gapAtSecond: nil)
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in
            let words = track.channel == .remote
                ? [TimedWord(text: "Раз", span: Span(500_000, 1_500_000)!),
                   TimedWord(text: "Два", span: Span(4_000_000, 5_000_000)!)]
                : [TimedWord(text: "Мик", span: Span(500_000, 1_000_000)!)]
            return (words, 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 6 * secUS)!)] }
    )
    try await queue.process(meeting: recording.id)
    let packed = try await store.packMeeting(recording.id)
    let remoteM4A = try #require(packed[.remote]?.audio.file)
    let micM4A = try #require(packed[.mic]?.audio.file)

    // 1. Split + reject (meetCommitted: false) rolls back cleanly and restores packedAudio + m4a files.
    let splitRejectOp = UUID()
    _ = try await store.splitRecording(recording.id, at: 3 * secUS, into: UUID(), operation: splitRejectOp)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == nil)
    try await store.finishSplit(splitRejectOp, meetCommitted: false)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == packed[.remote]?.audio)
    #expect(FileManager.default.fileExists(atPath: remoteM4A.path))
    #expect(FileManager.default.fileExists(atPath: micM4A.path))

    // 2. Trim(.before) succeeds without FK failure; confirming removes stale m4a files.
    let trimBeforeOp = UUID()
    let trimPending = try await store.trimRecording(recording.id, .before, at: 2 * secUS, operation: trimBeforeOp)
    try await store.finishSplit(trimBeforeOp, meetCommitted: true)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == nil)
    #expect(!FileManager.default.fileExists(atPath: remoteM4A.path))
    #expect(!FileManager.default.fileExists(atPath: micM4A.path))

    // 3. Re-pack the trimmed meeting, then restore the cut piece -> stale m4a removed on commit.
    let repacked = try await store.packMeeting(recording.id)
    #expect(FileManager.default.fileExists(atPath: try #require(repacked[.remote]?.audio.file.path)))
    let restoreOp = UUID()
    _ = try await store.restorePiece(trimPending.meetingID, to: recording.id, operation: restoreOp)
    try await store.finishSplit(restoreOp, meetCommitted: true)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == nil)
    #expect(!FileManager.default.fileExists(atPath: remoteM4A.path))

    // 4. Re-pack full meeting, split and commit -> stale full m4a is gone from source even after target is deleted.
    _ = try await store.packMeeting(recording.id)
    let targetID = UUID()
    let splitCommitOp = UUID()
    _ = try await store.splitRecording(recording.id, at: 3 * secUS, into: targetID, operation: splitCommitOp)
    try await store.finishSplit(splitCommitOp, meetCommitted: true)
    try await store.deleteMeeting(targetID)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == nil)
    #expect(!FileManager.default.fileExists(atPath: remoteM4A.path))
    #expect(!FileManager.default.fileExists(atPath: micM4A.path))
}

/// Regression (P2 #1): Silence encoded in place of a damaged WAV must not count as heard speech
/// when computing voice fingerprints or counting unreadable parts in `remoteSamples`.
@Test func damagedWAVPackedAsSilenceIsNotCountedAsHeardSpeechForVoiceFingerprints() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 10, gapAtSecond: nil)
    let embedder: @Sendable ([Int16]) throws -> [Float]? = { samples in
        guard !samples.isEmpty else { return nil }
        return VoiceMatching.normalized([1, 0])
    }
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in ([TimedWord(text: "Слово", span: Span(0, 10 * secUS)!)], 0) },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 10 * secUS)!)] },
        embedVoice: embedder,
        voiceNamingEnabled: true
    )
    try await queue.process(meeting: recording.id)
    let key = try await store.analysisRun(for: recording.id).key
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya-damaged")

    // Corrupt 3 seconds (parts 2, 3, 4) so only 7 seconds of real speech remain (< 10s fingerprint threshold).
    let remoteParts = try #require(recording.tracks.first { $0.channel == .remote }).parts
    for index in [2, 3, 4] {
        var bytes = try Data(contentsOf: remoteParts[index].file)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: remoteParts[index].file)
    }

    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    #expect(packed.audio.keepOriginal == true)
    #expect(packed.audio.unreadableParts == [2, 3, 4])

    // Syncing fingerprints must see only 7s of speech (not 10s) and save zero fingerprints.
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Both while the damaged WAVs remain on disk AND if removed, remoteSamples counts them as unreadable.
    let fullSpan = [Span(0, 10 * secUS)!]
    let withDamagedWAV = MeetingStore.remoteSamples(remoteParts, spans: fullSpan, packed: packed.audio)
    #expect(withDamagedWAV.unreadable == 3)
    #expect(withDamagedWAV.samples.count == 7 * PCMClock.rate)

    try removeAllWAVs(store, meeting: recording.id)
    let withoutWAV = MeetingStore.remoteSamples(remoteParts, spans: fullSpan, packed: packed.audio)
    #expect(withoutWAV.unreadable == 3)
    #expect(withoutWAV.samples.count == 7 * PCMClock.rate)
}

/// Regression (Round 2 P1 #1): After appending audio to a packed meeting, losing the beginning's WAVs
/// and re-packing must preserve the existing intact m4a rather than overwriting it with silence.
@Test func repackingAfterAppendWithoutInitialWAVsPreservesIntactPrefixM4A() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let first = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    let packed = try #require(try await store.packTrack(first.id, channel: .remote))
    let originalBytes = try Data(contentsOf: packed.audio.file)

    let continuation = try await recordSyntheticMeeting(store, durationSeconds: 2, gapAtSecond: nil)
    try await store.appendRecording(continuation.id, to: first.id, at: 4 * secUS)

    // Remove WAVs of the first 4 seconds while keeping the appended 2 seconds' WAVs.
    let remoteTrack = try #require(try await store.recording(first.id).tracks.first { $0.channel == .remote })
    for part in remoteTrack.parts.prefix(4) {
        try FileManager.default.removeItem(at: part.file)
    }

    await #expect(throws: MeetingAudioError.invalidWAV) {
        _ = try await store.packTrack(first.id, channel: .remote)
    }
    let afterPacked = try #require(try await store.packedAudio(for: first.id, channel: .remote))
    #expect(afterPacked == packed.audio)
    #expect(try Data(contentsOf: packed.audio.file) == originalBytes)
    // First 4 seconds still play from the preserved intact m4a.
    let prefix = try await store.samples(first.id, channel: .remote, range: Span(0, 4 * secUS)!)
    #expect(prefix.contains { abs(Int($0)) > 1_000 })
}

/// Regression (Round 2 P1 #2): Splitting a packed meeting with a zeroed WAV aborts before mutating
/// the catalog so the sole intact packed m4a copy of that part is never deleted.
@Test func splittingPackedMeetingWithDamagedWAVAbortsBeforeDestroyingIntactM4A() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 6, gapAtSecond: nil)
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in
            let words = track.channel == .remote
                ? [TimedWord(text: "Раз", span: Span(500_000, 1_500_000)!),
                   TimedWord(text: "Два", span: Span(4_000_000, 5_000_000)!)]
                : [TimedWord(text: "Мик", span: Span(500_000, 1_000_000)!)]
            return (words, 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 6 * secUS)!)] }
    )
    try await queue.process(meeting: recording.id)
    let packed = try await store.packMeeting(recording.id)
    let remotePacked = try #require(packed[.remote])
    let originalBytes = try Data(contentsOf: remotePacked.audio.file)

    // Zero out part 1 (before the cut) while leaving the file on disk.
    let remoteTrack = try #require(recording.tracks.first { $0.channel == .remote })
    try Data().write(to: remoteTrack.parts[1].file)

    await #expect(throws: MeetingAudioError.invalidWAV) {
        _ = try await store.splitRecording(recording.id, at: 3 * secUS, into: UUID(), operation: UUID())
    }

    // Catalog, packedAudio row, and m4a file remain intact; part 1 still reads from m4a.
    #expect(try await store.pendingSplit() == nil)
    #expect(try await store.packedAudio(for: recording.id, channel: .remote) == remotePacked.audio)
    #expect(try Data(contentsOf: remotePacked.audio.file) == originalBytes)
    let after = try await store.recording(recording.id)
    #expect(after.outcome == .saved)
    #expect(try #require(after.tracks.first { $0.channel == .remote }).audioGaps.isEmpty)
    let recovered = try await store.samples(recording.id, channel: .remote, range: Span(1 * secUS, 2 * secUS)!)
    #expect(recovered.contains { abs(Int($0)) > 1_000 })
}

/// Regression (QA B1): Folder URLs with differing `directoryHint` (.isDirectory vs .notDirectory) must compare equal
/// in both `readPart` and `markUnreadable`, while truly distinct folders still take the moved-file path.
@Test func sameFolderHelperMatchesMismatchedDirectoryHintsAndSeparatesDistinctFolders() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let folderPath = f.root.appending(path: "Meetings/example/remote").path
    let asDirectory = URL(filePath: folderPath, directoryHint: .isDirectory)
    let asNotDirectory = URL(filePath: folderPath, directoryHint: .notDirectory)
    let otherFolder = URL(filePath: f.root.appending(path: "Meetings/example/stage/remote").path, directoryHint: .notDirectory)

    // The raw URL equality check that caused B1 fails on these two URLs even inside swift-testing.
    #expect(asDirectory.standardizedFileURL != asNotDirectory.standardizedFileURL)
    #expect(MeetingDatabase.sameFolder(asDirectory, asNotDirectory))
    #expect(MeetingDatabase.sameFolder(asNotDirectory, asDirectory))
    #expect(!MeetingDatabase.sameFolder(asDirectory, otherFolder))
    #expect(!MeetingDatabase.sameFolder(asNotDirectory, otherFolder))

    // Exercise readPart directly with a genuinely staged (different-folder) part and with a normal part after WAV removal.
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }
    let recording = try await recordSyntheticMeeting(store, durationSeconds: 3, gapAtSecond: nil)
    let remotePart = try #require(recording.tracks.first { $0.channel == .remote }?.parts.first)

    // Truly moved part (stale staged path pointing outside active folder) still resolves to active WAV.
    let stagedPart = AudioPart(
        number: remotePart.number,
        startUS: remotePart.startUS,
        sampleCount: remotePart.sampleCount,
        file: f.root.appending(path: "Meetings/\(recording.id.uuidString)/stage/remote/\(remotePart.file.lastPathComponent)"),
        sha256: remotePart.sha256
    )
    let movedSamples = try await MeetingStore.readPart(stagedPart, id: recording.id, channel: .remote, disk: store.disk)
    #expect(movedSamples?.count == remotePart.sampleCount)

    // After packing and removing WAVs, readPart reaches PackedTrackSession (not nil) and never marks unreadable.
    _ = try await store.packTrack(recording.id, channel: .remote)
    try removeAllWAVs(store, meeting: recording.id)
    let packedSamples = try await MeetingStore.readPart(remotePart, id: recording.id, channel: .remote, disk: store.disk)
    #expect(packedSamples?.count == remotePart.sampleCount)
    #expect(packedSamples?.contains { abs(Int($0)) > 1_000 } == true)
    #expect(try await store.recording(recording.id).tracks.first { $0.channel == .remote }?.audioGaps.isEmpty == true)
    #expect(!FileManager.default.fileExists(atPath: store.disk.folder(recording.id).appending(path: "Quarantine").path))
}

/// Verifies trimming, splitting, and deleting on a meeting that carries BOTH `recordingJoins` and `packedAudio`.
@Test func deletingSplittingAndTrimmingHandleBothRecordingJoinsAndPackedAudio() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let base = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in
            let words = track.channel == .remote
                ? [TimedWord(text: "Раз", span: Span(500_000, 1_500_000)!),
                   TimedWord(text: "Два", span: Span(2_500_000, 3_500_000)!),
                   TimedWord(text: "Три", span: Span(4_500_000, 5_500_000)!)]
                : [TimedWord(text: "Мик", span: Span(500_000, 1_000_000)!)]
            return (words, 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 6 * secUS)!)] }
    )
    try await queue.process(meeting: base.id)

    let continuation = try await recordSyntheticMeeting(store, durationSeconds: 2, gapAtSecond: nil)
    try await store.appendRecording(continuation.id, to: base.id, at: 4 * secUS)
    #expect(try await store.hasJoined(continuation.id, to: base.id))
    try await queue.process(meeting: base.id)
    let initialPacked = try await store.packMeeting(base.id)
    let remoteM4A = try #require(initialPacked[.remote]?.audio.file)

    // 1. Trim(.before) with both recordingJoins and packedAudio present.
    let trimOp = UUID()
    _ = try await store.trimRecording(base.id, .before, at: 2 * secUS, operation: trimOp)
    try await store.finishSplit(trimOp, meetCommitted: true)
    #expect(try await store.packedAudio(for: base.id, channel: .remote) == nil)
    #expect(!FileManager.default.fileExists(atPath: remoteM4A.path))
    #expect(try await store.hasJoined(continuation.id, to: base.id))

    // 2. Re-pack and split with both recordingJoins and packedAudio present.
    _ = try await store.packMeeting(base.id)
    let secondID = UUID()
    let splitOp = UUID()
    _ = try await store.splitRecording(base.id, at: 2 * secUS, into: secondID, operation: splitOp)
    try await store.finishSplit(splitOp, meetCommitted: true)
    #expect(try await store.packedAudio(for: base.id, channel: .remote) == nil)
    #expect(!FileManager.default.fileExists(atPath: remoteM4A.path))
    #expect(try await store.hasJoined(continuation.id, to: base.id))

    // 3. Re-pack both halves and delete both -> no FK errors, all packedAudio & recordingJoins removed.
    _ = try await store.packMeeting(base.id)
    _ = try await store.packMeeting(secondID)
    try await store.deleteMeeting(base.id)
    try await store.deleteMeeting(secondID)
    try await store.disk.db.read { db throws -> Void in
        #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM packedAudio") == 0)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingJoins") == 0)
    }
}

/// Unreadable part never enters a person's voice while remaining healthy parts do,
/// both with an intact packed track (before and after WAV removal) and without any packed track.
@Test func unreadablePartExcludedFromVoiceWhileHealthyPartsRemainWithAndWithoutPackedTrack() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 12, gapAtSecond: nil)
    let seenSampleCounts = OSAllocatedUnfairLock(initialState: [Int]())
    let embedder: @Sendable ([Int16]) throws -> [Float]? = { samples in
        guard !samples.isEmpty else { return nil }
        seenSampleCounts.withLock { $0.append(samples.count) }
        return VoiceMatching.normalized([1, 0])
    }
    let queue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([TimedWord(text: "Фраза", span: Span(0, 12 * secUS)!)], 0) },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 12 * secUS)!)] },
        embedVoice: embedder,
        voiceNamingEnabled: true
    )
    try await queue.process(meeting: recording.id)
    let key = try await store.analysisRun(for: recording.id).key
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya-ac1")

    // Corrupt part 2 (second 2..3), leaving 11 healthy seconds.
    let remoteParts = try #require(recording.tracks.first { $0.channel == .remote }).parts
    var damagedBytes = try Data(contentsOf: remoteParts[2].file)
    damagedBytes[damagedBytes.count / 2] ^= 0xFF
    try damagedBytes.write(to: remoteParts[2].file)

    let fullSpan = [Span(0, 12 * secUS)!]
    let damagedOnlySpan = [Span(2 * secUS, 3 * secUS)!]

    // 1. Without a packed track: damaged part is excluded; remaining 11 healthy parts build the voice.
    let unpackedRead = MeetingStore.remoteSamples(remoteParts, spans: fullSpan, packed: nil)
    #expect(unpackedRead.unreadable == 1)
    #expect(unpackedRead.samples.count == 11 * PCMClock.rate)
    let unpackedDamagedOnly = MeetingStore.remoteSamples(remoteParts, spans: damagedOnlySpan, packed: nil)
    #expect(unpackedDamagedOnly.samples.isEmpty && unpackedDamagedOnly.unreadable == 1)

    seenSampleCounts.withLock { $0.removeAll() }
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)
    // Fingerprint windows for 0..12s are [0..10s] (9s healthy) and [10..12s] (2s healthy).
    #expect(seenSampleCounts.withLock { $0.suffix(2) } == [9 * PCMClock.rate, 2 * PCMClock.rate])

    // 2. With an intact packed track (part 2 encoded as silence): damaged part stays excluded both with
    // the damaged WAV on disk and after all WAVs are removed, while the 11 healthy parts build the voice.
    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    #expect(packed.audio.state == .ready)
    #expect(packed.audio.unreadableParts == [2])

    let packedWithWAV = MeetingStore.remoteSamples(remoteParts, spans: fullSpan, packed: packed.audio)
    #expect(packedWithWAV.unreadable == 1)
    #expect(packedWithWAV.samples.count == 11 * PCMClock.rate)

    try removeAllWAVs(store, meeting: recording.id)
    let packedWithoutWAV = MeetingStore.remoteSamples(remoteParts, spans: fullSpan, packed: packed.audio)
    #expect(packedWithoutWAV.unreadable == 1)
    #expect(packedWithoutWAV.samples.count == 11 * PCMClock.rate)
    let packedDamagedOnly = MeetingStore.remoteSamples(remoteParts, spans: damagedOnlySpan, packed: packed.audio)
    #expect(packedDamagedOnly.samples.isEmpty && packedDamagedOnly.unreadable == 1)

    try await store.disk.db.write { try $0.execute(sql: "DELETE FROM voiceFingerprints") }
    seenSampleCounts.withLock { $0.removeAll() }
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)
    #expect(seenSampleCounts.withLock { $0.suffix(2) } == [9 * PCMClock.rate, 2 * PCMClock.rate])
}

private func makeThreeVoicePackedMeeting(
    store: MeetingStore,
    verifyCount: OSAllocatedUnfairLock<Int>
) async throws -> (recording: StoredRecording, packed: PackedTrack, remoteParts: [AudioPart], queue: ProcessingQueue) {
    // 3 voices speaking 20s each (60s total) so each voice exercises multiple mix + fingerprint windows.
    let writer = try await store.createRecording()
    let rate = PCMClock.rate
    let amplitudes: [Double] = [3_000, 11_000, 22_000]
    for second in 0..<60 {
        let startFrame = second * rate
        let startUS = PCMClock.time(Int64(startFrame))
        let voiceIndex = second / 20
        let mic = formantSignal(frames: rate, startFrame: startFrame, fundamental: 190, amplitude: 5_000)
        let remote = formantSignal(frames: rate, startFrame: startFrame,
                                   fundamental: 280 + Double(voiceIndex) * 90,
                                   amplitude: amplitudes[voiceIndex])
        try await writer.requireAccepted(mic, channel: .mic, startUS: startUS)
        try await writer.requireAccepted(remote, channel: .remote, startUS: startUS)
        if (second + 1) % 10 == 0 {
            let confirmed = PCMClock.time(Int64(startFrame + rate))
            try await writer.requireCheckpoint(.mic, atLeast: confirmed)
            try await writer.requireCheckpoint(.remote, atLeast: confirmed)
        }
    }
    let recording = try await writer.waitForClose(endUS: 60 * secUS)
    let packed = try #require(try await store.packTrack(recording.id, channel: .remote))
    let remoteParts = try #require(recording.tracks.first { $0.channel == .remote }).parts

    let embedder: @Sendable ([Int16]) throws -> [Float]? = { samples in
        guard !samples.isEmpty else { return nil }
        let meanAbs = Double(samples.reduce(0) { $0 + abs(Int($1)) }) / Double(samples.count)
        let idx = meanAbs < 1_800 ? 0 : (meanAbs < 4_200 ? 1 : 2)
        var vec = [Float](repeating: 0, count: 3)
        vec[idx] = 1
        return VoiceMatching.normalized(vec)
    }
    let activities = [
        Activity(group: 1, span: Span(0, 20 * secUS)!),
        Activity(group: 2, span: Span(20 * secUS, 40 * secUS)!),
        Activity(group: 3, span: Span(40 * secUS, 60 * secUS)!),
    ]
    let remoteWords = [
        TimedWord(text: "Раз", span: Span(1 * secUS, 5 * secUS)!),
        TimedWord(text: "Два", span: Span(21 * secUS, 25 * secUS)!),
        TimedWord(text: "Три", span: Span(41 * secUS, 45 * secUS)!),
    ]
    let micWords = [TimedWord(text: "Мик", span: Span(0, 1 * secUS)!)]

    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
        diarize: { _, _, _ in activities },
        embedVoice: embedder,
        voiceNamingEnabled: true,
        onPackedVerify: { _ in verifyCount.withLock { $0 += 1 } }
    )
    try await queue.process(meeting: recording.id)
    let key = try await store.analysisRun(for: recording.id).key
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya-v1")
    try await store.assign(.new("Борис"), to: .group(2), in: key, externalID: "boris-v2")
    try await store.assign(.new("Влас"), to: .group(3), in: key, externalID: "vlas-v3")
    try removeAllWAVs(store, meeting: recording.id)
    return (recording, packed, remoteParts, queue)
}

/// Collecting voices verifies a packed track at most once per pass across all windows and voices.
@Test func voiceCollectionVerifiesPackedTrackAtMostOncePerPass() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let verifyCount = OSAllocatedUnfairLock(initialState: 0)
    let (recording, packed, remoteParts, queue) = try await makeThreeVoicePackedMeeting(store: store, verifyCount: verifyCount)

    // 1. Direct RemoteSampleSource across 36 window reads verifies the packed track once.
    verifyCount.withLock { $0 = 0 }
    let source = MeetingStore.RemoteSampleSource(
        parts: remoteParts,
        packed: packed.audio,
        onPackedVerify: { _ in verifyCount.withLock { $0 += 1 } }
    )
    for i in 0..<36 {
        let start = Int64(i) * secUS
        let read = source.samples(in: [Span(start, start + secUS)!])
        #expect(read.unreadable == 0 && read.samples.count == PCMClock.rate)
    }
    #expect(verifyCount.withLock { $0 } == 1)

    // 2. Syncing voice fingerprints for all 3 voices verifies the packed track once for the pass.
    verifyCount.withLock { $0 = 0 }
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 3)
    #expect(verifyCount.withLock { $0 } == 1)

    // 3. Voice naming during trial reprocessing for all 3 voices verifies the packed track once.
    verifyCount.withLock { $0 = 0 }
    let trial = try await store.createTrial(for: recording.id, mode: .offline, cleanEcho: false)
    try await queue.processTrial(trial)
    let review = try await store.review(trial)
    #expect(review.voiceNames == [1: "aglaya-v1", 2: "boris-v2", 3: "vlas-v3"])
    #expect(verifyCount.withLock { $0 } == 1)
}

/// Trial reprocessing on a packed meeting without precomputed voice fingerprints
/// reuses one verified packed reader across fingerprint sync and voice matching (1 verification total).
@Test func trialReprocessingWithoutReadyFingerprintVerifiesPackedTrackOnce() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let verifyCount = OSAllocatedUnfairLock(initialState: 0)
    let (recording, _, _, queue) = try await makeThreeVoicePackedMeeting(store: store, verifyCount: verifyCount)
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Reprocess directly without prior syncVoiceFingerprints(): packed remote track must be verified once.
    verifyCount.withLock { $0 = 0 }
    let trial = try await store.createTrial(for: recording.id, mode: .offline, cleanEcho: false)
    try await queue.processTrial(trial)
    let review = try await store.review(trial)
    #expect(try await store.storedVoiceFingerprints().count == 3)
    #expect(review.voiceNames == [1: "aglaya-v1", 2: "boris-v2", 3: "vlas-v3"])
    #expect(verifyCount.withLock { $0 } == 1)
}

/// A leftover temporary `.tmp.m4a` from an interrupted compression is removed on the next pack
/// while neighboring files (WAVs, final m4a, other channel's temp file, unrelated files, symlinks) stay intact.
@Test func staleTemporaryPackedFileIsCleanedOnNextPackWithoutTouchingNeighborFiles() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    let meetingDir = store.disk.folder(recording.id)
    let fm = FileManager.default

    // Create an already-packed mic.m4a so we confirm it stays byte-for-byte untouched when packing remote.
    let initialMic = try #require(try await store.packTrack(recording.id, channel: .mic))
    let initialMicBytes = try Data(contentsOf: initialMic.audio.file)
    let remoteWAVs = try #require(recording.tracks.first { $0.channel == .remote }).parts
    let remoteWAVBytes = try remoteWAVs.map { try Data(contentsOf: $0.file) }

    // Leftover hidden temporary files from interrupted remote & mic compressions.
    let staleRemoteTmp1 = meetingDir.appending(path: ".remote-\(UUID().uuidString).tmp.m4a")
    let staleRemoteTmp2 = meetingDir.appending(path: ".remote-\(UUID().uuidString).tmp.m4a")
    let staleMicTmp = meetingDir.appending(path: ".mic-\(UUID().uuidString).tmp.m4a")
    try Data("partial-aac-1".utf8).write(to: staleRemoteTmp1)
    try Data("partial-aac-2".utf8).write(to: staleRemoteTmp2)
    try Data("partial-mic".utf8).write(to: staleMicTmp)

    // Neighbor files that must NEVER be touched by remote temp cleanup.
    let dsStore = meetingDir.appending(path: ".DS_Store")
    let nonHiddenTmp = meetingDir.appending(path: "remote.tmp.m4a")
    let nonUUIDTmp = meetingDir.appending(path: ".remote-custom.tmp.m4a")
    let sentinelTarget = f.root.appending(path: "sentinel-target.dat")
    let symlinkTmp = meetingDir.appending(path: ".remote-\(UUID().uuidString).tmp.m4a")
    let dirTmp = meetingDir.appending(path: ".remote-\(UUID().uuidString).tmp.m4a")
    try Data("ds".utf8).write(to: dsStore)
    try Data("visible".utf8).write(to: nonHiddenTmp)
    try Data("custom".utf8).write(to: nonUUIDTmp)
    try Data("keep-me".utf8).write(to: sentinelTarget)
    try fm.createSymbolicLink(at: symlinkTmp, withDestinationURL: sentinelTarget)
    try fm.createDirectory(at: dirTmp, withIntermediateDirectories: false)

    // Next remote pack removes stale remote regular `.tmp.m4a` files and completes compression.
    let packedRemote = try #require(try await store.packTrack(recording.id, channel: .remote))
    #expect(packedRemote.audio.state == .ready)
    #expect(!fm.fileExists(atPath: staleRemoteTmp1.path))
    #expect(!fm.fileExists(atPath: staleRemoteTmp2.path))
    #expect(fm.fileExists(atPath: packedRemote.audio.file.path))
    try await store.verifyPackedAudio(recording.id, channel: .remote)

    // Neighbor files, other channel's temp file, final mic.m4a, WAVs, symlink target, and directory stay intact.
    #expect(fm.fileExists(atPath: staleMicTmp.path))
    #expect(try Data(contentsOf: initialMic.audio.file) == initialMicBytes)
    #expect(try Data(contentsOf: dsStore) == Data("ds".utf8))
    #expect(try Data(contentsOf: nonHiddenTmp) == Data("visible".utf8))
    #expect(try Data(contentsOf: nonUUIDTmp) == Data("custom".utf8))
    #expect(try Data(contentsOf: sentinelTarget) == Data("keep-me".utf8))
    #expect((try? fm.destinationOfSymbolicLink(atPath: symlinkTmp.path)) != nil)
    #expect(fm.fileExists(atPath: dirTmp.path))
    for (part, expectedBytes) in zip(remoteWAVs, remoteWAVBytes) {
        #expect(try Data(contentsOf: part.file) == expectedBytes)
    }

    // Packing mic cleans stale mic temp file while leaving finished remote.m4a untouched.
    let remoteBytes = try Data(contentsOf: packedRemote.audio.file)
    let repackedMic = try #require(try await store.packTrack(recording.id, channel: .mic))
    #expect(repackedMic.audio.state == .ready)
    #expect(!fm.fileExists(atPath: staleMicTmp.path))
    #expect(try Data(contentsOf: packedRemote.audio.file) == remoteBytes)
}

@Test func ensurePackedTrackReusesIntactFileAndMarkVerifiedEnforcesSHA256() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 3, gapAtSecond: nil)
    let first = try #require(try await store.ensurePackedTrack(recording.id, channel: .remote))
    #expect(first.state == .ready)
    #expect(first.verifiedAt == nil)

    // Mark verified only succeeds for matching sha256.
    await #expect(throws: MeetingAudioError.invalidPackedAudio) {
        try await store.markPackedAudioVerified(
            recording.id,
            channel: .remote,
            sha256: String(repeating: "a", count: 64),
            at: Date(timeIntervalSince1970: 1_798_500_000)
        )
    }
    #expect(try await store.packedAudio(for: recording.id, channel: .remote)?.verifiedAt == nil)

    let verifiedDate = Date(timeIntervalSince1970: 1_798_500_123)
    try await store.markPackedAudioVerified(recording.id, channel: .remote, sha256: first.sha256, at: verifiedDate)
    let verified = try #require(try await store.packedAudio(for: recording.id, channel: .remote))
    #expect(verified.verifiedAt == verifiedDate.timeIntervalSince1970)

    // Calling ensurePackedTrack again reuses the existing verified file without re-encoding or clearing verifiedAt.
    let reused = try #require(try await store.ensurePackedTrack(recording.id, channel: .remote))
    #expect(reused.sha256 == first.sha256)
    #expect(reused.verifiedAt == verifiedDate.timeIntervalSince1970)

    // Clearing verifications resets verifiedAt across all tracks while leaving packed files intact.
    try await store.clearAllPackedAudioVerifications()
    let cleared = try #require(try await store.packedAudio(for: recording.id, channel: .remote))
    #expect(cleared.verifiedAt == nil)
    #expect(cleared.state == .ready)
}

@Test func installDownloadedPackedAudioVerifiesAtomicallyAndRejectsCorruption() async throws {
    let source = PackedFixture()
    let target = PackedFixture()
    defer { source.remove(); target.remove() }

    let sourceStore = try await MeetingStore.open(in: source.dir, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: target.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await sourceStore.close(); try? await targetStore.close() } }

    let recording = try await recordSyntheticMeeting(sourceStore, durationSeconds: 3, gapAtSecond: nil)
    let queue = ProcessingQueue(
        store: sourceStore,
        transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "Hello" : "World", span: Span(500_000, 1_500_000)!)], 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 3 * secUS)!)] }
    )
    try await queue.process(meeting: recording.id)
    let packedRemote = try #require(try await sourceStore.packTrack(recording.id, channel: .remote))
    let snapshot = try await sourceStore.exportSyncRecording(recording.id)

    _ = try await targetStore.importSyncRecording(snapshot)
    _ = try await targetStore.registerRemotePackedAudio(
        recording.id,
        channel: .remote,
        sha256: packedRemote.audio.sha256,
        frames: packedRemote.audio.frames
    )

    // Before download: reading samples throws audioNotDownloaded.
    await #expect(throws: MeetingAudioError.audioNotDownloaded) {
        _ = try await targetStore.samples(recording.id, channel: .remote, range: Span(0, 1 * secUS)!)
    }

    // Corrupted download (1 flipped byte) must be rejected without creating destination m4a or changing state.
    let corruptedURL = target.root.appending(path: "corrupted.m4a")
    var badBytes = try Data(contentsOf: packedRemote.audio.file)
    badBytes[badBytes.count / 2] ^= 0xFF
    try badBytes.write(to: corruptedURL)
    await #expect(throws: MeetingAudioError.invalidPackedAudio) {
        _ = try await targetStore.installDownloadedPackedAudio(
            recording.id,
            channel: .remote,
            from: corruptedURL,
            expectedSHA256: packedRemote.audio.sha256,
            expectedFrames: packedRemote.audio.frames
        )
    }
    let afterCorruption = try #require(try await targetStore.packedAudio(for: recording.id, channel: .remote))
    #expect(afterCorruption.state == .remote)
    #expect(afterCorruption.verifiedAt == nil)
    #expect(!FileManager.default.fileExists(atPath: afterCorruption.file.path))

    // Symlink source is also rejected.
    let symlinkURL = target.root.appending(path: "link.m4a")
    try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: packedRemote.audio.file)
    await #expect(throws: MeetingAudioError.invalidPackedAudio) {
        _ = try await targetStore.installDownloadedPackedAudio(
            recording.id,
            channel: .remote,
            from: symlinkURL,
            expectedSHA256: packedRemote.audio.sha256,
            expectedFrames: packedRemote.audio.frames
        )
    }

    // Valid download cleans stale temp files, atomically installs remote.m4a, marks .ready, and enables sample reading.
    let meetingDir = targetStore.disk.folder(recording.id)
    try FileManager.default.createDirectory(at: meetingDir, withIntermediateDirectories: true)
    let staleTmp = meetingDir.appending(path: ".remote-\(UUID().uuidString).tmp.m4a")
    try Data("partial".utf8).write(to: staleTmp)

    let installed = try await targetStore.installDownloadedPackedAudio(
        recording.id,
        channel: .remote,
        from: packedRemote.audio.file,
        expectedSHA256: packedRemote.audio.sha256,
        expectedFrames: packedRemote.audio.frames
    )
    #expect(installed.state == .ready)
    #expect(installed.sha256 == packedRemote.audio.sha256)
    #expect(installed.frames == packedRemote.audio.frames)
    #expect(!FileManager.default.fileExists(atPath: staleTmp.path))
    #expect(FileManager.default.fileExists(atPath: installed.file.path))

    let decoded = try await targetStore.samples(recording.id, channel: .remote, range: Span(0, 1 * secUS)!)
    #expect(decoded.count == 24_000)
    #expect(decoded.contains { abs(Int($0)) > 1_000 })

    // Installing mic.m4a must NOT invalidate the already-measured playback level of remote.
    let targetRecording = try await targetStore.recording(recording.id)
    let remoteTrack = try #require(targetRecording.tracks.first { $0.channel == .remote })
    _ = try await targetStore.levels.level(for: recording.id, track: remoteTrack)
    #expect(await targetStore.levels.measured(for: recording.id, channel: .remote) != nil)
    let packedMic = try #require(try await sourceStore.packTrack(recording.id, channel: .mic))
    _ = try await targetStore.installDownloadedPackedAudio(
        recording.id,
        channel: .mic,
        from: packedMic.audio.file,
        expectedSHA256: packedMic.audio.sha256,
        expectedFrames: packedMic.audio.frames
    )
    #expect(await targetStore.levels.measured(for: recording.id, channel: .remote) != nil)
}

@Test func archiveHelpersEvictM4AWithoutTouchingWAVsAndSurviveTaskCancellation() async throws {
    let f = PackedFixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recording = try await recordSyntheticMeeting(store, durationSeconds: 4, gapAtSecond: nil)
    // Incomplete (unprocessed) recording is not archive-eligible yet.
    #expect(try await store.isArchiveEligible(recording.id) == false)

    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "Hello" : "World", span: Span(0, 1 * secUS)!)], 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 4 * secUS)!)] }
    )
    try await queue.process(meeting: recording.id)
    #expect(try await store.isArchiveEligible(recording.id) == true)
    #expect(try await store.hasConflictingJournal(for: recording.id) == false)
    #expect(try await store.hasReadableAudioParts(for: recording.id, channel: .remote) == true)

    let estimate = try await store.archiveAudioEstimate(for: recording.id)
    #expect(estimate.hasLocalFolder == true)
    #expect(estimate.channels == [.mic, .remote])
    #expect(estimate.estimatedBytes > 0)

    let sigBefore = try #require(try await store.partsSignature(for: recording.id))
    let packed = try await store.packMeeting(recording.id)
    let micPacked = try #require(packed[.mic])
    let remotePacked = try #require(packed[.remote])
    try await store.markPackedAudioVerified(recording.id, channel: .mic, sha256: micPacked.audio.sha256)
    try await store.markPackedAudioVerified(recording.id, channel: .remote, sha256: remotePacked.audio.sha256)
    #expect(try await store.meetingsWithReadyPackedAudio().contains(recording.id))

    // Evicting after verified upload marks state .remote, preserves verifiedAt, removes .m4a, and keeps all WAVs.
    try await store.evictArchivePackedAudio(recording.id, markRemote: true)
    #expect(!FileManager.default.fileExists(atPath: micPacked.audio.file.path))
    #expect(!FileManager.default.fileExists(atPath: remotePacked.audio.file.path))
    for ch in [Channel.mic, .remote] {
        let row = try #require(try await store.packedAudio(for: recording.id, channel: ch))
        #expect(row.state == .remote)
        #expect(row.verifiedAt != nil)
        #expect(try await store.hasLocalPartFiles(recording.id, channel: ch) == true)
    }
    // Original WAV playback still works directly without m4a.
    let wavSamples = try await store.samples(recording.id, channel: .remote, range: Span(0, 1 * secUS)!)
    #expect(wavSamples.contains { abs(Int($0)) > 1_000 })
    #expect(try await store.partsSignature(for: recording.id) == sigBefore)

    // Evicting on failure/cancellation removes .m4a and .ready row even inside a cancelled Task.
    let repacked = try #require(try await store.packTrack(recording.id, channel: .mic))
    #expect(FileManager.default.fileExists(atPath: repacked.audio.file.path))
    let cancelTask = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await store.evictArchivePackedAudio(recording.id, channels: [.mic], markRemote: false)
    }
    try await cancelTask.value
    #expect(!FileManager.default.fileExists(atPath: repacked.audio.file.path))
    #expect(try await store.packedAudio(for: recording.id, channel: .mic) == nil)
    // Remote's previously verified .remote row and all WAV files remain intact.
    #expect(try await store.packedAudio(for: recording.id, channel: .remote)?.state == .remote)
    #expect(try await store.hasLocalPartFiles(recording.id, channel: .mic) == true)

    // F7: Evicting when `state == .remote` still cleans up any orphaned `.m4a` left by a prior crash,
    // and `meetingsWithLocalPackedAudioFiles()` discovers it even when `packedAudio.state` is already `.remote`
    // or when only a stale `.tmp.m4a` remains on disk.
    let orphanM4A = store.disk.packedFile(recording.id, .remote)
    try Data("orphan".utf8).write(to: orphanM4A)
    #expect(FileManager.default.fileExists(atPath: orphanM4A.path))
    #expect(try await store.meetingsWithReadyPackedAudio().contains(recording.id) == false)
    #expect(try await store.meetingsWithLocalPackedAudioFiles().contains(recording.id) == true)
    try await store.evictArchivePackedAudio(recording.id, channels: [.remote], markRemote: true)
    #expect(!FileManager.default.fileExists(atPath: orphanM4A.path))
    #expect(try await store.packedAudio(for: recording.id, channel: .remote)?.state == .remote)
    #expect(try await store.meetingsWithLocalPackedAudioFiles().contains(recording.id) == false)

    let staleTmpM4A = store.disk.folder(recording.id).appending(path: ".mic-\(UUID().uuidString).tmp.m4a")
    try Data("stale-tmp".utf8).write(to: staleTmpM4A)
    #expect(try await store.meetingsWithLocalPackedAudioFiles().contains(recording.id) == true)
    try await store.evictArchivePackedAudio(recording.id, channels: [.mic], markRemote: true)
    #expect(!FileManager.default.fileExists(atPath: staleTmpM4A.path))
    #expect(try await store.hasLocalPartFiles(recording.id, channel: .mic) == true)
    #expect(try await store.hasLocalPartFiles(recording.id, channel: .remote) == true)
}
