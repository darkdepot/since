import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private let sec: Int64 = 1_000_000

private struct SyntheticVoiceSpec {
    let frequencies: [Double]
    let weights: [Double]
}

/// 10 distinct synthetic spectral profiles (8 enrolled + 2 unknown distractors) for AC1-AC5.
private let syntheticVoiceProfiles: [SyntheticVoiceSpec] = [
    .init(frequencies: [130, 260, 520], weights: [1.0, 0.55, 0.25]),
    .init(frequencies: [175, 350, 700], weights: [1.0, 0.60, 0.30]),
    .init(frequencies: [220, 440, 880], weights: [1.0, 0.50, 0.35]),
    .init(frequencies: [280, 560, 1120], weights: [1.0, 0.45, 0.30]),
    .init(frequencies: [340, 680, 1360], weights: [1.0, 0.55, 0.25]),
    .init(frequencies: [420, 840, 1680], weights: [1.0, 0.40, 0.35]),
    .init(frequencies: [510, 1020, 2040], weights: [1.0, 0.50, 0.20]),
    .init(frequencies: [620, 1240, 2480], weights: [1.0, 0.45, 0.30]),
    // Unknown speakers (distinct bands so they never collide with 0..<8):
    .init(frequencies: [760, 1520, 3040], weights: [1.0, 0.50, 0.25]),
    .init(frequencies: [930, 1860, 3720], weights: [1.0, 0.50, 0.25]),
]

/// Deterministic spectral-band embedder over 24 kHz PCM (10 DFT bands tuned to `syntheticVoiceProfiles`).
private func makeSpectralEmbedder(
    calls: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0)
) -> @Sendable ([Int16]) throws -> [Float]? {
    let centerFrequencies: [Double] = syntheticVoiceProfiles.map { $0.frequencies[0] }
    return { samples in
        calls.withLock { $0 += 1 }
        guard !samples.isEmpty else { return nil }
        let sampleRate = 24_000.0
        let n = min(samples.count, 12_000)
        var features = [Float](repeating: 0, count: centerFrequencies.count)
        for (band, freq) in centerFrequencies.enumerated() {
            var re = 0.0
            var im = 0.0
            let omega = 2.0 * Double.pi * freq / sampleRate
            for i in 0..<n {
                let x = Double(samples[i]) / 32_768.0
                let angle = omega * Double(i)
                re += x * cos(angle)
                im += x * sin(angle)
            }
            features[band] = Float(hypot(re, im) / Double(n))
        }
        return VoiceMatching.normalized(features)
    }
}

private struct SyncVoiceSegment {
    let voice: Int
    let startUS: Int64
    let endUS: Int64
    let profileIndex: Int
    let text: String
    let detune: Double
    let blendProfileIndex: Int?
    let blendRatio: Double

    init(
        voice: Int,
        startUS: Int64,
        endUS: Int64,
        profileIndex: Int,
        text: String = "Реплика",
        detune: Double = 0,
        blendProfileIndex: Int? = nil,
        blendRatio: Double = 0
    ) {
        self.voice = voice
        self.startUS = startUS
        self.endUS = endUS
        self.profileIndex = profileIndex
        self.text = text
        self.detune = detune
        self.blendProfileIndex = blendProfileIndex
        self.blendRatio = blendRatio
    }
}

private func synthesizeAndProcessMeeting(
    _ store: MeetingStore,
    meetingID: UUID = UUID(),
    segments: [SyncVoiceSegment],
    durationUS: Int64? = nil,
    embed: (@Sendable ([Int16]) throws -> [Float]?)? = nil,
    voiceNamingEnabled: Bool = false
) async throws -> ReviewKey {
    let totalUS = durationUS ?? (segments.map(\.endUS).max() ?? 15 * sec)
    let totalFrames = Int(totalUS * 3 / 125)
    var remote = [Int16](repeating: 0, count: totalFrames)
    let sampleRate = 24_000.0
    for segment in segments {
        let spec = syntheticVoiceProfiles[segment.profileIndex]
        let blendSpec = segment.blendProfileIndex.map { syntheticVoiceProfiles[$0] }
        let lo = Int(segment.startUS * 3 / 125)
        let hi = min(totalFrames, Int(segment.endUS * 3 / 125))
        let weightSum = spec.weights.reduce(0, +)
        let blendWeightSum = blendSpec?.weights.reduce(0, +) ?? 1.0
        for frame in lo..<hi {
            let t = Double(frame) / sampleRate
            var v = 0.0
            for (freq, weight) in zip(spec.frequencies, spec.weights) {
                v += weight * sin(2.0 * Double.pi * (freq * (1.0 + segment.detune)) * t)
            }
            var sample = v / weightSum
            if let blendSpec, segment.blendRatio > 0 {
                var bv = 0.0
                for (freq, weight) in zip(blendSpec.frequencies, blendSpec.weights) {
                    bv += weight * sin(2.0 * Double.pi * freq * t)
                }
                sample = (1.0 - segment.blendRatio) * sample + segment.blendRatio * (bv / blendWeightSum)
            }
            let scaled = sample * 14_000.0
            remote[frame] = Int16(max(-32_000, min(32_000, Int(scaled))))
        }
    }
    let mic = [Int16](repeating: 40, count: totalFrames)
    let writer = try await store.createRecording(id: meetingID)
    let chunk = 24_000
    var frame = 0
    while frame < totalFrames {
        let count = min(chunk, totalFrames - frame)
        let startUS = Int64(frame) * 125 / 3
        try await writer.requireAccepted(Array(mic[frame..<frame + count]), channel: .mic, startUS: startUS)
        try await writer.requireAccepted(Array(remote[frame..<frame + count]), channel: .remote, startUS: startUS)
        frame += count
        if frame % (10 * chunk) == 0 {
            let confirmed = Int64(frame) * 125 / 3
            try await writer.requireCheckpoint(.mic, atLeast: confirmed)
            try await writer.requireCheckpoint(.remote, atLeast: confirmed)
        }
    }
    _ = try await writer.waitForClose(endUS: totalUS)

    let activities = segments.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) }
    let remoteWords = segments.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }
    let micWords = [TimedWord(text: "Микрофон", span: Span(0, min(500_000, totalUS))!)]
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
        diarize: { _, _, _ in activities },
        embedVoice: embed,
        voiceNamingEnabled: voiceNamingEnabled
    )
    try await queue.process(meeting: writer.id)
    return try await store.analysisRun(for: writer.id).key
}

// MARK: - AC1: Fingerprint transfers and recognizes person on second Mac without audio or recomputation

