import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private let sec: Int64 = 1_000_000
private let voiceLevels: [Int16] = [2_000, 6_000, 10_000, 14_000]

/// Deterministic stand-in embedder mapping mean amplitude to orthogonal basis vectors.
private func makeBasisEmbedder(
    calls: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0),
    shouldFail: (@Sendable () -> Error?)? = nil
) -> @Sendable ([Int16]) throws -> [Float]? {
    { samples in
        calls.withLock { $0 += 1 }
        if let error = shouldFail?() { throw error }
        guard !samples.isEmpty else { return nil }
        let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
        let index = voiceLevels.indices.min { abs(Int(voiceLevels[$0]) - mean) < abs(Int(voiceLevels[$1]) - mean) }!
        var vector = [Float](repeating: 0, count: voiceLevels.count)
        vector[index] = 1
        return VoiceMatching.normalized(vector)
    }
}

private struct Segment {
    let voice: Int
    let startUS: Int64
    let endUS: Int64
    let level: Int16
    let text: String

    init(voice: Int, startUS: Int64, endUS: Int64, level: Int16, text: String = "Реплика") {
        self.voice = voice
        self.startUS = startUS
        self.endUS = endUS
        self.level = level
        self.text = text
    }
}

private func writeClosedMeeting(
    _ store: MeetingStore,
    segments: [Segment],
    durationUS: Int64? = nil
) async throws -> UUID {
    let totalUS = durationUS ?? (segments.map(\.endUS).max() ?? 15 * sec)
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
    return writer.id
}

private func processMeeting(
    _ store: MeetingStore,
    meeting: UUID,
    segments: [Segment],
    durationUS: Int64? = nil,
    embed: (@Sendable ([Int16]) throws -> [Float]?)? = nil,
    voiceNamingEnabled: Bool
) async throws -> ReviewKey {
    let totalUS = durationUS ?? (segments.map(\.endUS).max() ?? 15 * sec)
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
    try await queue.process(meeting: meeting)
    return try await store.analysisRun(for: meeting).key
}

@Test func familiarVoiceNamedAutomaticallyAndUnfamiliarMixedOrShortStayUnnamed() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeBasisEmbedder()

    // Meeting 1: Aglaya speaks 60s and is signed by the owner. Note we do NOT manually call
    // syncVoiceFingerprints() before Meeting 2 — ProcessingQueue must sync pending memory first.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 60 * sec, level: voiceLevels[0], text: "Знакомство")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 60 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 60 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Meeting 2:
    // - Voice 1: Aglaya speaks 15s (familiar >= 15s -> named "aglaya-id").
    // - Voice 2: Aglaya split into a second voice, speaks 15s (same person can name two voices).
    // - Voice 3: Unfamiliar person speaks 20s (level 1 -> unnamed, vector never saved).
    // - Voice 4: Mixed voice (alternating Aglaya level 0 and stranger level 2, 20s -> unnamed).
    // - Voice 5: Aglaya speaks only 9s (< 10s -> unnamed).
    let m2Segs: [Segment] = [
        Segment(voice: 1, startUS: 0, endUS: 15 * sec, level: voiceLevels[0], text: "Один"),
        Segment(voice: 2, startUS: 16 * sec, endUS: 31 * sec, level: voiceLevels[0], text: "Два"),
        Segment(voice: 3, startUS: 32 * sec, endUS: 52 * sec, level: voiceLevels[1], text: "Незнакомый"),
        Segment(voice: 4, startUS: 53 * sec, endUS: 58 * sec, level: voiceLevels[0], text: "СмесьРаз"),
        Segment(voice: 4, startUS: 59 * sec, endUS: 64 * sec, level: voiceLevels[2], text: "СмесьДва"),
        Segment(voice: 4, startUS: 65 * sec, endUS: 70 * sec, level: voiceLevels[0], text: "СмесьТри"),
        Segment(voice: 4, startUS: 71 * sec, endUS: 76 * sec, level: voiceLevels[2], text: "СмесьЧетыре"),
        Segment(voice: 5, startUS: 77 * sec, endUS: 86 * sec, level: voiceLevels[0], text: "Коротко"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 87 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 87 * sec,
                                        embed: embed, voiceNamingEnabled: true)

    let review2 = try await store.review(key2)
    // Only voices 1 and 2 receive Aglaya's voice name.
    #expect(review2.voiceNames == [1: "aglaya-id", 2: "aglaya-id"])
    // Voice names never become owner assignments, people rows, or undoable edits.
    #expect(review2.groupNames.isEmpty)
    #expect(review2.authors.isEmpty)
    #expect(review2.meeting.people.isEmpty)
    #expect(review2.canUndo == false)

    // Only Meeting 1's owner-signed voice has a stored fingerprint; Meeting 2 added zero rows.
    let fingerprints = try await store.storedVoiceFingerprints()
    #expect(fingerprints.count == 1)
    #expect(fingerprints[0].run == key1.runID)
    // Meeting 1 itself did not gain any voice names retroactively.
    #expect(try await store.review(key1).voiceNames.isEmpty)
    try await store.close()
}

