import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private let sec: Int64 = 1_000_000
private let markerFloat: Float = 0.3141592
private let loudnessLevels: [Int16] = [2_000, 6_000, 10_000, 14_000]

/// Stand-in embedder: maps mean sample amplitude to a deterministic unit vector with a recognizable marker tail.
private func makeStandInEmbedder(
    calls: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0),
    onCall: (@Sendable () -> Void)? = nil
) -> @Sendable ([Int16]) throws -> [Float]? {
    { samples in
        calls.withLock { $0 += 1 }
        onCall?()
        guard !samples.isEmpty else { return nil }
        let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
        let index = loudnessLevels.indices.min { abs(Int(loudnessLevels[$0]) - mean) < abs(Int(loudnessLevels[$1]) - mean) }!
        var vector = [Float](repeating: 0, count: loudnessLevels.count + 1)
        vector[index] = 1
        vector[loudnessLevels.count] = markerFloat
        return VoiceMatching.normalized(vector)
    }
}

private func markerBytes() -> Data {
    // Raw little-endian bytes of the normalized marker tail for level vectors (norm = sqrt(1 + 0.3141592^2)).
    var vector = [Float](repeating: 0, count: loudnessLevels.count + 1)
    vector[0] = 1
    vector[loudnessLevels.count] = markerFloat
    let tail = VoiceMatching.normalized(vector)!.last!
    var bits = tail.bitPattern.littleEndian
    return withUnsafeBytes(of: &bits) { Data($0) }
}

private func verifyNoMarkerBytes(in root: URL) throws {
    let needle = markerBytes()
    let fm = FileManager.default
    let items = try #require(fm.enumerator(at: root, includingPropertiesForKeys: nil))
    for case let url as URL in items where url.pathExtension == "sqlite" || url.path.hasSuffix("-wal") || url.path.hasSuffix("-shm") {
        let data = try Data(contentsOf: url)
        #expect(data.range(of: needle) == nil, "Found fingerprint marker bytes in \(url.lastPathComponent)")
    }
}

/// Records a closed synthetic meeting with 24 kHz PCM for specified remote voice segments, processes it, and returns its ReviewKey.
private struct VoiceSegment {
    let voice: Int
    let startUS: Int64
    let endUS: Int64
    let level: Int16
    let wordText: String

    init(voice: Int, startUS: Int64, endUS: Int64, level: Int16, wordText: String = "Реплика") {
        self.voice = voice
        self.startUS = startUS
        self.endUS = endUS
        self.level = level
        self.wordText = wordText
    }
}

private func recordVoiceMeeting(
    _ store: MeetingStore,
    segments: [VoiceSegment],
    durationUS: Int64? = nil,
    embed: (@Sendable ([Int16]) throws -> [Float]?)? = nil
) async throws -> ReviewKey {
    let totalUS = durationUS ?? (segments.map(\.endUS).max() ?? 10 * sec)
    let totalFrames = Int(totalUS * 3 / 125)
    var remote = [Int16](repeating: 0, count: totalFrames)
    for segment in segments {
        let lo = Int(segment.startUS * 3 / 125)
        let hi = min(totalFrames, Int(segment.endUS * 3 / 125))
        for frame in lo..<hi {
            remote[frame] = frame.isMultiple(of: 2) ? segment.level : -segment.level
        }
    }
    let mic = [Int16](repeating: 50, count: totalFrames)
    let writer = try await store.createRecording()
    // Write in 1-second chunks (24,000 samples) to satisfy MeetingRecorder's buffer limit.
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
    let remoteWords = segments.map { TimedWord(text: $0.wordText, span: Span($0.startUS, $0.endUS)!) }
    let micWords = [TimedWord(text: "Микрофон", span: Span(0, min(500_000, totalUS))!)]
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
        diarize: { _, _, _ in activities },
        embedVoice: embed
    )
    try await queue.process(meeting: writer.id)
    return try await store.analysisRun(for: writer.id).key
}