@Test func syncedFingerprintRecognizesPersonOnSecondMacWithoutAudioOrRecomputation() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let callsA = OSAllocatedUnfairLock(initialState: 0)
    let callsB = OSAllocatedUnfairLock(initialState: 0)
    let embedA = makeSpectralEmbedder(calls: callsA)
    let embedB = makeSpectralEmbedder(calls: callsB)
    let aglayaID = UUID().uuidString

    // Mac A records, signs Voice 1 as Aglaya, and computes its voice fingerprint.
    let key1 = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [.init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Привет")],
        durationUS: 22 * sec,
        embed: embedA
    )
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embedA)
    let updatedA = try await queueA.syncVoiceFingerprints()
    #expect(updatedA == [key1.meetingID])
    let memoryA = try await storeA.voiceMemory()
    let vectorA = try #require(memoryA[aglayaID])

    // Sync meeting snapshot to Mac B (Mac B has ZERO audio files for key1).
    let snapA = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
    #expect(snapA.tables["voiceFingerprints"]?.count == 1)
    let importResult = try await storeB.importSyncRecording(
        snapA,
        localWriter: "mac-b",
        mergePolicy: .lastWriteWins
    )
    guard case .applied(_, _, let needsUpload) = importResult else {
        Issue.record("Expected .applied, got \(importResult)")
        return
    }
    #expect(!needsUpload)

    // Mac B immediately has Aglaya's voice memory bit-for-bit identical without running embedder.
    let memoryB = try await storeB.voiceMemory()
    #expect(memoryB[aglayaID] == vectorA)
    #expect(callsB.withLock { $0 } == 0)

    // Running syncVoiceFingerprints on Mac B performs 0 embedding calls and keeps the accepted fingerprint.
    let queueB = ProcessingQueue(store: storeB, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embedB)
    let updatedB = try await queueB.syncVoiceFingerprints()
    #expect(updatedB.isEmpty)
    #expect(callsB.withLock { $0 } == 0)
    #expect(try await storeB.storedVoiceFingerprints().count == 1)

    // Repeat import writes zero rows and requests no upload.
    let changesBefore = try await storeB.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    let repeatResult = try await storeB.importSyncRecording(snapA, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    let changesAfter = try await storeB.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    guard case .unchanged(_, _, let repeatNeedsUpload) = repeatResult else {
        Issue.record("Expected .unchanged, got \(repeatResult)")
        return
    }
    #expect(!repeatNeedsUpload)
    #expect(changesAfter == changesBefore)

    // Mac B records a brand-new meeting with Aglaya (profile 0) and an unknown speaker (profile 8):
    // Mac B automatically recognizes Aglaya without any re-labeling on Mac B.
    let key2 = try await synthesizeAndProcessMeeting(
        storeB,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 16 * sec, profileIndex: 0, text: "Обсудим план"),
            .init(voice: 2, startUS: 17 * sec, endUS: 33 * sec, profileIndex: 8, text: "Новый участник"),
        ],
        durationUS: 35 * sec,
        embed: embedB,
        voiceNamingEnabled: true
    )
    let review2 = try await storeB.review(key2)
    #expect(review2.voiceNames == [1: aglayaID])
}

// MARK: - AC2: Voice rejection acts on both Macs and merges by (voice, externalID)

@Test func voiceRejectionAndFingerprintSyncToBothMacsAndMergeByVoiceAndPerson() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString
    let borisID = UUID().uuidString

    // Meeting 1: Enroll Aglaya (profile 0) and Boris (profile 1) on Mac A, sync to Mac B.
    let key1 = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Аглая"),
            .init(voice: 2, startUS: 21 * sec, endUS: 41 * sec, profileIndex: 1, text: "Борис"),
        ],
        durationUS: 43 * sec,
        embed: embed
    )
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    try await storeA.assign(.new("Борис"), to: .group(2), in: key1, externalID: borisID, editedAt: 101, writer: "mac-a")
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queueA.syncVoiceFingerprints()
    _ = try await storeB.importSyncRecording(
        try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a"),
        localWriter: "mac-b",
        mergePolicy: .lastWriteWins
    )

    // Meeting 2: Recorded on Mac A with a lookalike voice (profile 0 blended with 35% of profile 7 —
    // close enough to falsely auto-match Aglaya, yet distinct from true Aglaya so rejection suppresses
    // future lookalike matches without breaking true Aglaya).
    let key2 = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [.init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Похожий голос",
                         blendProfileIndex: 7, blendRatio: 0.35)],
        durationUS: 22 * sec,
        embed: embed,
        voiceNamingEnabled: true
    )
    #expect(try await storeA.review(key2).voiceNames[1] == aglayaID)
    let snap2Base = try await storeA.exportSyncRecording(key2.meetingID, writer: "mac-a")
    let baseImportB = try await storeB.importSyncRecording(snap2Base, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, _) = baseImportB else {
        Issue.record("Expected .applied, got \(baseImportB)")
        return
    }

    // Mac A rejects (voice 1, Aglaya) and computes its fingerprint.
    // On Mac B, voice 1 had locally suggested Boris (e.g. from local memory before sync), and Mac B rejects (voice 1, Boris).
    try await storeA.rejectVoiceName(aglayaID, for: 1, in: key2, editedAt: 200, writer: "mac-a")
    try await queueA.syncVoiceFingerprints()
    try await storeB.disk.db.write { db in
        try db.execute(sql: "INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 1, ?)",
                       arguments: [key2.runID.uuidString, borisID])
    }
    try await storeB.rejectVoiceName(borisID, for: 1, in: key2, editedAt: 210, writer: "mac-b")

    // Sync A -> B, then B -> A.
    let snap2A = try await storeA.exportSyncRecording(key2.meetingID, writer: "mac-a")
    let resAB = try await storeB.importSyncRecording(
        snap2A,
        lastAccepted: baseFP,
        localWriter: "mac-b",
        mergePolicy: .lastWriteWins
    )
    guard case .applied(_, _, let bNeedsUpload) = resAB else {
        Issue.record("Expected .applied on B, got \(resAB)")
        return
    }
    #expect(bNeedsUpload)
    let snap2B = try await storeB.exportSyncRecording(key2.meetingID, writer: "mac-b")
    _ = try await storeA.importSyncRecording(
        snap2B,
        lastAccepted: baseFP,
        localWriter: "mac-a",
        mergePolicy: .lastWriteWins
    )

    // Both Macs must have BOTH rejections (voice 1, aglayaID) and (voice 1, borisID), and voiceNames[1] suppressed.
    for store in [storeA, storeB] {
        let rev = try await store.review(key2)
        #expect(rev.voiceNames[1] == nil)
        let rejectedPairs = try await store.disk.db.read { db in
            try Row.fetchAll(db, sql: "SELECT voice, externalID FROM voiceRejections WHERE run=? ORDER BY externalID",
                             arguments: [key2.runID.uuidString]).map { ($0["voice"] as Int, $0["externalID"] as String) }
        }
        #expect(rejectedPairs.count == 2)
        #expect(Set(rejectedPairs.map(\.1)) == Set([aglayaID, borisID]))
        let fpCount = try await store.storedVoiceFingerprints().filter { $0.run == key2.runID && $0.voice == 1 }.count
        #expect(fpCount == 1)
    }

    // Meeting 3 on Mac B: the lookalike voice is now suppressed, while true Aglaya and Boris are BOTH recognized!
    let key3 = try await synthesizeAndProcessMeeting(
        storeB,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 16 * sec, profileIndex: 0, text: "Похожий голос",
                  blendProfileIndex: 7, blendRatio: 0.35),
            .init(voice: 2, startUS: 17 * sec, endUS: 33 * sec, profileIndex: 1, text: "Точно Борис"),
            .init(voice: 3, startUS: 34 * sec, endUS: 50 * sec, profileIndex: 0, text: "Настоящая Аглая"),
        ],
        durationUS: 52 * sec,
        embed: embed,
        voiceNamingEnabled: true
    )
    let rev3 = try await storeB.review(key3)
    #expect(rev3.voiceNames[1] == nil)
    #expect(rev3.voiceNames[2] == borisID)
    #expect(rev3.voiceNames[3] == aglayaID)
}