@Test func ownerSignatureOverridesVoiceNameSurvivesReprocessingAndVoiceNameNeverTeachesMemory() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeBasisEmbedder()

    // Meeting 1: Aglaya signed by owner.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Первая")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    // Meeting 2: Voice 1 matches Aglaya by voice.
    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 15 * sec, level: voiceLevels[0], text: "Привет"),
        Segment(voice: 1, startUS: 18 * sec, endUS: 33 * sec, level: voiceLevels[0], text: "Вторая"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 35 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 35 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    let initialReview = try await store.review(key2)
    #expect(initialReview.voiceNames == [1: "aglaya-id"])

    // Voice name alone does not teach memory: even after syncing, Meeting 2 has 0 fingerprints.
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: embed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().map(\.run) == [key1.runID])

    // Owner signs only line 0 to Boris -> line 0 shows Boris, line 1 still resolves to voiceName Aglaya.
    try await store.assign(.new("Борис"), to: .turn("remote-0"), in: key2, externalID: "boris-id")
    let lineEdited = try await store.review(key2)
    let remoteTurns = lineEdited.meeting.turns.filter { $0.channel == .remote }
    #expect(remoteTurns.count == 2)
    #expect(lineEdited.participant(for: remoteTurns[0])?.externalID == "boris-id")
    #expect(lineEdited.voiceName(for: remoteTurns[0]) == nil)
    #expect(lineEdited.participant(for: remoteTurns[1]) == nil)
    #expect(lineEdited.voiceName(for: remoteTurns[1]) == "aglaya-id")

    // Owner replaces whole group 1 with Boris -> overrides voice name on every line.
    try await store.assign(.new("Борис"), to: .group(1), in: key2, externalID: "boris-id")
    let groupEdited = try await store.review(key2)
    #expect(groupEdited.groupNames[1]?.externalID == "boris-id")
    #expect(groupEdited.meeting.turns.filter { $0.channel == .remote }.allSatisfy {
        groupEdited.participant(for: $0)?.externalID == "boris-id" && groupEdited.voiceName(for: $0) == nil
    })

    // Reprocess via trial and publish: owner signature (Boris) is preserved and still beats voiceName.
    let trial = try await store.createTrial(for: m2, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in m2Segs.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } },
        embedVoice: embed,
        voiceNamingEnabled: true
    )
    try await trialQueue.processTrial(trial)
    try await store.publishTrial(trial)
    let afterTrial = try await store.review(trial)
    #expect(afterTrial.groupNames[1]?.externalID == "boris-id")
    #expect(afterTrial.meeting.turns.filter { $0.channel == .remote }.allSatisfy {
        afterTrial.participant(for: $0)?.externalID == "boris-id" && afterTrial.voiceName(for: $0) == nil
    })
    try await store.close()
}

@Test func voiceNamingFailureStillCompletesTranscriptAndCrashBeforeSaveRecoversNames() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let failSave = OSAllocatedUnfairLock(initialState: false)
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock(), probe: { _, point in
        if point == .beforeSaveTurns, failSave.withLock({ $0 }) {
            throw MeetingAudioError.unavailable
        }
    })
    let embed = makeBasisEmbedder()

    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Первая")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    // 1) Embedder failure produces empty voice names, but transcription still completes normally.
    struct Boom: Error {}
    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "После сбоя модели")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: makeBasisEmbedder(shouldFail: { Boom() }),
                                        voiceNamingEnabled: true)
    let run2 = try await store.analysisRun(key2)
    #expect(run2.status == .complete)
    let review2 = try await store.review(key2)
    #expect(review2.voiceNames.isEmpty)
    #expect(review2.meeting.turns.contains { $0.text == "После сбоя модели" })

    // 2) Interrupt right between computing voice names and committing `.turns`:
    // the transcript must NOT be marked complete without voice names; after reopen & retry, names are present.
    let m3Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "После перезапуска")]
    let m3 = try await writeClosedMeeting(store, segments: m3Segs, durationUS: 20 * sec)
    failSave.withLock { $0 = true }
    await #expect(throws: ProcessingError.failed) {
        _ = try await processMeeting(store, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                     embed: embed, voiceNamingEnabled: true)
    }
    let interrupted = try await store.analysisRun(for: m3)
    #expect(interrupted.status == .failed)
    #expect(interrupted.step == .turns)
    #expect(try await store.review(interrupted.key).voiceNames.isEmpty)

    try await store.close()
    failSave.withLock { $0 = false }
    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key3 = try await processMeeting(reopened, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await reopened.analysisRun(key3).status == .complete)
    #expect(try await reopened.review(key3).voiceNames == [1: "aglaya-id"])
    try await reopened.close()
}