@Test func passStoresExactlyOneFingerprintPerSignedVoiceWithTenSecondsAndSkipsShortUnsignedOrMixedMemory() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeStandInEmbedder(calls: calls)
    // Voice 1: 20s signed (gets fingerprint & teaches memory).
    // Voice 2: 9s signed (under 10s -> no fingerprint).
    // Voice 3: 20s unsigned (no fingerprint).
    // Voice 4: 20s signed to unlinked local person (no fingerprint).
    // Voice 5: 20s mixed (half level 0, half level 2 -> gets fingerprint with mixed=true, does NOT teach memory).
    let segments: [VoiceSegment] = [
        .init(voice: 1, startUS: 0, endUS: 10 * sec, level: loudnessLevels[0]),
        .init(voice: 1, startUS: 10 * sec, endUS: 20 * sec, level: loudnessLevels[0]),
        .init(voice: 2, startUS: 20 * sec, endUS: 29 * sec, level: loudnessLevels[1]),
        .init(voice: 3, startUS: 30 * sec, endUS: 50 * sec, level: loudnessLevels[2]),
        .init(voice: 4, startUS: 50 * sec, endUS: 70 * sec, level: loudnessLevels[3]),
        .init(voice: 5, startUS: 70 * sec, endUS: 75 * sec, level: loudnessLevels[0]),
        .init(voice: 5, startUS: 76 * sec, endUS: 81 * sec, level: loudnessLevels[2]),
        .init(voice: 5, startUS: 82 * sec, endUS: 87 * sec, level: loudnessLevels[0]),
        .init(voice: 5, startUS: 88 * sec, endUS: 93 * sec, level: loudnessLevels[2]),
    ]
    let key = try await recordVoiceMeeting(store, segments: segments, durationUS: 95 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    try await store.assign(.new("Борис"), to: .group(2), in: key, externalID: "boris")
    try await store.assign(.new("Локальный"), to: .group(4), in: key)
    try await store.assign(.new("Смешанный"), to: .group(5), in: key, externalID: "mixed-person")

    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()

    let stored = try await store.storedVoiceFingerprints()
    #expect(stored.map(\.voice) == [1, 5])
    #expect(stored[0].mixed == false && stored[1].mixed == true)
    let memory = try await store.voiceMemory()
    #expect(Array(memory.keys) == ["aglaya"])

    // Re-running the pass does zero additional embedding work.
    let before = calls.withLock { $0 }
    try await queue.syncVoiceFingerprints()
    #expect(calls.withLock { $0 } == before)
    #expect(try await store.storedVoiceFingerprints().count == 2)
    try await store.close()
}

@Test func changingGroupSignatureUpdatesPersonMemoryWithoutRecomputingAudio() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeStandInEmbedder(calls: calls)
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
    ], embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    let vector = try #require(try await store.voiceMemory()["aglaya"])
    let countAfterFirst = calls.withLock { $0 }
    #expect(countAfterFirst > 0)

    // Reassign Voice 1 from Aglaya to Boris: memory moves immediately, and the next pass does 0 audio work.
    try await store.assign(.new("Борис"), to: .group(1), in: key, externalID: "boris")
    let moved = try await store.voiceMemory()
    #expect(moved["aglaya"] == nil && moved["boris"] == vector)
    try await queue.syncVoiceFingerprints()
    #expect(calls.withLock { $0 } == countAfterFirst)
    #expect(try await store.voiceMemory()["boris"] == vector)
    try await store.close()
}