// MARK: - AC3: Fingerprint survives deletion of original audio and peer sync updates

@Test func fingerprintSurvivesOriginalAudioDeletionAndPackedEvictionAndPeerSync() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString
    let borisID = UUID().uuidString

    let key = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Первая"),
            .init(voice: 2, startUS: 21 * sec, endUS: 41 * sec, profileIndex: 1, text: "Вторая"),
        ],
        durationUS: 43 * sec,
        embed: embed
    )
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queueA.syncVoiceFingerprints()
    let originalFP = try #require(try await storeA.storedVoiceFingerprints().first)

    // Delete all original WAV files on Mac A and mark packedAudio as remote-only (no audio anywhere on disk).
    let rec = try await storeA.recording(key.meetingID)
    for track in rec.tracks {
        for part in track.parts {
            try? FileManager.default.removeItem(at: part.file)
        }
    }
    try await storeA.disk.db.write { db in
        try db.execute(sql: """
            INSERT OR REPLACE INTO packedAudio(meeting, channel, sha256, frames, verifiedAt, state)
            VALUES (?, 'remote', 'deadbeef', 1032000, NULL, 'remote')
            """, arguments: [key.meetingID.uuidString])
    }

    // Running syncVoiceFingerprints on Mac A with missing audio MUST keep the fingerprint (U10, AC3).
    try await queueA.syncVoiceFingerprints()
    #expect(try await storeA.storedVoiceFingerprints() == [originalFP])
    #expect(try await storeA.voiceMemory()[aglayaID] == originalFP.vector)

    // Sync to Mac B (also zero audio), Mac B signs Voice 2 as Boris and syncs back to Mac A.
    let snapA = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
    let bImport = try await storeB.importSyncRecording(snapA, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, _) = bImport else {
        Issue.record("Expected .applied on B")
        return
    }
    try await storeB.assign(.new("Борис"), to: .group(2), in: key, externalID: borisID, editedAt: 200, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key.meetingID, writer: "mac-b")
    _ = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)

    // Both Macs keep Voice 1's fingerprint and both speaker assignments despite zero audio files.
    for store in [storeA, storeB] {
        #expect(try await store.storedVoiceFingerprints() == [originalFP])
        #expect(try await store.voiceMemory()[aglayaID] == originalFP.vector)
        let rev = try await store.review(key)
        #expect(rev.groupNames[1]?.externalID == aglayaID)
        #expect(rev.groupNames[2]?.externalID == borisID)
    }
}

// MARK: - U10: Incompatible model version or corrupted fingerprint is rejected without ping-pong