@Test func forgetErasesVoiceNamesEvenWhenOwnerNeverSignedPersonAndEditsPreserveNames() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeBasisEmbedder()

    // Meeting 1 teaches Aglaya; Meeting 2 gets Aglaya only via voiceNames.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 15 * sec, level: voiceLevels[0], text: "Начало"),
        Segment(voice: 1, startUS: 18 * sec, endUS: 33 * sec, level: voiceLevels[0], text: "Середина"),
        Segment(voice: 1, startUS: 36 * sec, endUS: 51 * sec, level: voiceLevels[0], text: "Конец"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 52 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 52 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 1) Trim after + undo trim (rejection) preserves voiceNames.
    let rejectTrimOp = UUID()
    _ = try await store.trimRecording(m2, .after, at: 35 * sec, operation: rejectTrimOp)
    try await store.finishSplit(rejectTrimOp, meetCommitted: false)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 2) Committed trim after + restore preserves voiceNames.
    let trimOp = UUID()
    let trimmed = try await store.trimRecording(m2, .after, at: 35 * sec, operation: trimOp)
    try await store.finishSplit(trimOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    let restoreOp = UUID()
    _ = try await store.restorePiece(trimmed.meetingID, to: m2, operation: restoreOp)
    try await store.finishSplit(restoreOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 3) Committed split copies voiceNames to both halves; undo split (merge) keeps them on m2.
    let splitOp = UUID(), secondID = UUID()
    let split = try await store.splitRecording(m2, at: 25 * sec, into: secondID, operation: splitOp)
    try await store.finishSplit(splitOp, meetCommitted: true)
    let secondKey = try await store.analysisRun(for: secondID).key
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])
    #expect(try await store.review(secondKey).voiceNames == [1: "aglaya-id"])

    // Rejected merge keeps both halves' voiceNames intact.
    let rejectMergeOp = UUID()
    _ = try await store.mergeRecording(m2, secondID, people: split.people, operation: rejectMergeOp)
    try await store.finishSplit(rejectMergeOp, meetCommitted: false)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])
    #expect(try await store.review(secondKey).voiceNames == [1: "aglaya-id"])

    // Committed merge keeps voiceNames on m2 and erases secondID's rows.
    let mergeOp = UUID()
    _ = try await store.mergeRecording(m2, secondID, people: split.people, operation: mergeOp)
    try await store.finishSplit(mergeOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 4) Delete Meeting 1 so "aglaya-id" has ZERO rows in `people`, only a row in `voiceNames` for Meeting 2.
    try await store.deleteMeeting(m1)
    let peopleCount = try await store.disk.db.read {
        try Int.fetchOne($0, sql: "SELECT count(*) FROM people WHERE externalID='aglaya-id'")
    }
    #expect(peopleCount == 0)

    // Forgetting "aglaya-id" must STILL find Meeting 2 and erase its voiceNames.
    let affected = try await store.forget(externalID: "aglaya-id")
    #expect(affected == [m2])
    #expect(try await store.review(key2).voiceNames.isEmpty)
    try await store.close()
}

@Test func disabledVoiceNamingNeverComputesOrWritesVoiceNames() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let embed = makeBasisEmbedder(calls: calls)

    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: false)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")
    #expect(calls.withLock { $0 } == 0)

    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Новая")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: false)
    #expect(calls.withLock { $0 } == 0)
    #expect(try await store.review(key2).voiceNames.isEmpty)
    try await store.close()
}

/// Stand-in embedder where level 0 = Anna, level 1 = Anna-like stranger (cosine 0.78 >= 0.65 with Anna),
/// level 2 = Boris (orthogonal), level 3 = Clara (orthogonal), with a recognizable marker component.
private func makeNotAnnaEmbedder(
    calls: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0),
    onCall: (@Sendable () -> Void)? = nil
) -> @Sendable ([Int16]) throws -> [Float]? {
    let vectors: [[Float]] = [
        VoiceMatching.normalized([1.0, 0.0, 0.0, 0.0, 0.3141592])!,
        VoiceMatching.normalized([0.78, 0.625, 0.0, 0.0, 0.3141592])!,
        VoiceMatching.normalized([0.0, 0.0, 1.0, 0.0, 0.3141592])!,
        VoiceMatching.normalized([0.0, 0.0, 0.0, 1.0, 0.3141592])!,
    ]
    return { samples in
        calls.withLock { $0 += 1 }
        onCall?()
        guard !samples.isEmpty else { return nil }
        let mean = samples.reduce(0) { $0 + abs(Int($1)) } / samples.count
        let index = voiceLevels.indices.min { abs(Int(voiceLevels[$0]) - mean) < abs(Int(voiceLevels[$1]) - mean) }!
        return vectors[index]
    }
}

private func notAnnaMarkerBytes() -> Data {
    let vec = VoiceMatching.normalized([0.78, 0.625, 0.0, 0.0, 0.3141592])!
    var bits = vec[1].bitPattern.littleEndian
    return withUnsafeBytes(of: &bits) { Data($0) }
}