@Test func onlyThisLineTrimSplitRestoreAndMergeRecomputeAccurateFingerprints() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeStandInEmbedder(calls: calls)
    // Voice 1 has three separate replies (2s pauses between them so each is its own line).
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0], wordText: "Первая"),
        .init(voice: 1, startUS: 17 * sec, endUS: 32 * sec, level: loudnessLevels[2], wordText: "Вторая"),
        .init(voice: 1, startUS: 34 * sec, endUS: 49 * sec, level: loudnessLevels[1], wordText: "Третья"),
    ], durationUS: 50 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    let initial = try #require(try await store.storedVoiceFingerprints().first)

    // 1) "Only this line" excludes 15..30s -> hash changes, fingerprint recomputes.
    let beforeLineEdit = calls.withLock { $0 }
    try await store.assign(.new("Борис"), to: .turn("remote-1"), in: key, externalID: "boris")
    try await queue.syncVoiceFingerprints()
    let afterLineEdit = try #require(try await store.storedVoiceFingerprints().first)
    #expect(calls.withLock { $0 } > beforeLineEdit)
    #expect(afterLineEdit.inputHash != initial.inputHash)
    // Undo "Only this line" -> hash returns to initial after pass.
    try await store.undoAssignment(in: key)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().first?.inputHash == initial.inputHash)

    // 2) Trim after 33s -> stale fingerprint deleted on trim, pass recomputes for 0..33s.
    let trimOp = UUID()
    let trimmed = try await store.trimRecording(key.meetingID, .after, at: 33 * sec, operation: trimOp)
    try await store.finishSplit(trimOp, meetCommitted: true)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    let afterTrim = try #require(try await store.storedVoiceFingerprints().first)
    #expect(afterTrim.inputHash != initial.inputHash)

    // 3) Restore trimmed piece -> fingerprint recomputes back to full 0..45s.
    let restoreOp = UUID()
    _ = try await store.restorePiece(trimmed.meetingID, to: key.meetingID, operation: restoreOp)
    try await store.finishSplit(restoreOp, meetCommitted: true)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    let afterRestore = try #require(try await store.storedVoiceFingerprints().first)
    #expect(afterRestore.inputHash == initial.inputHash)

    // 4) Split at 25s -> neither half inherits old fingerprint; pass computes one for each half (23s and 22s).
    let splitOp = UUID(), secondID = UUID()
    let split = try await store.splitRecording(key.meetingID, at: 25 * sec, into: secondID, operation: splitOp)
    try await store.finishSplit(splitOp, meetCommitted: true)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    let splitRows = try await store.storedVoiceFingerprints()
    #expect(splitRows.count == 2)
    #expect(splitRows.allSatisfy { $0.inputHash != initial.inputHash })

    // 5) Undo split (merge) -> second meeting erased, first meeting recomputes to full 0..45s.
    let mergeOp = UUID()
    _ = try await store.mergeRecording(key.meetingID, secondID, people: split.people, operation: mergeOp)
    try await store.finishSplit(mergeOp, meetCommitted: true)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try await queue.syncVoiceFingerprints()
    let merged = try await store.storedVoiceFingerprints()
    #expect(merged.count == 1)
    #expect(merged[0].run == key.runID)
    #expect(merged[0].inputHash != splitRows[0].inputHash && merged[0].inputHash != splitRows[1].inputHash)
    #expect(VoiceMatching.cosine(merged[0].vector, initial.vector) > 0.9999)
    try await store.close()
}

@Test func adjacentRepliesOfDifferentVoicesGivenToThirdPersonLeaveBothFingerprintsClean() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    // Voice 1 (Aglaya) has pure speech at level 0 (0..15s) and a separate reply at level 2 (17..22s).
    // Voice 2 (Boris) has an adjacent reply at level 2 (22.2..27.2s) and a separate pure reply at level 1 (29.5..44.5s).
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0], wordText: "Один"),
        .init(voice: 1, startUS: 17 * sec, endUS: 22 * sec, level: loudnessLevels[2], wordText: "ЧужаяОдин"),
        .init(voice: 2, startUS: 22 * sec + 200_000, endUS: 27 * sec + 200_000, level: loudnessLevels[2], wordText: "ЧужаяДва"),
        .init(voice: 2, startUS: 29 * sec + 500_000, endUS: 44 * sec + 500_000, level: loudnessLevels[1], wordText: "Два"),
    ], durationUS: 46 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    try await store.assign(.new("Борис"), to: .group(2), in: key, externalID: "boris")
    // Give both adjacent replies to a third person (Vlas) via "Only this line".
    try await store.assign(.new("Влас"), to: .turn("remote-1"), in: key, externalID: "vlas")
    let vlasLocal = try #require(try await store.review(key).authors["remote-1"]?.id)
    try await store.assign(.existing(vlasLocal), to: .turn("remote-2"), in: key, externalID: "vlas")

    // Verify TranscriptLines really merged the two edited turns into one line.
    let turns = try await store.transcript(key)
    #expect(turns.contains { $0.text == "ЧужаяОдин ЧужаяДва" })

    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    let memory = try await store.voiceMemory()
    let aglayaVec = try #require(memory["aglaya"])
    let borisVec = try #require(memory["boris"])
    // Neither voice should carry any contribution from loudnessLevels[2] (index 2 == 0).
    #expect(aglayaVec[0] > 0.9 && aglayaVec[2] == 0)
    #expect(borisVec[1] > 0.9 && borisVec[2] == 0)
    try await store.close()
}