@Test func incompatibleModelOrInvalidFingerprintRejectedWithoutPingPong() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString
    let key = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [.init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Тест")],
        durationUS: 22 * sec,
        embed: embed
    )
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queueA.syncVoiceFingerprints()
    let goodSnap = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
    let validFP = try #require(try await storeA.storedVoiceFingerprints().first)

    // 1) Wrong modelVersion -> rejected on import; Mac B does NOT store it.
    var wrongModelSnap = goodSnap
    wrongModelSnap.tables["voiceFingerprints"]?[0]["modelVersion"] = .string("foreign_model_v99")
    let r1 = try await storeB.importSyncRecording(wrongModelSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(_, _, let needsUpload1) = r1 else {
        Issue.record("Expected .applied")
        return
    }
    #expect(!needsUpload1)
    #expect(try await storeB.storedVoiceFingerprints().isEmpty)

    // 2) Wrong inputHash -> rejected.
    var wrongHashSnap = goodSnap
    wrongHashSnap.tables["voiceFingerprints"]?[0]["inputHash"] = .string("0000deadbeef")
    _ = try await storeB.importSyncRecording(wrongHashSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    #expect(try await storeB.storedVoiceFingerprints().isEmpty)

    // 3) Invalid mixed flag (2) or non-finite float (NaN) -> rejected.
    var badMixedSnap = goodSnap
    badMixedSnap.tables["voiceFingerprints"]?[0]["mixed"] = .int(2)
    _ = try await storeB.importSyncRecording(badMixedSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    #expect(try await storeB.storedVoiceFingerprints().isEmpty)

    var nanSnap = goodSnap
    nanSnap.tables["voiceFingerprints"]?[0]["vector"] = .blob(VoiceMemory.encodeVector([Float.nan, 1.0]))
    _ = try await storeB.importSyncRecording(nanSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    #expect(try await storeB.storedVoiceFingerprints().isEmpty)

    // 4) Accept the valid fingerprint on Mac B, then receive an incoming snapshot from another model:
    //    Mac B must preserve its own valid fingerprint AND report needsUpload == false (no cross-model ping-pong!).
    _ = try await storeB.importSyncRecording(goodSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    #expect(try await storeB.storedVoiceFingerprints() == [validFP])

    let rCross = try await storeB.importSyncRecording(wrongModelSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .unchanged(_, _, let needsUploadCross) = rCross else {
        Issue.record("Expected .unchanged without ping-pong, got \(rCross)")
        return
    }
    #expect(!needsUploadCross)
    #expect(try await storeB.storedVoiceFingerprints() == [validFP])

    // 5) Explicit acceptedModelVersion mismatch on import rejects current model too.
    let fixtureC = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: fixtureC.root) }
    let storeC = try await MeetingStore.open(in: fixtureC.directory, deadlineClock: TestRecordingClock())
    defer { Task { try? await storeC.close() } }
    _ = try await storeC.importSyncRecording(
        goodSnap,
        localWriter: "mac-c",
        mergePolicy: .lastWriteWins,
        acceptedModelVersion: "different_local_model"
    )
    #expect(try await storeC.storedVoiceFingerprints().isEmpty)
}

// MARK: - AC4 + LWW State Matrix: Two-Mac convergence in both orders

@Test func speakerMergeLWWMatrixConvergesIdenticallyInBothOrders() async throws {
    enum Order { case aThenB, bThenA }

    struct ScenarioOutcome: Equatable {
        let groupNames: [Int: String]
        let lineAuthors: [String: String]
    }

    func runMatrix(order: Order) async throws -> ScenarioOutcome {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await storeA.close()
                try? await storeB.close()
            }
        }

        // 6 remote voices, each with 2-second gaps so each segment is its own turn:
        // Voice 1: Disjoint edit on A only (AC4)
        // Voice 2: Disjoint edit on B only (AC4)
        // Voice 3: Conflicting edit, different editedAt (A=300, B=500 -> B wins)
        // Voice 4: Conflicting edit, EQUAL editedAt (400), writer "mac-b" > "mac-a" -> B wins
        // Voice 5: Pre-existing baseline signed; A edits (editedAt=600), B undoes -> edit wins over delete
        // Voice 6: Pre-existing baseline signed; A undoes, B untouched -> undo wins (removed)
        // Turns: remote-0 edited on A, remote-1 edited on B (both survive);
        //        remote-2 edited on both (A=700 vs B=650 -> A wins).
        let key = try await synthesizeAndProcessMeeting(
            storeA,
            segments: [
                .init(voice: 1, startUS: 0, endUS: 3 * sec, profileIndex: 0, text: "Слово1"),
                .init(voice: 2, startUS: 5 * sec, endUS: 8 * sec, profileIndex: 1, text: "Слово2"),
                .init(voice: 3, startUS: 10 * sec, endUS: 13 * sec, profileIndex: 2, text: "Слово3"),
                .init(voice: 4, startUS: 15 * sec, endUS: 18 * sec, profileIndex: 3, text: "Слово4"),
                .init(voice: 5, startUS: 20 * sec, endUS: 23 * sec, profileIndex: 4, text: "Слово5"),
                .init(voice: 6, startUS: 25 * sec, endUS: 28 * sec, profileIndex: 5, text: "Слово6"),
            ],
            durationUS: 30 * sec
        )

        // Establish shared baseline with Voice 5 and Voice 6 signed.
        try await storeA.assign(.new("Исходный5"), to: .group(5), in: key, externalID: "base-5", editedAt: 50, writer: "mac-a")
        try await storeA.assign(.new("Исходный6"), to: .group(6), in: key, externalID: "base-6", editedAt: 51, writer: "mac-a")
        let baseSnap = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
        let baseRes = try await storeB.importSyncRecording(baseSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let baseFP, _, _) = baseRes else {
            throw MeetingAudioError.missingMeeting
        }

        // Apply independent edits on Mac A:
        try await storeA.undoAssignment(in: key) // Undoes Voice 6
        try await storeA.assign(.new("Аглая"), to: .group(1), in: key, externalID: "p-aglaya", editedAt: 200, writer: "mac-a")
        try await storeA.assign(.new("Старый3"), to: .group(3), in: key, externalID: "p-old3", editedAt: 300, writer: "mac-a")
        try await storeA.assign(.new("РавныйA"), to: .group(4), in: key, externalID: "p-tieA", editedAt: 400, writer: "mac-a")
        try await storeA.assign(.new("Правка5"), to: .group(5), in: key, externalID: "p-edit5", editedAt: 600, writer: "mac-a")
        try await storeA.assign(.new("Строка0A"), to: .turn("remote-0"), in: key, externalID: "p-line0A", editedAt: 610, writer: "mac-a")
        try await storeA.assign(.new("Строка2A"), to: .turn("remote-2"), in: key, externalID: "p-line2A", editedAt: 700, writer: "mac-a")

        // Apply independent edits on Mac B:
        // First undo Voice 6? No, B leaves Voice 6 untouched and clears Voice 5 via direct delete of baseline row to simulate undo of voice 5.
        try await storeB.disk.db.write { db in
            try db.execute(sql: "DELETE FROM assignments WHERE run=? AND voice=5", arguments: [key.runID.uuidString])
        }
        try await storeB.assign(.new("Борис"), to: .group(2), in: key, externalID: "p-boris", editedAt: 205, writer: "mac-b")
        try await storeB.assign(.new("Новый3"), to: .group(3), in: key, externalID: "p-new3", editedAt: 500, writer: "mac-b")
        try await storeB.assign(.new("РавныйB"), to: .group(4), in: key, externalID: "p-tieB", editedAt: 400, writer: "mac-b")
        try await storeB.assign(.new("Строка1B"), to: .turn("remote-1"), in: key, externalID: "p-line1B", editedAt: 620, writer: "mac-b")
        try await storeB.assign(.new("Строка2B"), to: .turn("remote-2"), in: key, externalID: "p-line2B", editedAt: 650, writer: "mac-b")

        // Synchronize in the requested order (2 hops so both converge).
        switch order {
        case .aThenB:
            let snapA1 = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
            _ = try await storeB.importSyncRecording(snapA1, lastAccepted: baseFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            let snapB1 = try await storeB.exportSyncRecording(key.meetingID, writer: "mac-b")
            _ = try await storeA.importSyncRecording(snapB1, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
        case .bThenA:
            let snapB1 = try await storeB.exportSyncRecording(key.meetingID, writer: "mac-b")
            _ = try await storeA.importSyncRecording(snapB1, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            let snapA1 = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
            _ = try await storeB.importSyncRecording(snapA1, lastAccepted: baseFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        }

        let revA = try await storeA.review(key)
        let revB = try await storeB.review(key)
        let groupsA = revA.groupNames.compactMapValues(\.externalID)
        let groupsB = revB.groupNames.compactMapValues(\.externalID)
        let linesA = revA.authors.compactMapValues(\.externalID)
        let linesB = revB.authors.compactMapValues(\.externalID)
        #expect(groupsA == groupsB)
        #expect(linesA == linesB)
        return ScenarioOutcome(groupNames: groupsA, lineAuthors: linesA)
    }

    let ab = try await runMatrix(order: .aThenB)
    let ba = try await runMatrix(order: .bThenA)
    #expect(ab == ba)
    #expect(ab.groupNames == [
        1: "p-aglaya",
        2: "p-boris",
        3: "p-new3",
        4: "p-tieB",
        5: "p-edit5",
    ])
    #expect(ab.lineAuthors == [
        "remote-0": "p-line0A",
        "remote-1": "p-line1B",
        "remote-2": "p-line2A",
    ])
}

// MARK: - U9: New processing run replaces older run and transfers peer signatures in both orders

@Test func newProcessingRunReplacesOlderRunAndTransfersPeerSignaturesInBothOrders() async throws {
    enum Order { case newerArrivesAtPeerFirst, olderPeerEditArrivesAtOriginFirst }

    for order in [Order.newerArrivesAtPeerFirst, .olderPeerEditArrivesAtOriginFirst] {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await storeA.close()
                try? await storeB.close()
            }
        }

        let aglayaID = UUID().uuidString
        let borisID = UUID().uuidString
        let segs: [SyncVoiceSegment] = [
            .init(voice: 1, startUS: 0, endUS: 4 * sec, profileIndex: 0, text: "Первая реплика"),
            .init(voice: 2, startUS: 6 * sec, endUS: 10 * sec, profileIndex: 1, text: "Вторая реплика"),
        ]
        let key1 = try await synthesizeAndProcessMeeting(storeA, segments: segs, durationUS: 12 * sec)

        // Seed voiceNames on voice 2 for Boris so Mac B can legitimately reject (voice 2, borisID) while signing voice 1 as Aglaya.
        try await storeA.disk.db.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?)",
                           arguments: [key1.runID.uuidString, borisID])
        }

        // Sync Run 1 from A to B.
        let snap1 = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
        let initRes = try await storeB.importSyncRecording(snap1, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let baseFP, _, _) = initRes else {
            Issue.record("Expected .applied")
            return
        }

        // Mac B edits Run 1 (signs voice 1 as Aglaya, rejects voice 2 != Boris).
        try await storeB.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 300, writer: "mac-b")
        try await storeB.rejectVoiceName(borisID, for: 2, in: key1, editedAt: 301, writer: "mac-b")

        // Mac A creates and publishes Run 2 (newer processing run with the same two voices).
        let trial = try await storeA.createTrial(for: key1.meetingID, mode: .offline)
        let trialQueue = ProcessingQueue(
            store: storeA,
            transcribe: { track, _ in
                if track.channel == .mic {
                    return ([TimedWord(text: "Микрофон", span: Span(0, 500_000)!)], 0)
                }
                return (segs.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }, 0)
            },
            diarize: { _, _, _ in segs.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } }
        )
        try await trialQueue.processTrial(trial)
        _ = try await storeA.publishTrial(trial)

        switch order {
        case .newerArrivesAtPeerFirst:
            let snapRun2 = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
            let resB = try await storeB.importSyncRecording(
                snapRun2,
                lastAccepted: baseFP,
                localWriter: "mac-b",
                mergePolicy: .lastWriteWins
            )
            guard case .applied(_, let hadLocal, let needsUpload) = resB else {
                Issue.record("Expected .applied on B for Run 2")
                return
            }
            #expect(hadLocal)
            #expect(needsUpload)
            let snapBRun2 = try await storeB.exportSyncRecording(key1.meetingID, writer: "mac-b")
            _ = try await storeA.importSyncRecording(
                snapBRun2,
                lastAccepted: baseFP,
                localWriter: "mac-a",
                mergePolicy: .lastWriteWins
            )

        case .olderPeerEditArrivesAtOriginFirst:
            let snapBOld = try await storeB.exportSyncRecording(key1.meetingID, writer: "mac-b")
            let resA = try await storeA.importSyncRecording(
                snapBOld,
                lastAccepted: baseFP,
                localWriter: "mac-a",
                mergePolicy: .lastWriteWins
            )
            guard case .applied(_, _, let needsUpload) = resA else {
                Issue.record("Expected .applied when transferring older peer edits onto Run 2, got \(resA)")
                return
            }
            #expect(needsUpload)
            let snapARun2 = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
            _ = try await storeB.importSyncRecording(
                snapARun2,
                lastAccepted: baseFP,
                localWriter: "mac-b",
                mergePolicy: .lastWriteWins
            )
        }

        // Both Macs must be on Run 2 with Aglaya's signature and Boris's rejection transferred.
        for store in [storeA, storeB] {
            let run = try await store.analysisRun(for: key1.meetingID)
            #expect(run.key == trial)
            let rev = try await store.review(trial)
            #expect(rev.groupNames[1]?.externalID == aglayaID)
            let rejCount = try await store.disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM voiceRejections WHERE run=? AND voice=2 AND externalID=?",
                                 arguments: [trial.runID.uuidString, borisID])
            }
            #expect(rejCount == 1)
        }
    }
}