private func assertNoBytes(_ needle: Data, in root: URL) throws {
    let fm = FileManager.default
    let items = try #require(fm.enumerator(at: root, includingPropertiesForKeys: nil))
    for case let url as URL in items where url.pathExtension == "sqlite" || url.path.hasSuffix("-wal") || url.path.hasSuffix("-shm") {
        let data = try Data(contentsOf: url)
        #expect(data.range(of: needle) == nil, "Found unexpected bytes in \(url.lastPathComponent)")
    }
}

@Test func notAnnaHidesVoiceNameNeverTeachesMemorySuppressesRepeatAndKeepsRealPerson() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    // Meeting 1: Real Anna (level 0) is signed by the owner.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Анна говорит")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    // Meeting 2: Anna-like stranger (level 1, cosine ~0.80 with Anna) is initially auto-named Anna.
    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Похожий незнакомец")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])
    let memoryBefore = try await store.voiceMemory()

    // Owner presses "Not Anna": voice returns to unnamed, no person is created, undo becomes available.
    try await store.rejectVoiceName("aglaya-id", for: 1, in: key2)
    let afterReject = try await store.review(key2)
    #expect(afterReject.voiceNames.isEmpty)
    #expect(afterReject.groupNames.isEmpty)
    #expect(afterReject.meeting.people.isEmpty)
    #expect(afterReject.canUndo == true)

    // Same background pass computes the rejected voice's fingerprint; Anna's memory is untouched.
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: embed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().count == 2)
    #expect(try await store.voiceMemory() == memoryBefore)
    #expect(try await store.voiceRejections()["aglaya-id"]?.count == 1)

    // Restart preserves the rejection and its fingerprint.
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    #expect(try await reopened.review(key2).voiceNames.isEmpty)
    #expect(try await reopened.review(key2).canUndo == true)
    #expect(try await reopened.voiceRejections()["aglaya-id"]?.count == 1)

    // Meeting 3: Same Anna-like stranger is NOT named Anna.
    let m3Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Снова незнакомец")]
    let m3 = try await writeClosedMeeting(reopened, segments: m3Segs, durationUS: 20 * sec)
    let key3 = try await processMeeting(reopened, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await reopened.review(key3).voiceNames.isEmpty)

    // Meeting 4: Real Anna IS still recognized.
    let m4Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Настоящая Анна")]
    let m4 = try await writeClosedMeeting(reopened, segments: m4Segs, durationUS: 20 * sec)
    let key4 = try await processMeeting(reopened, meeting: m4, segments: m4Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await reopened.review(key4).voiceNames == [1: "aglaya-id"])

    // If owner later signs that rejected voice to Anna herself, the rejection is cleared.
    try await reopened.assign(.new("Аглая"), to: .group(1), in: key2, externalID: "aglaya-id")
    #expect(try await reopened.voiceRejections().isEmpty)
    try await reopened.close()
}

@Test func undoReversesAssignRejectAssignInReverseOrderAndErasesRejectedFingerprint() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    // Meeting 1 teaches Anna (level 0).
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    // Meeting 2: Voice 1 = Anna-like stranger (auto-named Anna), Voice 2 = Boris, Voice 3 = Clara.
    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Голос один"),
        Segment(voice: 2, startUS: 21 * sec, endUS: 41 * sec, level: voiceLevels[2], text: "Голос два"),
        Segment(voice: 3, startUS: 42 * sec, endUS: 62 * sec, level: voiceLevels[3], text: "Голос три"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 63 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 63 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 1) Sign Voice 2 to Boris.
    try await store.assign(.new("Борис"), to: .group(2), in: key2, externalID: "boris-id")
    // 2) Reject Voice 1 as "Not Anna" and compute its fingerprint.
    try await store.rejectVoiceName("aglaya-id", for: 1, in: key2)
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: embed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().contains { $0.run == key2.runID && $0.voice == 1 })
    // 3) Sign Voice 3 to Clara.
    try await store.assign(.new("Клара"), to: .group(3), in: key2, externalID: "clara-id")

    // Undo #1 removes Clara on Voice 3; rejection on Voice 1 and Boris on Voice 2 remain.
    try await store.undoAssignment(in: key2)
    let afterUndo1 = try await store.review(key2)
    #expect(afterUndo1.groupNames[3] == nil)
    #expect(afterUndo1.voiceNames[1] == nil)
    #expect(afterUndo1.groupNames[2]?.externalID == "boris-id")
    #expect(afterUndo1.canUndo == true)

    // Undo #2 removes the rejection on Voice 1 AND erases the unknown voice's fingerprint immediately.
    try await store.undoAssignment(in: key2)
    let afterUndo2 = try await store.review(key2)
    #expect(afterUndo2.voiceNames[1] == "aglaya-id")
    #expect(afterUndo2.groupNames[2]?.externalID == "boris-id")
    #expect(afterUndo2.canUndo == true)
    #expect(try await !store.storedVoiceFingerprints().contains { $0.run == key2.runID && $0.voice == 1 })
    try assertNoBytes(notAnnaMarkerBytes(), in: f.root)

    // Undo #3 removes Boris on Voice 2; undo stack is now empty.
    try await store.undoAssignment(in: key2)
    let afterUndo3 = try await store.review(key2)
    #expect(afterUndo3.groupNames.isEmpty)
    #expect(afterUndo3.voiceNames[1] == "aglaya-id")
    #expect(afterUndo3.canUndo == false)
    try await store.close()
}