@Test func oldNonVisibleRunSignatureAndSyntheticMeetingNeverTeachMemory() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
    ], embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 15 * sec)!)] },
        embedVoice: embed
    )
    try await queue.syncVoiceFingerprints()
    #expect(try await store.voiceMemory()["aglaya"] != nil)

    // Publish a new trial run and remove the signature there (leaving the old signature only on the hidden run).
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline)
    try await queue.processTrial(trial)
    try await store.publishTrial(trial)
    // Remove transferred signature from visible trial while keeping the original assignment on `key`.
    try await store.disk.db.write { db in
        try db.execute(sql: "DELETE FROM assignments WHERE run=?", arguments: [trial.runID.uuidString])
    }
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    #expect(try await store.voiceMemory().isEmpty)

    // Synthetic meeting never teaches memory even when signed.
    let syntheticKey = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[1]),
    ], embed: embed)
    try await store.assign(.new("Борис"), to: .group(1), in: syntheticKey, externalID: "boris")
    try await store.disk.db.write { db in
        try db.execute(sql: "INSERT INTO syntheticVoiceMeetings VALUES (?)", arguments: [syntheticKey.meetingID.uuidString])
    }
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    #expect(try await store.voiceMemory().isEmpty)
    try await store.close()
}

@Test func twoVoicesOfOnePersonInOneMeetingWeighAsOneMeetingInMemory() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed: @Sendable ([Int16]) throws -> [Float]? = { samples in
        guard !samples.isEmpty else { return nil }
        let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
        let index = loudnessLevels.indices.min { abs(Int(loudnessLevels[$0]) - mean) < abs(Int(loudnessLevels[$1]) - mean) }!
        var v = [Float](repeating: 0, count: 3)
        v[index] = 1
        return v
    }
    // Meeting 1: Aglaya has Voice 1 ([1,0,0]) AND Voice 2 ([0,1,0]).
    let m1 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
        .init(voice: 2, startUS: 16 * sec, endUS: 31 * sec, level: loudnessLevels[1]),
    ], durationUS: 32 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: m1, externalID: "aglaya")
    let localAglaya = try #require(try await store.review(m1).groupNames[1]?.id)
    try await store.assign(.existing(localAglaya), to: .group(2), in: m1, externalID: "aglaya")

    // Meeting 2: Aglaya has Voice 1 ([0,0,1]).
    let m2 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[2]),
    ], durationUS: 16 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: m2, externalID: "aglaya")

    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 3)

    let actual = try #require(try await store.voiceMemory()["aglaya"])
    let meeting1Mean = VoiceMatching.mean([[1, 0, 0], [0, 1, 0]])!
    let expected = VoiceMatching.mean([meeting1Mean, [0, 0, 1]])!
    for i in 0..<3 {
        #expect(abs(actual[i] - expected[i]) < 1e-5)
    }
    try await store.close()
}