// MARK: - AC5: Multi-speaker recognition accuracy on synthetic voices is identical on Mac B without audio

@Test func syntheticMultiSpeakerRecognitionAccuracyMatchesOriginWithoutAudio() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let speakerCount = 8
    let personIDs = (0..<speakerCount).map { _ in UUID().uuidString }
    let personNames = ["Аглая", "Борис", "Вера", "Глеб", "Дарья", "Егор", "Жанна", "Захар"]

    // Enroll 8 synthetic voices across 2 meetings on Mac A, compute fingerprints, sync snapshots (zero audio) to Mac B.
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    for batch in 0..<2 {
        var segs: [SyncVoiceSegment] = []
        for localIdx in 0..<4 {
            let speaker = batch * 4 + localIdx
            let start = Int64(localIdx) * 18 * sec
            segs.append(.init(voice: localIdx + 1, startUS: start, endUS: start + 16 * sec,
                              profileIndex: speaker, text: "Голос\(speaker)"))
        }
        let key = try await synthesizeAndProcessMeeting(storeA, segments: segs, durationUS: 74 * sec, embed: embed)
        for localIdx in 0..<4 {
            let speaker = batch * 4 + localIdx
            try await storeA.assign(.new(personNames[speaker]), to: .group(localIdx + 1), in: key,
                                    externalID: personIDs[speaker], editedAt: Int64(100 + speaker), writer: "mac-a")
        }
        try await queueA.syncVoiceFingerprints()
        let snap = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
        _ = try await storeB.importSyncRecording(snap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    }

    // Verify bit-for-bit identical voiceMemory across all 8 speakers on Mac B (with zero enrolled audio on disk).
    let memA = try await storeA.voiceMemory()
    let memB = try await storeB.voiceMemory()
    #expect(memA.count == speakerCount)
    #expect(memB == memA)

    // Evaluate recognition on a fresh test meeting with all 8 enrolled speakers (with slight pitch detune)
    // plus 2 unfamiliar distractor speakers (profiles 8 and 9) on BOTH Mac A and Mac B.
    var evalSegments: [SyncVoiceSegment] = []
    for idx in 0..<10 {
        let start = Int64(idx) * 17 * sec
        evalSegments.append(.init(voice: idx + 1, startUS: start, endUS: start + 15 * sec,
                                  profileIndex: idx, text: "Проверка\(idx)", detune: idx.isMultiple(of: 2) ? 0.008 : -0.008))
    }
    let evalKeyA = try await synthesizeAndProcessMeeting(
        storeA, segments: evalSegments, durationUS: 172 * sec, embed: embed, voiceNamingEnabled: true
    )
    let evalKeyB = try await synthesizeAndProcessMeeting(
        storeB, segments: evalSegments, durationUS: 172 * sec, embed: embed, voiceNamingEnabled: true
    )
    let namesA = try await storeA.review(evalKeyA).voiceNames
    let namesB = try await storeB.review(evalKeyB).voiceNames

    // Mac B must match Mac A's recognition accuracy exactly: all 8 enrolled recognized, 2 unknowns unnamed.
    #expect(namesB == namesA)
    for idx in 0..<speakerCount {
        #expect(namesB[idx + 1] == personIDs[idx])
    }
    #expect(namesB[9] == nil)
    #expect(namesB[10] == nil)
}