@Test func rejectionSurvivesReprocessingSplitMergeTrimAndUndo() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 15 * sec, level: voiceLevels[1], text: "Часть раз"),
        Segment(voice: 2, startUS: 17 * sec, endUS: 32 * sec, level: voiceLevels[2], text: "Другой"),
        Segment(voice: 1, startUS: 34 * sec, endUS: 49 * sec, level: voiceLevels[1], text: "Часть два"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 50 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 50 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])
    try await store.assign(.new("Борис"), to: .group(2), in: key2, externalID: "boris-id")
    try await store.rejectVoiceName("aglaya-id", for: 1, in: key2)
    #expect(try await store.review(key2).voiceNames.isEmpty)

    // 1) Trim after + rejected trim + committed trim + restore preserve rejection.
    let rejectTrimOp = UUID()
    _ = try await store.trimRecording(m2, .after, at: 33 * sec, operation: rejectTrimOp)
    try await store.finishSplit(rejectTrimOp, meetCommitted: false)
    #expect(try await store.review(key2).voiceNames.isEmpty)

    let trimOp = UUID()
    let trimmed = try await store.trimRecording(m2, .after, at: 33 * sec, operation: trimOp)
    try await store.finishSplit(trimOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames.isEmpty)

    let restoreOp = UUID()
    _ = try await store.restorePiece(trimmed.meetingID, to: m2, operation: restoreOp)
    try await store.finishSplit(restoreOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames.isEmpty)

    // 2) Split copies rejection to both halves; rejected merge and committed merge preserve it.
    let splitOp = UUID(), secondID = UUID()
    let split = try await store.splitRecording(m2, at: 25 * sec, into: secondID, operation: splitOp)
    try await store.finishSplit(splitOp, meetCommitted: true)
    let secondKey = try await store.analysisRun(for: secondID).key
    #expect(try await store.review(key2).voiceNames.isEmpty)
    #expect(try await store.review(secondKey).voiceNames.isEmpty)
    #expect(try await store.review(secondKey).canUndo == true)

    let rejectMergeOp = UUID()
    _ = try await store.mergeRecording(m2, secondID, people: split.people, operation: rejectMergeOp)
    try await store.finishSplit(rejectMergeOp, meetCommitted: false)
    #expect(try await store.review(key2).voiceNames.isEmpty)
    #expect(try await store.review(secondKey).voiceNames.isEmpty)

    let mergeOp = UUID()
    _ = try await store.mergeRecording(m2, secondID, people: split.people, operation: mergeOp)
    try await store.finishSplit(mergeOp, meetCommitted: true)
    #expect(try await store.review(key2).voiceNames.isEmpty)

    // 3) Reprocessing transfers the rejection to the new published run.
    let trial = try await store.createTrial(for: m2, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in m2Segs.map { Activity(group: $0.voice, span: Span($0.startUS, $0.endUS)!) } },
        embedVoice: embed,
        voiceNamingEnabled: true
    )
    try await trialQueue.processTrial(trial)
    try await store.publishTrial(trial)
    let afterTrial = try await store.review(trial)
    #expect(afterTrial.voiceNames[1] == nil)
    #expect(afterTrial.groupNames[2]?.externalID == "boris-id")
    #expect(afterTrial.canUndo == false)
    try await trialQueue.syncVoiceFingerprints()
    #expect(try await store.voiceRejections()["aglaya-id"]?.count == 1)
    try await store.close()
}