@MainActor
@Test func undoForgetDeleteAndMigrationBackupLeaveZeroFingerprintTracesEvenAfterInterruptedCopy() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    let m1 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
    ], embed: embed)
    let m2 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[1]),
    ], embed: embed)
    let m3 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[2]),
    ], embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: m1, externalID: "aglaya")
    try await store.assign(.new("Борис"), to: .group(1), in: m2, externalID: "boris")
    try await store.assign(.new("Влас"), to: .group(1), in: m3, externalID: "vlas")

    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 3)

    // 1) Migration backup strips voiceFingerprints table and leaves zero raw marker bytes in the backup file.
    try store.disk.backupBeforeMigration(step: 21)
    let backupsDir = f.root.appending(path: "Backups")
    let backupFile = try #require(
        try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("before-21-") }
    )
    let backupDB = try DatabaseQueue(path: backupFile.path)
    #expect(try await backupDB.read { try !$0.tableExists("voiceFingerprints") })
    try backupDB.close()
    #expect(try Data(contentsOf: backupFile).range(of: markerBytes()) == nil)

    // Restoring a stripped v20 backup recreates an empty voiceFingerprints table on open.
    let restoredDir = f.root.deletingLastPathComponent().appending(path: "restored-v20-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: restoredDir) }
    try FileManager.default.createDirectory(at: restoredDir, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: backupFile, to: restoredDir.appending(path: "localcalls.sqlite"))
    let restoredStore = try await MeetingStore.open(in: TestCatalog.directory(at: restoredDir))
    #expect(try await restoredStore.storedVoiceFingerprints().isEmpty)
    try await restoredStore.close()

    // 2) Undo signature on m1 removes its fingerprint immediately.
    try await store.undoAssignment(in: m1)
    #expect(try await store.storedVoiceFingerprints().count == 2)

    // 3) Forget person on m2 removes its fingerprint immediately (and works when person has no row in engine).
    #expect(try await store.forget(externalID: "boris") == [m2.meetingID])
    #expect(try await store.forget(externalID: "never-signed-person").isEmpty)
    #expect(try await store.storedVoiceFingerprints().count == 1)

    // 4) Delete meeting m3 removes the final fingerprint from DB and all backups.
    let scheduler = ProcessingScheduler(queue: queue)
    try await scheduler.delete(meeting: m3.meetingID)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try verifyNoMarkerBytes(in: f.root)

    // 5) Interrupted backup creation (both before strip and before rename) leaves temporary files that reopen removes.
    try await store.assign(.new("Аглая"), to: .group(1), in: m1, externalID: "aglaya")
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)
    try await store.close()

    for failPoint in [WritePoint.beforeBackupStrip, WritePoint.beforeBackupRename] {
        let interrupted = try await MeetingStore.open(in: f.directory, probe: { _, point in
            if point == failPoint { throw MeetingAudioError.diskFull }
        })
        #expect(throws: MeetingAudioError.diskFull) {
            try interrupted.disk.backupBeforeMigration(step: 22)
        }
        let temps = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("creating-") }
        #expect(!temps.isEmpty)
        try await interrupted.close()

        let reopened = try await MeetingStore.open(in: f.directory)
        let remainingTemps = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("creating-") }
        #expect(remainingTemps.isEmpty)
        try await reopened.close()
    }
}

@MainActor
@Test func passYieldsToActiveRecordingAndResumesAfterRestartAndRespectsEnableFlag() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeStandInEmbedder(calls: calls)
    let m1 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
    ], embed: embed)
    let m2 = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[1]),
    ], embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: m1, externalID: "aglaya")
    try await store.assign(.new("Борис"), to: .group(1), in: m2, externalID: "boris")

    // 1) Disabled scheduler (Release build) never computes fingerprints.
    let disabledQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    let disabledScheduler = ProcessingScheduler(queue: disabledQueue, voiceMemoryEnabled: false)
    let disabledTask = Task { try await disabledScheduler.run() }
    try await Task.sleep(for: .milliseconds(80))
    disabledTask.cancel()
    _ = try? await disabledTask.value
    #expect(calls.withLock { $0 } == 0)
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // 2) Active recording blocks the pass completely.
    let activeWriter = try await store.createRecording()
    try await disabledQueue.syncVoiceFingerprints()
    #expect(calls.withLock { $0 } == 0)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    _ = try await activeWriter.waitForClose(endUS: 100_000)

    // 3) Enabled scheduler computes fingerprints when idle and resumes after interruption/reopen.
    let firstSaved = OSAllocatedUnfairLock(initialState: false)
    let slowEmbed = makeStandInEmbedder(calls: calls) {
        if firstSaved.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.05) }
    }
    let enabledQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: slowEmbed)
    let enabledScheduler = ProcessingScheduler(queue: enabledQueue, voiceMemoryEnabled: true)
    let runner = Task { try await enabledScheduler.run() }
    try await waitForTestEvent("first fingerprint saved") {
        let count = try await store.storedVoiceFingerprints().count
        if count >= 1 { firstSaved.withLock { $0 = true } }
        return count >= 1
    }
    runner.cancel()
    _ = try? await runner.value
    try await store.close()

    // Reopen and finish the remaining fingerprints automatically.
    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let resumeQueue = ProcessingQueue(store: reopened, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    let resumeScheduler = ProcessingScheduler(queue: resumeQueue, voiceMemoryEnabled: true)
    let resumed = Task { try await resumeScheduler.run() }
    defer { resumed.cancel() }
    try await waitForTestEvent("both fingerprints computed after reopen") {
        try await reopened.storedVoiceFingerprints().count == 2
    }
    #expect(Set(try await reopened.voiceMemory().keys) == ["aglaya", "boris"])
    resumed.cancel()
    _ = try? await resumed.value
    try await reopened.close()
}