// MARK: - Review Round 1 Regressions (Findings 2, 3, 4, 8, 9)

@Test func incomingUpdateDefersWhileLocalContinuationRunIsQueuedOrRunning() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let key1 = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [.init(voice: 1, startUS: 0, endUS: 10 * sec, profileIndex: 0, text: "Первая часть")],
        durationUS: 12 * sec
    )
    let snap1 = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
    let initRes = try await storeB.importSyncRecording(snap1, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, _) = initRes else {
        Issue.record("Expected .applied")
        return
    }

    // Mac B edits Run 1.
    try await storeB.assign(.new("Аглая"), to: .group(1), in: key1, externalID: UUID().uuidString, editedAt: 200, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key1.meetingID, writer: "mac-b")

    // On Mac A, a continuation run (publication 2, status='running') is in progress with extra parts.
    let continuationRunID = UUID().uuidString
    try await storeA.disk.db.write { db in
        try db.execute(sql: """
            INSERT INTO runs(id, meeting, kind, baseRun, publication, status, nextStep, stoppedAt)
            VALUES (?, ?, 'afterStop', ?, 2, 'running', 1, 999999)
            """, arguments: [continuationRunID, key1.meetingID.uuidString, key1.runID.uuidString])
        try db.execute(sql: """
            INSERT INTO parts(meeting, channel, number, startUS, samples, sha256)
            VALUES (?, 'remote', 99, 12000000, 24000, 'cont-part-sha')
            """, arguments: [key1.meetingID.uuidString])
    }

    // Importing Mac B's Run 1 edit MUST defer with `.recordingInProgress` without deleting the continuation.
    let resA = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
    #expect(resA == .recordingInProgress)

    try await storeA.disk.db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE id=? AND status='running'",
                                 arguments: [continuationRunID]) == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM parts WHERE meeting=? AND number=99",
                                 arguments: [key1.meetingID.uuidString]) == 1)
    }
}

@Test func sameRunSpeakerImportPreservesPriorRunsBaseRunAndReviewEvents() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let segs: [SyncVoiceSegment] = [
        .init(voice: 1, startUS: 0, endUS: 4 * sec, profileIndex: 0, text: "Первый"),
        .init(voice: 2, startUS: 6 * sec, endUS: 10 * sec, profileIndex: 1, text: "Второй"),
    ]
    let key1 = try await synthesizeAndProcessMeeting(storeA, segments: segs, durationUS: 12 * sec)
    let aglayaID = UUID().uuidString
    let borisID = UUID().uuidString
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 100, writer: "mac-a")

    // Publish a trial run (Run 2 with baseRun = Run 1), leaving 2 runs + reviewEvents on Mac A.
    let trial = try await storeA.createTrial(for: key1.meetingID, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: storeA,
        transcribe: { track, _ in
            if track.channel == .mic { return ([TimedWord(text: "Микрофон", span: Span(0, 500_000)!)], 0) }
            return (segs.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }, 0)
        },
        diarize: { _, _, _ in segs.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } }
    )
    try await trialQueue.processTrial(trial)
    _ = try await storeA.publishTrial(trial)

    let runCountBefore = try await storeA.disk.db.read { db in
        try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE meeting=?", arguments: [key1.meetingID.uuidString])
    }
    let reviewEventsBefore = try await storeA.disk.db.read { db in
        try Int.fetchOne(db, sql: "SELECT count(*) FROM reviewEvents WHERE run IN (SELECT id FROM runs WHERE meeting=?)",
                         arguments: [key1.meetingID.uuidString]) ?? 0
    }
    #expect(runCountBefore == 2)
    #expect(reviewEventsBefore > 0)

    // Sync Run 2 to Mac B; Mac B signs Voice 2 as Boris and sends back to Mac A.
    let snapA = try await storeA.exportSyncRecording(key1.meetingID, writer: "mac-a")
    let importB = try await storeB.importSyncRecording(snapA, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, _) = importB else {
        Issue.record("Expected .applied on B")
        return
    }
    try await storeB.assign(.new("Борис"), to: .group(2), in: trial, externalID: borisID, editedAt: 200, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key1.meetingID, writer: "mac-b")

    let importA = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
    guard case .applied = importA else {
        Issue.record("Expected .applied on A, got \(importA)")
        return
    }

    // Mac A must have BOTH voices AND still preserve Run 1, Run 2's baseRun, and reviewEvents!
    let revA = try await storeA.review(trial)
    #expect(revA.groupNames[1]?.externalID == aglayaID)
    #expect(revA.groupNames[2]?.externalID == borisID)
    try await storeA.disk.db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE meeting=?",
                                 arguments: [key1.meetingID.uuidString]) == 2)
        #expect(try String.fetchOne(db, sql: "SELECT baseRun FROM runs WHERE id=?",
                                    arguments: [trial.runID.uuidString]) == key1.runID.uuidString)
        let reviewEventsAfter = try Int.fetchOne(db, sql: "SELECT count(*) FROM reviewEvents WHERE run IN (SELECT id FROM runs WHERE meeting=?)",
                                                 arguments: [key1.meetingID.uuidString]) ?? 0
        #expect(reviewEventsAfter == reviewEventsBefore)
    }
}