@Test func deletingMeetingOrPersonErasesRejectionAndFingerprintFromCatalogAndBackups() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    // Meeting 1 teaches Anna; Meeting 2 & 3 have Anna-like stranger rejected with "Not Anna".
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Встреча два")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.rejectVoiceName("aglaya-id", for: 1, in: key2)

    let m3Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Встреча три")]
    let m3 = try await writeClosedMeeting(store, segments: m3Segs, durationUS: 20 * sec)
    let key3 = try await processMeeting(store, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    // m3 was unnamed because of m2's rejection; test deleting m2 removes m2's rejection and fingerprint from DB + backup.
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: embed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().contains { $0.run == key2.runID })

    try store.disk.backupBeforeMigration(step: 100)
    let backupsDir = f.root.appending(path: "Backups")
    let backup25 = try #require(
        try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("before-100-") }
    )
    // Backup already strips voiceFingerprints, and holds voiceRejections before deletion.
    let backupDB = try DatabaseQueue(path: backup25.path)
    #expect(try await backupDB.read { try !$0.tableExists("voiceFingerprints") })
    #expect(try await backupDB.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceRejections") } == 1)
    try backupDB.close()

    // Case A: Delete Meeting 1 so Anna has ZERO rows in `people` (only voiceNames + voiceRejections on m2).
    // Then forget Anna: live DB AND backup copy must have 0 rows in voiceRejections/voiceNames and 0 fingerprint bytes!
    try await store.deleteMeeting(m1)
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM people WHERE externalID='aglaya-id'") } == 0)
    let affected = try await store.forget(externalID: "aglaya-id")
    #expect(affected == [m2])
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceRejections") } == 0)
    #expect(try await store.storedVoiceFingerprints().isEmpty)
    try assertNoBytes(notAnnaMarkerBytes(), in: f.root)
    let backupAfterForget = try DatabaseQueue(path: backup25.path)
    #expect(try await backupAfterForget.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceRejections") } == 0)
    #expect(try await backupAfterForget.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceNames") } == 0)
    try backupAfterForget.close()

    // Case B: Teach Anna again on m3, get auto-named + rejected on m4, take backup, delete m4 -> gone everywhere.
    try await store.assign(.new("Аглая"), to: .group(1), in: key3, externalID: "aglaya-2")
    let m4Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Встреча четыре")]
    let m4 = try await writeClosedMeeting(store, segments: m4Segs, durationUS: 20 * sec)
    let key4 = try await processMeeting(store, meeting: m4, segments: m4Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key4).voiceNames == [1: "aglaya-2"])
    try await store.rejectVoiceName("aglaya-2", for: 1, in: key4)
    try await syncQueue.syncVoiceFingerprints()
    try store.disk.backupBeforeMigration(step: 101)
    let backup26 = try #require(
        try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("before-101-") }
    )
    try await store.deleteMeeting(m4)
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceRejections") } == 0)
    #expect(try await !store.storedVoiceFingerprints().contains { $0.run == key4.runID })
    let backupAfterDelete = try DatabaseQueue(path: backup26.path)
    #expect(try await backupAfterDelete.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voiceRejections") } == 0)
    try backupAfterDelete.close()
    try await store.close()
}

@Test func personDeletedDuringVoiceNamingDoesNotReappearInCompletedTranscript() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let baseEmbed = makeBasisEmbedder()

    // Meeting 1 teaches Anna and syncs her fingerprint into memory before Meeting 2 starts.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: baseEmbed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: baseEmbed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()

    // Meeting 2: While computeVoiceNames embeds Voice 1 (AFTER voiceMemory() already returned aglaya-id),
    // delete Anna in the catalog before `.turns` commits.
    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "После удаления")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)
    let deletedOnce = OSAllocatedUnfairLock(initialState: false)
    let racingEmbed: @Sendable ([Int16]) throws -> [Float]? = { samples in
        let result = try baseEmbed(samples)
        let shouldDelete = deletedOnce.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
        }
        if shouldDelete {
            // Synchronously forget Anna while computeVoiceNames holds her memory vector in RAM.
            // Run forget on a dedicated executor so it does not wait on the cooperative thread held here.
            let done = DispatchSemaphore(value: 0)
            let executor = TestBlockingExecutor("voice-naming-forget")
            Task.detached(executorPreference: executor) {
                _ = try? await store.forget(externalID: "aglaya-id")
                done.signal()
            }
            done.wait()
        }
        return result
    }
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: racingEmbed, voiceNamingEnabled: true)
    #expect(try await store.analysisRun(key2).status == .complete)
    #expect(try await store.review(key2).voiceNames.isEmpty)
    try await store.close()
}

@Test func newSignatureIsIncludedInVoiceNamingEvenWhileAnotherRecordingIsActive() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeBasisEmbedder()

    // Meeting 1 signed to Anna, with NO stored fingerprint yet.
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Meeting 2 is closed and ready to process.
    let m2Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Во время записи")]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 20 * sec)

    // Start another live recording!
    let activeRecording = try await store.createRecording()

    // Background pass STILL yields to the active recording.
    let bgQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                  embedVoice: embed, voiceNamingEnabled: true)
    try await bgQueue.syncVoiceFingerprints()
    #expect(try await store.storedVoiceFingerprints().isEmpty)

    // Inline voice naming before `.turns` DOES compute missing fingerprints even during the active recording!
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.storedVoiceFingerprints().count == 1)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    _ = try await activeRecording.waitForClose(endUS: 100_000)
    try await store.close()
}