@Test func passDefersUnfinishedTrimUntilWavSwapAndComputesOnlyNewAudio() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    // First 15s at level 0, second 15s at level 2 (aligned on 3s WAV boundaries).
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0], wordText: "Начало"),
        .init(voice: 1, startUS: 15 * sec, endUS: 30 * sec, level: loudnessLevels[2], wordText: "Конец"),
    ], durationUS: 30 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)

    // Trim the first 15s but pause BEFORE finishSplit swaps the active WAV folder.
    let op = UUID()
    _ = try await store.trimRecording(key.meetingID, .before, at: 15 * sec, operation: op)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // After finishSplit installs the trimmed WAV folder, the pass computes the pure level-2 vector.
    try await store.finishSplit(op, meetCommitted: true)
    try await queue.syncVoiceFingerprints()
    let vector = try #require(try await store.voiceMemory()["aglaya"])
    #expect(vector[2] > 0.9 && vector[0] == 0)
    try await store.close()
}

@Test func trimBelowTenSecondsFollowedByForgetLeavesZeroMarkerBytesInOpenWAL() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 6 * sec, level: loudnessLevels[0], wordText: "Коротко"),
        .init(voice: 1, startUS: 8 * sec, endUS: 20 * sec, level: loudnessLevels[0], wordText: "Длинно"),
    ], durationUS: 21 * sec, embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)

    // Trim away the long tail leaving only 6s (<10s), then forget the person while the store stays open.
    let op = UUID()
    _ = try await store.trimRecording(key.meetingID, .after, at: 7 * sec, operation: op)
    try await store.finishSplit(op, meetCommitted: true)
    try await queue.syncVoiceFingerprints()
    _ = try await store.forget(externalID: "aglaya")
    // Verify BOTH localcalls.sqlite and localcalls.sqlite-wal are completely free of marker bytes while still open.
    try verifyNoMarkerBytes(in: f.root)
    try await store.close()
}

@MainActor
@Test func startingRecordingCancelsCurrentVoiceBetweenChunksWithoutFinishingAllChunks() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    // 10 distinct 5s replies = 10 mix chunks + 5 fingerprint chunks = 15 embed calls if uncancelled.
    let segments = (0..<10).map { i in
        VoiceSegment(voice: 1, startUS: Int64(i) * 5 * sec, endUS: Int64(i) * 5 * sec + 4 * sec, level: loudnessLevels[0], wordText: "Слово\(i)")
    }
    let key = try await recordVoiceMeeting(store, segments: segments, durationUS: 50 * sec)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")

    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeStandInEmbedder(calls: calls) {
        Thread.sleep(forTimeInterval: 0.04)
    }
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    let scheduler = ProcessingScheduler(queue: queue, voiceMemoryEnabled: true)
    let runner = Task { try await scheduler.run() }
    defer { runner.cancel() }
    try await waitForTestEvent("first embedding chunk started") { calls.withLock { $0 >= 1 } }
    await scheduler.setRecordingActive(true)
    let afterCancel = calls.withLock { $0 }
    #expect(afterCancel < 10)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    runner.cancel()
    _ = try? await runner.value
    try await store.close()
}

@Test func syntheticMeetingFingerprintIsPrunedEvenWhenMeetingIsInSchedulerExcludedSet() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeStandInEmbedder()
    let key = try await recordVoiceMeeting(store, segments: [
        .init(voice: 1, startUS: 0, endUS: 15 * sec, level: loudnessLevels[0]),
    ], embed: embed)
    try await store.assign(.new("Аглая"), to: .group(1), in: key, externalID: "aglaya")
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] }, embedVoice: embed)
    try await queue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 1)

    // Mark the meeting synthetic and run the pass with that meeting in `excluding` (as Meet does on launch).
    try await store.disk.db.write { db in
        try db.execute(sql: "INSERT INTO syntheticVoiceMeetings VALUES (?)", arguments: [key.meetingID.uuidString])
    }
    try await queue.syncVoiceFingerprints(excluding: [key.meetingID])
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try verifyNoMarkerBytes(in: f.root)
    try await store.close()
}