@Test func deletedWAVWithoutPackedAudioExportsProjectedFingerprintAndPreservesOnBothMacs() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString
    let borisID = UUID().uuidString
    let key = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Первая"),
            .init(voice: 2, startUS: 21 * sec, endUS: 41 * sec, profileIndex: 1, text: "Вторая"),
        ],
        durationUS: 43 * sec,
        embed: embed
    )
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queueA.syncVoiceFingerprints()
    let vectorA = try #require(try await storeA.voiceMemory()[aglayaID])

    // Delete ALL original WAVs on Mac A with NO packedAudio row at all!
    let rec = try await storeA.recording(key.meetingID)
    for track in rec.tracks {
        for part in track.parts { try FileManager.default.removeItem(at: part.file) }
    }
    let unreadable = try await storeA.unreadableParts(for: key.meetingID)
    #expect(!unreadable.isEmpty)

    // Export through the real unreadableParts path (as SyncMeetingTransfer.exportPackage does).
    let snapA = try await storeA.exportSyncRecording(key.meetingID, unreadableParts: unreadable, writer: "mac-a")
    let importB = try await storeB.importSyncRecording(snapA, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, let bNeedsUpload) = importB else {
        Issue.record("Expected .applied on B")
        return
    }
    #expect(!bNeedsUpload)
    #expect(try await storeB.voiceMemory()[aglayaID] == vectorA)

    // Mac B keeps the fingerprint across syncVoiceFingerprints (zero audio).
    let queueB = ProcessingQueue(store: storeB, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    _ = try await queueB.syncVoiceFingerprints()
    #expect(try await storeB.voiceMemory()[aglayaID] == vectorA)

    // Mac B signs Voice 2 and syncs back to Mac A: Mac A keeps its valid fingerprint with needsUpload == false (no bounce!).
    try await storeB.assign(.new("Борис"), to: .group(2), in: key, externalID: borisID, editedAt: 200, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key.meetingID, writer: "mac-b")
    let importA = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
    guard case .applied(_, _, let aNeedsUpload) = importA else {
        Issue.record("Expected .applied on A")
        return
    }
    #expect(!aNeedsUpload)
    #expect(try await storeA.voiceMemory()[aglayaID] == vectorA)
}

@Test func computeVoiceNamesFiresOnVoiceFingerprintSavedCallback() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString

    // Meeting 1 signed as Aglaya, fingerprint NOT yet computed.
    let key1 = try await synthesizeAndProcessMeeting(
        store,
        segments: [.init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Обучение")],
        durationUS: 22 * sec,
        embed: embed
    )
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 100, writer: "mac-a")
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Record Meeting 2 and process it with voiceNamingEnabled=true on a ProcessingQueue with callback set:
    // computeVoiceNames computes Meeting 1's missing fingerprint and MUST fire the callback!
    let savedMeetings = OSAllocatedUnfairLock(initialState: Set<UUID>())
    let segs2 = [SyncVoiceSegment(voice: 1, startUS: 0, endUS: 16 * sec, profileIndex: 0, text: "Узнавание")]
    let totalUS: Int64 = 18 * sec
    let totalFrames = Int(totalUS * 3 / 125)
    var remote = [Int16](repeating: 0, count: totalFrames)
    let spec = syntheticVoiceProfiles[0]
    let wSum = spec.weights.reduce(0, +)
    for frame in 0..<Int(16 * sec * 3 / 125) {
        let t = Double(frame) / 24_000.0
        var v = 0.0
        for (freq, weight) in zip(spec.frequencies, spec.weights) { v += weight * sin(2.0 * Double.pi * freq * t) }
        remote[frame] = Int16(max(-32_000, min(32_000, Int((v / wSum) * 14_000.0))))
    }
    let writer = try await store.createRecording()
    var frame = 0
    while frame < totalFrames {
        let count = min(24_000, totalFrames - frame)
        let startUS = Int64(frame) * 125 / 3
        try await writer.requireAccepted([Int16](repeating: 40, count: count), channel: .mic, startUS: startUS)
        try await writer.requireAccepted(Array(remote[frame..<frame + count]), channel: .remote, startUS: startUS)
        frame += count
    }
    _ = try await writer.waitForClose(endUS: totalUS)

    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in
            if track.channel == .mic { return ([TimedWord(text: "Микрофон", span: Span(0, 500_000)!)], 0) }
            return (segs2.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }, 0)
        },
        diarize: { _, _, _ in segs2.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } },
        embedVoice: embed,
        voiceNamingEnabled: true
    )
    queue.setOnVoiceFingerprintSaved { id in
        savedMeetings.withLock { _ = $0.insert(id) }
    }
    try await queue.process(meeting: writer.id)

    #expect(savedMeetings.withLock { $0 } == [key1.meetingID])
    let run2 = try await store.analysisRun(for: writer.id)
    #expect(try await store.review(run2.key).voiceNames[1] == aglayaID)
}