@Test func manualSignShadowsRejectionAndThreeUndosRestoreEachStep() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Голос один"),
        Segment(voice: 2, startUS: 21 * sec, endUS: 41 * sec, level: voiceLevels[2], text: "Голос два"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 42 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 42 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // 1) Sign Voice 2 to Boris.
    try await store.assign(.new("Борис"), to: .group(2), in: key2, externalID: "boris-id")
    // 2) Reject Voice 1 as "Not Anna" and compute fingerprints.
    try await store.rejectVoiceName("aglaya-id", for: 1, in: key2)
    let syncQueue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] },
                                    embedVoice: embed, voiceNamingEnabled: true)
    try await syncQueue.syncVoiceFingerprints()
    #expect(try await store.voiceRejections()["aglaya-id"]?.count == 1)
    // 3) Manually sign Voice 1 to Anna: shadows the rejection while active.
    try await store.assign(.new("Аглая"), to: .group(1), in: key2, externalID: "aglaya-id")
    let whileSigned = try await store.review(key2)
    #expect(whileSigned.groupNames[1]?.externalID == "aglaya-id")
    #expect(try await store.voiceRejections().isEmpty)

    // While the manual Anna signature is active, the shadowed rejection must not suppress recognizing Anna.
    let m3Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Пока подпись действует")]
    let m3 = try await writeClosedMeeting(store, segments: m3Segs, durationUS: 20 * sec)
    let key3 = try await processMeeting(store, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key3).voiceNames == [1: "aglaya-id"])

    // Undo #1 removes Anna's manual signature -> "Not Anna" is active again ("Speaker 1").
    try await store.undoAssignment(in: key2)
    let afterUndo1 = try await store.review(key2)
    #expect(afterUndo1.groupNames[1] == nil)
    #expect(afterUndo1.voiceNames[1] == nil)
    #expect(afterUndo1.groupNames[2]?.externalID == "boris-id")
    #expect(afterUndo1.canUndo == true)
    #expect(try await store.voiceRejections()["aglaya-id"]?.count == 1)

    // With the rejection active again, a new meeting with the same voice is not auto-named Anna.
    let m4Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "После отмены подписи")]
    let m4 = try await writeClosedMeeting(store, segments: m4Segs, durationUS: 20 * sec)
    let key4 = try await processMeeting(store, meeting: m4, segments: m4Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key4).voiceNames.isEmpty)

    // Undo #2 removes "Not Anna" -> Voice 1 returns to program-suggested Anna and its fingerprint is erased.
    try await store.undoAssignment(in: key2)
    let afterUndo2 = try await store.review(key2)
    #expect(afterUndo2.groupNames[1] == nil)
    #expect(afterUndo2.voiceNames[1] == "aglaya-id")
    #expect(afterUndo2.groupNames[2]?.externalID == "boris-id")
    #expect(afterUndo2.canUndo == true)
    #expect(try await store.voiceRejections().isEmpty)
    #expect(try await !store.storedVoiceFingerprints().contains { $0.run == key2.runID && $0.voice == 1 })
    try assertNoBytes(notAnnaMarkerBytes(), in: f.root)

    // Undo #3 removes Boris on Voice 2 -> undo stack is empty and Voice 2's fingerprint is erased.
    try await store.undoAssignment(in: key2)
    let afterUndo3 = try await store.review(key2)
    #expect(afterUndo3.groupNames.isEmpty)
    #expect(afterUndo3.voiceNames[1] == "aglaya-id")
    #expect(afterUndo3.canUndo == false)
    #expect(try await !store.storedVoiceFingerprints().contains { $0.run == key2.runID && $0.voice == 2 })
    try await store.close()
}

@Test func undoSplitPreservesRejectionAndAssignmentOrderFromSecondPart() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 15 * sec, level: voiceLevels[1], text: "Первая"),
        Segment(voice: 1, startUS: 26 * sec, endUS: 41 * sec, level: voiceLevels[1], text: "Вторая"),
        Segment(voice: 2, startUS: 43 * sec, endUS: 58 * sec, level: voiceLevels[2], text: "Третья"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 60 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 60 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [1: "aglaya-id"])

    // Split into first (0..25s) and second (25..60s).
    let splitOp = UUID(), secondID = UUID()
    let split = try await store.splitRecording(m2, at: 25 * sec, into: secondID, operation: splitOp)
    try await store.finishSplit(splitOp, meetCommitted: true)
    let secondKey = try await store.analysisRun(for: secondID).key

    // In the second part: 1) reject Voice 1, 2) sign Voice 2 to Boris, 3) sign Voice 1 to Anna, 4) line-sign Clara.
    try await store.rejectVoiceName("aglaya-id", for: 1, in: secondKey)
    try await store.assign(.new("Борис"), to: .group(2), in: secondKey, externalID: "boris-id")
    try await store.assign(.new("Аглая"), to: .group(1), in: secondKey, externalID: "aglaya-id")
    try await store.assign(.new("Клара"), to: .turn("remote-0"), in: secondKey, externalID: "clara-id")

    // Undo split (merge second back into first).
    let mergeOp = UUID()
    _ = try await store.mergeRecording(m2, secondID, people: split.people, operation: mergeOp)
    try await store.finishSplit(mergeOp, meetCommitted: true)

    let merged = try await store.review(key2)
    #expect(merged.groupNames[1]?.externalID == "aglaya-id")
    #expect(merged.groupNames[2]?.externalID == "boris-id")
    #expect(merged.authors["remote-1"]?.externalID == "clara-id")
    #expect(try await store.voiceRejections().isEmpty)

    // Undo #1 removes the line signature (Clara).
    try await store.undoAssignment(in: key2)
    let afterUndo1 = try await store.review(key2)
    #expect(afterUndo1.authors.isEmpty)
    #expect(afterUndo1.groupNames[1]?.externalID == "aglaya-id")
    #expect(afterUndo1.groupNames[2]?.externalID == "boris-id")

    // Undo #2 removes Anna on Voice 1 -> Voice 1 falls back to active rejection ("Speaker 1").
    try await store.undoAssignment(in: key2)
    let afterUndo2 = try await store.review(key2)
    #expect(afterUndo2.groupNames[1] == nil)
    #expect(afterUndo2.voiceNames[1] == nil)
    #expect(afterUndo2.groupNames[2]?.externalID == "boris-id")

    // Undo #3 removes Boris on Voice 2 -> rejection on Voice 1 still active.
    try await store.undoAssignment(in: key2)
    let afterUndo3 = try await store.review(key2)
    #expect(afterUndo3.groupNames.isEmpty)
    #expect(afterUndo3.voiceNames[1] == nil)
    #expect(afterUndo3.canUndo == true)

    // Undo #4 removes "Not Anna" on Voice 1 -> program-suggested Anna returns, undo stack empty.
    try await store.undoAssignment(in: key2)
    let afterUndo4 = try await store.review(key2)
    #expect(afterUndo4.groupNames.isEmpty)
    #expect(afterUndo4.voiceNames[1] == "aglaya-id")
    #expect(afterUndo4.canUndo == false)
    try await store.close()
}

@Test(arguments: [false, true])
func rejectionForVoiceOnlyInTrimmedPieceSurvivesReprocessingAndRestore(reusesCutVoiceNumber: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let embed = makeNotAnnaEmbedder()

    // Meeting 1 teaches real Anna (level 0).
    let m1Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Обучение")]
    let m1 = try await writeClosedMeeting(store, segments: m1Segs, durationUS: 20 * sec)
    let key1 = try await processMeeting(store, meeting: m1, segments: m1Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    try await store.assign(.new("Аглая"), to: .group(1), in: key1, externalID: "aglaya-id")

    // Meeting 2: Voice 1 (Boris, level 2) speaks in first half; Voice 2 (Anna-like stranger, level 1) speaks ONLY at the end.
    let m2Segs = [
        Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[2], text: "Начало"),
        Segment(voice: 2, startUS: 22 * sec, endUS: 42 * sec, level: voiceLevels[1], text: "Конец"),
    ]
    let m2 = try await writeClosedMeeting(store, segments: m2Segs, durationUS: 43 * sec)
    let key2 = try await processMeeting(store, meeting: m2, segments: m2Segs, durationUS: 43 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key2).voiceNames == [2: "aglaya-id"])
    try await store.rejectVoiceName("aglaya-id", for: 2, in: key2)

    // Trim the end so Voice 2 exists only inside the cut piece.
    let trimOp = UUID()
    let trimmed = try await store.trimRecording(m2, .after, at: 21 * sec, operation: trimOp)
    try await store.finishSplit(trimOp, meetCommitted: true)

    // Reprocess the trimmed meeting (either keeping active speaker 1 or reusing speaker 2).
    let trial = try await store.createTrial(for: m2, mode: .offline)
    let activeSpeaker = reusesCutVoiceNumber ? 2 : 1
    let trialQueue = ProcessingQueue(
        store: store,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in [Activity(group: activeSpeaker, span: Span(0, 20 * sec)!)] },
        embedVoice: embed,
        voiceNamingEnabled: true
    )
    try await trialQueue.processTrial(trial)
    try await store.publishTrial(trial)

    // Before restore, the cut voice has no active audio so no rejection fingerprint is emitted for the active speaker.
    try await trialQueue.syncVoiceFingerprints()
    #expect(try await store.voiceRejections().isEmpty)

    // Restore the trimmed piece: the rejection on the restored voice must still be in effect.
    let restoreOp = UUID()
    _ = try await store.restorePiece(trimmed.meetingID, to: m2, operation: restoreOp)
    try await store.finishSplit(restoreOp, meetCommitted: true)

    try await trialQueue.syncVoiceFingerprints()
    #expect(try await store.review(trial).voiceNames.isEmpty)
    #expect(try await store.voiceRejections()["aglaya-id"]?.count == 1)

    // Meeting 3 with the same Anna-like stranger must NOT be auto-named Anna.
    let m3Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[1], text: "Снова незнакомец")]
    let m3 = try await writeClosedMeeting(store, segments: m3Segs, durationUS: 20 * sec)
    let key3 = try await processMeeting(store, meeting: m3, segments: m3Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key3).voiceNames.isEmpty)

    // Meeting 4 with real Anna is still recognized.
    let m4Segs = [Segment(voice: 1, startUS: 0, endUS: 20 * sec, level: voiceLevels[0], text: "Настоящая Анна")]
    let m4 = try await writeClosedMeeting(store, segments: m4Segs, durationUS: 20 * sec)
    let key4 = try await processMeeting(store, meeting: m4, segments: m4Segs, durationUS: 20 * sec,
                                        embed: embed, voiceNamingEnabled: true)
    #expect(try await store.review(key4).voiceNames == [1: "aglaya-id"])
    try await store.close()
}