@Test func mergedSpeakerUndoReversesTrueLatestEditAndPreservesTransferredFlag() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let key = try await synthesizeAndProcessMeeting(
        storeA,
        segments: [
            .init(voice: 1, startUS: 0, endUS: 3 * sec, profileIndex: 0, text: "Первый"),
            .init(voice: 2, startUS: 5 * sec, endUS: 8 * sec, profileIndex: 1, text: "Второй"),
            .init(voice: 3, startUS: 10 * sec, endUS: 13 * sec, profileIndex: 2, text: "Третий"),
        ],
        durationUS: 15 * sec
    )
    // Add a transferred=1 line override on remote-0 before baseline sync.
    try await storeA.assign(.new("Перенесённый"), to: .turn("remote-0"), in: key, externalID: "p-xfer", editedAt: 50, writer: "mac-a")
    try await storeA.disk.db.write { db in
        try db.execute(sql: "UPDATE assignments SET transferred=1 WHERE run=? AND turn='remote-0'",
                       arguments: [key.runID.uuidString])
    }

    let baseSnap = try await storeA.exportSyncRecording(key.meetingID, writer: "mac-a")
    let initB = try await storeB.importSyncRecording(baseSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
    guard case .applied(let baseFP, _, _) = initB else {
        Issue.record("Expected .applied")
        return
    }

    // On Mac A: user signs Voice 2 FIRST (editedAt=100), then signs Voice 1 SECOND (editedAt=200).
    try await storeA.assign(.new("Борис"), to: .group(2), in: key, externalID: "p-boris", editedAt: 100, writer: "mac-a")
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key, externalID: "p-aglaya", editedAt: 200, writer: "mac-a")

    // On Mac B: independent edit on Voice 3 at editedAt=150.
    try await storeB.assign(.new("Вера"), to: .group(3), in: key, externalID: "p-vera", editedAt: 150, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key.meetingID, writer: "mac-b")

    _ = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)

    // Verify transferred=1 line override kept transferred=1 after LWW merge.
    let transferredFlag = try await storeA.disk.db.read { db in
        try Int.fetchOne(db, sql: "SELECT transferred FROM assignments WHERE run=? AND turn='remote-0'",
                         arguments: [key.runID.uuidString])
    }
    #expect(transferredFlag == 1)

    // Undo on Mac A MUST undo Voice 1 (editedAt=200, the actual last edit), NOT Voice 2!
    try await storeA.undoAssignment(in: key)
    let revAfterUndo = try await storeA.review(key)
    #expect(revAfterUndo.groupNames[1] == nil)
    #expect(revAfterUndo.groupNames[2]?.externalID == "p-boris")
    #expect(revAfterUndo.groupNames[3]?.externalID == "p-vera")
}

// MARK: - Review Round 2 Regressions (Findings 2 & 3: deleted WAV + trial history + foreign model)

@Test func peerEditReturnedAfterWAVDeletionWithForeignModelPreservesTrialHistoryAndOnlyFingerprint() async throws {
    let fA = ReviewFixture(), fB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fA.root)
        try? FileManager.default.removeItem(at: fB.root)
    }
    let storeA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let embed = makeSpectralEmbedder()
    let aglayaID = UUID().uuidString
    let borisID = UUID().uuidString
    let segs: [SyncVoiceSegment] = [
        .init(voice: 1, startUS: 0, endUS: 20 * sec, profileIndex: 0, text: "Первая"),
        .init(voice: 2, startUS: 22 * sec, endUS: 42 * sec, profileIndex: 1, text: "Вторая"),
    ]
    let key1 = try await synthesizeAndProcessMeeting(storeA, segments: segs, durationUS: 44 * sec, embed: embed)
    try await storeA.assign(.new("Аглая"), to: .group(1), in: key1, externalID: aglayaID, editedAt: 100, writer: "mac-a")

    // Publish trial Run 2 so Mac A has 2 runs + baseRun + reviewEvents.
    let trial = try await storeA.createTrial(for: key1.meetingID, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: storeA,
        transcribe: { track, _ in
            if track.channel == .mic { return ([TimedWord(text: "Микрофон", span: Span(0, 500_000)!)], 0) }
            return (segs.map { TimedWord(text: $0.text, span: Span($0.startUS, $0.endUS)!) }, 0)
        },
        diarize: { _, _, _ in segs.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } },
        embedVoice: embed
    )
    try await trialQueue.processTrial(trial)
    _ = try await storeA.publishTrial(trial)

    // Compute Voice 1's fingerprint on published Run 2, then delete ALL WAVs with NO packedAudio row!
    let queueA = ProcessingQueue(store: storeA, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queueA.syncVoiceFingerprints()
    let vectorA = try #require(try await storeA.voiceMemory()[aglayaID])
    let reviewEventsBefore = try await storeA.disk.db.read { db in
        try Int.fetchOne(db, sql: "SELECT count(*) FROM reviewEvents WHERE run IN (SELECT id FROM runs WHERE meeting=?)",
                         arguments: [key1.meetingID.uuidString]) ?? 0
    }
    let rec = try await storeA.recording(key1.meetingID)
    for track in rec.tracks {
        for part in track.parts { try FileManager.default.removeItem(at: part.file) }
    }
    let unreadable = try await storeA.unreadableParts(for: key1.meetingID)
    #expect(!unreadable.isEmpty)

    // Mac A exports with unreadableParts projection -> Mac B runs a FOREIGN model so it rejects the
    // fingerprint and has zero audio to compute its own.
    let snapA = try await storeA.exportSyncRecording(key1.meetingID, unreadableParts: unreadable, writer: "mac-a")
    let importB = try await storeB.importSyncRecording(
        snapA,
        localWriter: "mac-b",
        mergePolicy: .lastWriteWins,
        acceptedModelVersion: "foreign_model_v99"
    )
    guard case .applied(let baseFP, _, _) = importB else {
        Issue.record("Expected .applied on B")
        return
    }
    #expect(try await storeB.storedVoiceFingerprints().isEmpty)

    // Mac B signs Voice 2 as Boris and returns the snapshot (with projected parts/gaps and ZERO fingerprints) to Mac A!
    try await storeB.assign(.new("Борис"), to: .group(2), in: trial, externalID: borisID, editedAt: 200, writer: "mac-b")
    let snapB = try await storeB.exportSyncRecording(key1.meetingID, writer: "mac-b")
    #expect(snapB.tables["voiceFingerprints"]?.isEmpty == true)

    _ = try await storeA.importSyncRecording(snapB, lastAccepted: baseFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)

    // On Mac A:
    // 1) Both voices are signed;
    // 2) Run 1 + Run 2 + baseRun + reviewEvents survived (in-place speaker update, NO eraseImportedChildren);
    // 3) Mac A's ONLY valid fingerprint for Voice 1 survived intact!
    let revA = try await storeA.review(trial)
    #expect(revA.groupNames[1]?.externalID == aglayaID)
    #expect(revA.groupNames[2]?.externalID == borisID)
    #expect(try await storeA.voiceMemory()[aglayaID] == vectorA)
    try await storeA.disk.db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE meeting=?",
                                 arguments: [key1.meetingID.uuidString]) == 2)
        #expect(try String.fetchOne(db, sql: "SELECT baseRun FROM runs WHERE id=?",
                                    arguments: [trial.runID.uuidString]) == key1.runID.uuidString)
        let reviewEventsAfter = try Int.fetchOne(db, sql: "SELECT count(*) FROM reviewEvents WHERE run IN (SELECT id FROM runs WHERE meeting=?)",
                                                 arguments: [key1.meetingID.uuidString]) ?? 0
        #expect(reviewEventsAfter == reviewEventsBefore)
    }
}
