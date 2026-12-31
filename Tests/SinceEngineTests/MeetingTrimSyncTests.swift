import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private let trimSec: Int64 = 1_000_000

/// Generates 24 kHz sine PCM at `frequency` Hz with clear amplitude so AAC round-trip energy is unambiguous.
private func toneSamples(frames: Int, frequency: Double, amplitude: Double = 10_000) -> [Int16] {
    (0..<frames).map { i in
        let value = sin(2.0 * Double.pi * frequency * Double(i) / Double(PCMClock.rate)) * amplitude
        return Int16(max(-32_767, min(32_767, Int(value.rounded()))))
    }
}

/// Computes normalized RMS of `samples` for verifying playable non-silent audio regions.
private func rms(_ samples: [Int16]) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return sqrt(sum / Double(samples.count))
}

/// Records a 3-part (3-second) synthetic meeting with distinct tones per second and 6 words (2 per second),
/// packs it to AAC `.m4a`, and deletes all WAV files so it represents a downloaded received meeting.
private func makePackedOnlyMeeting(
    _ store: MeetingStore,
    meetingID: UUID = UUID(),
    deleteWAVs: Bool = true
) async throws -> (key: ReviewKey, partSHA256ByNumber: [Channel: [Int: String]]) {
    let partFrames = PCMClock.rate // 1 second per part, 3 parts total = 3 seconds
    let writer = try await store.createRecording(id: meetingID)
    let micFreqs = [220.0, 440.0, 660.0]
    let remoteFreqs = [330.0, 550.0, 770.0]
    for index in 0..<3 {
        let startUS = Int64(index) * trimSec
        _ = try await writer.accept(toneSamples(frames: partFrames, frequency: micFreqs[index]), channel: .mic, startUS: startUS)
        _ = try await writer.accept(toneSamples(frames: partFrames, frequency: remoteFreqs[index]), channel: .remote, startUS: startUS)
    }
    _ = try await writer.close(endUS: 3 * trimSec)

    let micWords = [
        TimedWord(text: "альфа", span: Span(100_000, 400_000)!),
        TimedWord(text: "бета", span: Span(1_100_000, 1_400_000)!),
        TimedWord(text: "гамма", span: Span(2_100_000, 2_400_000)!),
    ]
    let remoteWords = [
        TimedWord(text: "дельта", span: Span(500_000, 620_000)!),
        TimedWord(text: "пункт", span: Span(630_000, 750_000)!),
        TimedWord(text: "один", span: Span(760_000, 920_000)!),
        TimedWord(text: "эпсилон", span: Span(1_500_000, 1_620_000)!),
        TimedWord(text: "пункт", span: Span(1_630_000, 1_750_000)!),
        TimedWord(text: "два", span: Span(1_760_000, 1_920_000)!),
        TimedWord(text: "дзета", span: Span(2_500_000, 2_620_000)!),
        TimedWord(text: "пункт", span: Span(2_630_000, 2_750_000)!),
        TimedWord(text: "три", span: Span(2_760_000, 2_920_000)!),
    ]
    let activities = [
        Activity(group: 1, span: Span(500_000, 950_000)!),
        Activity(group: 2, span: Span(1_500_000, 1_950_000)!),
        Activity(group: 1, span: Span(2_500_000, 2_950_000)!),
    ]
    let queue = ProcessingQueue(
        store: store,
        transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
        diarize: { _, _, _ in activities }
    )
    try await queue.process(meeting: meetingID)
    let key = try await store.analysisRun(for: meetingID).key

    let rec = try await store.recording(meetingID)
    var shaMap: [Channel: [Int: String]] = [:]
    for track in rec.tracks {
        shaMap[track.channel] = Dictionary(uniqueKeysWithValues: track.parts.map { ($0.number, $0.sha256) })
    }

    _ = try await store.packMeeting(meetingID)
    if deleteWAVs {
        let fm = FileManager.default
        for ch in [Channel.mic, .remote] {
            let dir = store.disk.folder(meetingID, ch)
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
        }
    }
    return (key, shaMap)
}

/// Renders PCM samples for `channel` over `range` via `MeetingStore.render` (which reads packed `.m4a` when WAVs are absent).
private func readRenderedSamples(_ store: MeetingStore, meetingID: UUID, channel: Channel, range: Span) async throws -> [Int16] {
    let collected = OSAllocatedUnfairLock(initialState: [Int16]())
    try await store.render(meetingID, channel: channel, range: range) { chunk in
        collected.withLock { $0.append(contentsOf: chunk) }
    }
    return collected.withLock { $0 }
}

@Suite struct MeetingTrimSyncTests {
    @Test func packedOnlyTrimBeforeAfterRestoreAndExpiryPreserveUntouchedPartsAndAudio() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await store.close() } }

        let (key, originalSHAs) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Downloaded packed-only recording reports `audioOnDisk == true` with zero WAVs.
        #expect(try await store.hasLocalPartFiles(id) == false)
        let sourceInfo = try await store.recordingEditSource(id)
        #expect(sourceInfo.ready == true)
        #expect(sourceInfo.audioOnDisk == true)
        #expect(sourceInfo.durationUS == 3 * trimSec)

        // Trim `.before` at 1.5s (inside part 1): part 2 (original number 2 -> new number 1) is untouched!
        let op1 = UUID()
        let pending1 = try await store.trimRecording(id, .before, at: 1_500_000, operation: op1, now: now, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(op1, meetCommitted: true)

        let afterTrim1 = try await store.recording(id)
        #expect(afterTrim1.durationUS == 1_500_000)
        for ch in [Channel.mic, .remote] {
            let track = try #require(afterTrim1.tracks.first { $0.channel == ch })
            #expect(track.parts.count == 2)
            // Untouched trailing part preserves its original canonical WAV SHA-256 without ever creating WAVs (U16).
            #expect(track.parts[1].sha256 == originalSHAs[ch]?[2])
            let packed = try #require(try await store.packedAudio(for: id, channel: ch))
            #expect(packed.state == .ready)
            #expect(packed.verifiedAt == nil)
            #expect(packed.frames == Int64(PCMClock.rate) * 3 / 2)
            let samples = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 1_500_000)!)
            #expect(samples.count == Int(packed.frames))
            #expect(rms(samples) > 3_000)
        }
        #expect(try await store.hasLocalPartFiles(id) == false)
        let wordsAfter1 = try await store.transcript(key).map(\.text).joined(separator: " ")
        #expect(!wordsAfter1.contains("альфа") && !wordsAfter1.contains("дельта"))
        #expect(wordsAfter1.contains("эпсилон") && wordsAfter1.contains("гамма") && wordsAfter1.contains("дзета"))

        // Cut piece holds its own packed `.m4a` and `cut_packedAudio` rows for 30 days.
        for ch in [Channel.mic, .remote] {
            let cutFile = store.disk.pieceFolder(id, pending1.meetingID).appending(path: "\(ch.rawValue).m4a")
            #expect(FileManager.default.fileExists(atPath: cutFile.path))
        }

        // Trim `.after` at 1.0s (leaving 0..1.0s = original 1.5s..2.5s).
        let op2 = UUID()
        let pending2 = try await store.trimRecording(id, .after, at: 1_000_000, operation: op2, now: now.addingTimeInterval(60), editedAt: 2000, writer: "mac-b")
        try await store.finishSplit(op2, meetCommitted: true)
        #expect(try await store.recording(id).durationUS == 1_000_000)
        let wordsAfter2 = try await store.transcript(key).map(\.text).joined(separator: " ")
        #expect(wordsAfter2.contains("эпсилон") && wordsAfter2.contains("гамма") && !wordsAfter2.contains("дзета"))

        // Restore the first cut piece (0..1.5s): audio and words return seamlessly without WAVs.
        let op3 = UUID()
        _ = try await store.restorePiece(pending1.meetingID, to: id, operation: op3, editedAt: 3000, writer: "mac-b")
        try await store.finishSplit(op3, meetCommitted: true)
        #expect(try await store.recording(id).durationUS == 2_500_000)
        let wordsAfter3 = try await store.transcript(key).map(\.text).joined(separator: " ")
        #expect(wordsAfter3.contains("альфа") && wordsAfter3.contains("дельта") && wordsAfter3.contains("бета")
                && wordsAfter3.contains("эпсилон") && wordsAfter3.contains("гамма") && !wordsAfter3.contains("дзета"))
        for ch in [Channel.mic, .remote] {
            let samples = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 2_500_000)!)
            #expect(rms(samples) > 3_000)
        }

        // Expire the remaining cut piece after 30 days: cut folder and `cut_packedAudio` disappear, meeting stays intact.
        try await store.expireCutPieces(now: now.addingTimeInterval(31 * 86_400))
        #expect(!FileManager.default.fileExists(atPath: store.disk.pieceFolder(id, pending2.meetingID).path))
        let cutPackedCount = try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM cut_packedAudio") }
        #expect(cutPackedCount == 0)
        for ch in [Channel.mic, .remote] {
            let packed = try #require(try await store.packedAudio(for: id, channel: ch))
            #expect(FileManager.default.fileExists(atPath: packed.file.path))
        }
    }

    @Test func packedOnlySplitAndUndoMergePreserveAudioWordsAndUntouchedParts() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await store.close() } }

        let (key, originalSHAs) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let splitOp = UUID()
        let secondTarget = UUID()
        let pending = try await store.splitRecording(id, at: 1_500_000, into: secondTarget, operation: splitOp, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(splitOp, meetCommitted: true)
        let secondID = pending.meetingID

        #expect(try await store.isSplitChild(id) == false)
        #expect(try await store.isSplitChild(secondID) == true)
        #expect(try await store.recording(id).durationUS == 1_500_000)
        #expect(try await store.recording(secondID).durationUS == 1_500_000)
        let leftText = try await store.transcript(key).map(\.text).joined(separator: " ")
        #expect(leftText.contains("альфа") && leftText.contains("дельта") && leftText.contains("бета") && !leftText.contains("дзета"))
        let secondKey = try await store.analysisRun(for: secondID).key
        let rightText = try await store.transcript(secondKey).map(\.text).joined(separator: " ")
        #expect(rightText.contains("эпсилон") && rightText.contains("гамма") && rightText.contains("дзета") && !rightText.contains("альфа"))

        // Untouched part 0 on source and untouched part 2 on second retain exact original canonical SHA-256.
        for ch in [Channel.mic, .remote] {
            let leftTrack = try #require(try await store.recording(id).tracks.first { $0.channel == ch })
            let rightTrack = try #require(try await store.recording(secondID).tracks.first { $0.channel == ch })
            #expect(leftTrack.parts[0].sha256 == originalSHAs[ch]?[0])
            #expect(rightTrack.parts[1].sha256 == originalSHAs[ch]?[2])
            let leftSamples = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 1_500_000)!)
            let rightSamples = try await readRenderedSamples(store, meetingID: secondID, channel: ch, range: Span(0, 1_500_000)!)
            #expect(rms(leftSamples) > 3_000)
            #expect(rms(rightSamples) > 3_000)
        }

        // Undo split (`mergeRecording`) restores full 3s meeting with playable `.m4a` and removes second part.
        let mergeOp = UUID()
        _ = try await store.mergeRecording(id, secondID, people: pending.people, operation: mergeOp, now: now.addingTimeInterval(30), editedAt: 2000, writer: "mac-b")
        try await store.finishSplit(mergeOp, meetCommitted: true)

        #expect(try await store.closedMeetingIDs() == [id])
        #expect(try await store.recording(id).durationUS == 3 * trimSec)
        let mergedText = try await store.transcript(key).map(\.text).joined(separator: " ")
        #expect(mergedText.contains("альфа") && mergedText.contains("дельта") && mergedText.contains("бета")
                && mergedText.contains("эпсилон") && mergedText.contains("гамма") && mergedText.contains("дзета"))
        for ch in [Channel.mic, .remote] {
            let samples = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
            #expect(samples.count == 3 * PCMClock.rate)
            #expect(rms(samples) > 3_000)
        }
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged, .splitCleanup, .splitFileRemoved], [true, false])
    func packedOnlyTrimCrashAtEveryStepNeverCorruptsRecording(point: WritePoint, commit: Bool) async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let armed = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point && armed.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        let (key, _) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let op = UUID()

        armed.withLock { $0 = true }
        if point == .splitPrepared || point == .splitStaged {
            await #expect(throws: MeetingAudioError.unavailable) {
                _ = try await store.trimRecording(id, .before, at: 1_500_000, operation: op, now: now, editedAt: 1000, writer: "mac-b")
            }
        } else {
            _ = try await store.trimRecording(id, .before, at: 1_500_000, operation: op, now: now, editedAt: 1000, writer: "mac-b")
            if point == .splitFileRemoved && !commit {
                // Rollback deletes only staged files (via `.splitCleanup`) and never touches active source files.
                try await store.finishSplit(op, meetCommitted: commit)
            } else {
                await #expect(throws: MeetingAudioError.unavailable) {
                    try await store.finishSplit(op, meetCommitted: commit)
                }
            }
        }
        try await store.close()

        // Reopen cleanly: recovery finishes confirmed commit or restores original intact recording.
        let recovered = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await recovered.close() } }

        let expectedDuration: Int64 = (point == .splitCleanup || point == .splitFileRemoved) && commit ? 1_500_000 : 3 * trimSec
        #expect(try await recovered.recording(id).durationUS == expectedDuration)
        for ch in [Channel.mic, .remote] {
            let samples = try await readRenderedSamples(recovered, meetingID: id, channel: ch, range: Span(0, expectedDuration)!)
            #expect(samples.count == Int(expectedDuration * 3 / 125))
            #expect(rms(samples) > 3_000)
            let packed = try #require(try await recovered.packedAudio(for: id, channel: ch))
            #expect(FileManager.default.fileExists(atPath: packed.file.path))
        }
        // Zero lingering journal entries or stage directories after recovery.
        let remainingJournal = try await recovered.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM splitJournal") }
        #expect(remainingJournal == 0)
        #expect(!FileManager.default.fileExists(atPath: recovered.disk.staging(id, op).path))

        // If the interrupted trim rolled back, retrying succeeds cleanly.
        if expectedDuration == 3 * trimSec {
            let retryOp = UUID()
            _ = try await recovered.trimRecording(id, .before, at: 1_500_000, operation: retryOp, now: now, editedAt: 2000, writer: "mac-b")
            try await recovered.finishSplit(retryOp, meetCommitted: true)
            #expect(try await recovered.recording(id).durationUS == 1_500_000)
        }
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged, .splitCleanup, .splitFileRemoved], [true, false])
    func packedOnlySplitCrashAtEveryStepNeverCorruptsRecording(point: WritePoint, commit: Bool) async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let armed = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point && armed.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        let (key, _) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let op = UUID()
        let splitTarget = UUID()
        var targetID: UUID?

        armed.withLock { $0 = true }
        if point == .splitPrepared || point == .splitStaged {
            await #expect(throws: MeetingAudioError.unavailable) {
                _ = try await store.splitRecording(id, at: 1_500_000, into: splitTarget, operation: op, editedAt: 1000, writer: "mac-b")
            }
        } else {
            let pending = try await store.splitRecording(id, at: 1_500_000, into: splitTarget, operation: op, editedAt: 1000, writer: "mac-b")
            targetID = pending.meetingID
            if point == .splitFileRemoved && !commit {
                try await store.finishSplit(op, meetCommitted: commit)
            } else {
                await #expect(throws: MeetingAudioError.unavailable) {
                    try await store.finishSplit(op, meetCommitted: commit)
                }
            }
        }
        try await store.close()

        let recovered = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await recovered.close() } }

        let shouldBeSplit = (point == .splitCleanup || point == .splitFileRemoved) && commit
        if shouldBeSplit {
            let second = try #require(targetID)
            #expect(Set(try await recovered.closedMeetingIDs()) == Set([id, second]))
            #expect(try await recovered.recording(id).durationUS == 1_500_000)
            #expect(try await recovered.recording(second).durationUS == 1_500_000)
            for meeting in [id, second] {
                for ch in [Channel.mic, .remote] {
                    let samples = try await readRenderedSamples(recovered, meetingID: meeting, channel: ch, range: Span(0, 1_500_000)!)
                    #expect(rms(samples) > 3_000)
                }
            }
        } else {
            #expect(try await recovered.closedMeetingIDs() == [id])
            #expect(try await recovered.recording(id).durationUS == 3 * trimSec)
            for ch in [Channel.mic, .remote] {
                let samples = try await readRenderedSamples(recovered, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
                #expect(rms(samples) > 3_000)
            }
        }
        #expect(try await recovered.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM splitJournal") } == 0)
        #expect(!FileManager.default.fileExists(atPath: recovered.disk.staging(id, op).path))
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged, .splitCleanup, .splitFileRemoved])
    func packedOnlyRestoreAndMergeCrashAtEveryStepNeverCorruptRecording(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let armed = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point && armed.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        let (key, _) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // First trim `.before` so we have a packed cut piece to restore.
        let trimOp = UUID()
        let trimPending = try await store.trimRecording(id, .before, at: 1_500_000, operation: trimOp, now: now, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(trimOp, meetCommitted: true)

        let restoreOp = UUID()
        armed.withLock { $0 = true }
        if point == .splitPrepared || point == .splitStaged {
            await #expect(throws: MeetingAudioError.unavailable) {
                _ = try await store.restorePiece(trimPending.meetingID, to: id, operation: restoreOp, editedAt: 2000, writer: "mac-b")
            }
        } else {
            _ = try await store.restorePiece(trimPending.meetingID, to: id, operation: restoreOp, editedAt: 2000, writer: "mac-b")
            await #expect(throws: MeetingAudioError.unavailable) {
                try await store.finishSplit(restoreOp, meetCommitted: true)
            }
        }
        try await store.close()

        let recovered = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await recovered.close() } }
        let expectedAfterRestore: Int64 = (point == .splitCleanup || point == .splitFileRemoved) ? 3 * trimSec : 1_500_000
        #expect(try await recovered.recording(id).durationUS == expectedAfterRestore)
        for ch in [Channel.mic, .remote] {
            let samples = try await readRenderedSamples(recovered, meetingID: id, channel: ch, range: Span(0, expectedAfterRestore)!)
            #expect(rms(samples) > 3_000)
        }
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged, .splitCleanup, .splitFileRemoved])
    func packedOnlyMergeCrashAtEveryStepNeverCorruptsRecording(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let armed = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point && armed.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        let (key, _) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let splitOp = UUID()
        let second = UUID()
        let splitPending = try await store.splitRecording(id, at: 1_500_000, into: second, operation: splitOp, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(splitOp, meetCommitted: true)

        let mergeOp = UUID()
        armed.withLock { $0 = true }
        if point == .splitPrepared || point == .splitStaged {
            await #expect(throws: MeetingAudioError.unavailable) {
                _ = try await store.mergeRecording(id, second, people: splitPending.people, operation: mergeOp, now: now, editedAt: 2000, writer: "mac-b")
            }
        } else {
            _ = try await store.mergeRecording(id, second, people: splitPending.people, operation: mergeOp, now: now, editedAt: 2000, writer: "mac-b")
            await #expect(throws: MeetingAudioError.unavailable) {
                try await store.finishSplit(mergeOp, meetCommitted: true)
            }
        }
        try await store.close()

        let recovered = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await recovered.close() } }
        let merged = (point == .splitCleanup || point == .splitFileRemoved)
        if merged {
            #expect(try await recovered.closedMeetingIDs() == [id])
            #expect(try await recovered.recording(id).durationUS == 3 * trimSec)
            for ch in [Channel.mic, .remote] {
                let samples = try await readRenderedSamples(recovered, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
                #expect(rms(samples) > 3_000)
            }
        } else {
            #expect(Set(try await recovered.closedMeetingIDs()) == Set([id, second]))
            for meeting in [id, second] {
                #expect(try await recovered.recording(meeting).durationUS == 1_500_000)
                for ch in [Channel.mic, .remote] {
                    let samples = try await readRenderedSamples(recovered, meetingID: meeting, channel: ch, range: Span(0, 1_500_000)!)
                    #expect(rms(samples) > 3_000)
                }
            }
        }
        #expect(try await recovered.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM splitJournal") } == 0)
    }

    @Test(arguments: [true, false])
    func concurrentDifferentTrimsConvergeIdenticallyAndCleanStaleWAVs(aFirst: Bool) async throws {
        let f1 = ReviewFixture(), f2 = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: f1.root)
            try? FileManager.default.removeItem(at: f2.root)
        }
        let sA = try await MeetingStore.open(in: f1.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: f2.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let mid = kA.meetingID
        let initialSnap = try await sA.exportSyncRecording(mid, writer: "mac-a")
        let initialImport = try await sB.importSyncRecordingWithOutcome(initialSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initialImport.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: mid, channel: ch))
            let tmp = f2.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(mid, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Offline divergence: Mac A trims `.before` 1.0s (editedAt = 1000); Mac B trims `.after` 2.0s (editedAt = 2000, WINS).
        let trimA = UUID()
        _ = try await sA.trimRecording(mid, .before, at: 1_000_000, operation: trimA, now: now, editedAt: 1000, writer: "mac-a")
        try await sA.finishSplit(trimA, meetCommitted: true)
        let trimB = UUID()
        _ = try await sB.trimRecording(mid, .after, at: 2_000_000, operation: trimB, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(trimB, meetCommitted: true)

        let snapA = try await sA.exportSyncRecording(mid, writer: "mac-a")
        let snapB = try await sB.exportSyncRecording(mid, writer: "mac-b")

        if aFirst {
            // B receives A (keeps B's winning timeline), then A receives B (replaces A's losing timeline).
            let onB = try await sB.importSyncRecordingWithOutcome(snapA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            #expect(onB.timelineOutcome == SyncRecordingTimelineOutcome.keptLocal)
            let onA = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            #expect(onA.timelineOutcome == SyncRecordingTimelineOutcome.replacedByIncoming(winningHistory: [trimB.uuidString]))
        } else {
            // A receives B first (replaces A's losing timeline), then B receives A's converged export (unchanged).
            let onA = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            #expect(onA.timelineOutcome == SyncRecordingTimelineOutcome.replacedByIncoming(winningHistory: [trimB.uuidString]))
            let convergedA = try await sA.exportSyncRecording(mid, writer: "mac-a")
            let onB = try await sB.importSyncRecordingWithOutcome(convergedA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            #expect(onB.timelineOutcome == SyncRecordingTimelineOutcome.unchanged)
        }

        // Both Macs converged to Mac B's winning `.after` 2.0s trim; Mac A's stale WAVs and cutPieces were cleared.
        #expect(try await sA.recording(mid).durationUS == 2_000_000)
        #expect(try await sB.recording(mid).durationUS == 2_000_000)
        let textA = try await sA.transcript(kA).map(\.text).joined(separator: " ")
        let kB = try await sB.analysisRun(for: mid).key
        let textB = try await sB.transcript(kB).map(\.text).joined(separator: " ")
        #expect(textA == textB)
        #expect(textA.contains("альфа") && textA.contains("дельта") && textA.contains("бета") && textA.contains("эпсилон") && !textA.contains("дзета"))
        #expect(try await sA.hasLocalPartFiles(mid) == false)
        #expect(try await sA.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM cutPieces WHERE meeting=?", arguments: [mid.uuidString]) } == 0)
        let finalA = try await sA.exportSyncRecording(mid, writer: "mac-a")
        let finalB = try await sB.exportSyncRecording(mid, writer: "mac-b")
        #expect(finalA.tables["parts"] == finalB.tables["parts"])
        #expect(finalA.tables["words"] == finalB.tables["words"])
        #expect(finalA.tables["meetingTimeline"] == finalB.tables["meetingTimeline"])
    }

    @Test(arguments: [true, false])
    func speakerGroupLineOverrideAndRejectionSurviveConcurrentPeerTrim(trimmerReceivesFirst: Bool) async throws {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }

        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let id = kA.meetingID
        let initialSnap = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initRes = try await sB.importSyncRecordingWithOutcome(initialSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initRes.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Offline:
        // - Mac A assigns group 1 ("Марина"), sets line override on the 3rd remote turn ("дзета" -> "Олег"),
        //   and records a voice rejection on group 2 ("ext-wrong").
        // - Mac B concurrently trims `.before` at 1.0s (shifting "эпсилон" & "дзета" earlier by 1.0s!).
        try await sA.assign(.new("Марина"), to: .group(1), in: kA, externalID: "ext-marina", editedAt: 1500, writer: "mac-a")
        let turnsBefore = try await sA.review(kA).meeting.turns
        let zetaTurn = try #require(turnsBefore.first { $0.text.contains("дзета") })
        try await sA.assign(.new("Олег"), to: .turn(zetaTurn.id), in: kA, externalID: "ext-oleg", editedAt: 1600, writer: "mac-a")
        try await sA.disk.db.write { db in
            try db.execute(sql: "INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, 'ext-wrong')",
                           arguments: [kA.runID.uuidString])
        }
        try await sA.rejectVoiceName("ext-wrong", for: 2, in: kA, editedAt: 1700, writer: "mac-a")

        let trimOp = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await sB.trimRecording(id, .before, at: 1_000_000, operation: trimOp, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(trimOp, meetCommitted: true)

        let snapA = try await sA.exportSyncRecording(id, writer: "mac-a")
        let snapB = try await sB.exportSyncRecording(id, writer: "mac-b")

        if trimmerReceivesFirst {
            let onB = try await sB.importSyncRecordingWithOutcome(snapA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            #expect(onB.timelineOutcome == SyncRecordingTimelineOutcome.keptLocal)
            let mergedB = try await sB.exportSyncRecording(id, writer: "mac-b")
            let onA = try await sA.importSyncRecordingWithOutcome(mergedB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            #expect(onA.timelineOutcome == SyncRecordingTimelineOutcome.replacedByIncoming(winningHistory: [trimOp.uuidString]))
        } else {
            let onA = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            #expect(onA.timelineOutcome == SyncRecordingTimelineOutcome.replacedByIncoming(winningHistory: [trimOp.uuidString]))
            let mergedA = try await sA.exportSyncRecording(id, writer: "mac-a")
            let onB = try await sB.importSyncRecordingWithOutcome(mergedA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            #expect(onB.timelineOutcome == SyncRecordingTimelineOutcome.unchanged)
        }

        // Both Macs have the trimmed 2.0s meeting AND preserved group name, shifted line override, and rejection!
        let kB = try await sB.analysisRun(for: id).key
        for (store, key) in [(sA, kA), (sB, kB)] {
            #expect(try await store.recording(id).durationUS == 2_000_000)
            let rev = try await store.review(key)
            #expect(rev.groupNames[1]?.externalID == "ext-marina")
            let zeta = try #require(rev.meeting.turns.first { $0.text.contains("дзета") })
            #expect(rev.author(of: zeta) == "Олег")
            #expect(rev.authors[zeta.id]?.externalID == "ext-oleg")
            let rejections = try await store.disk.db.read { db in
                try String.fetchAll(db, sql: "SELECT externalID FROM voiceRejections WHERE run=? AND voice=2", arguments: [key.runID.uuidString])
            }
            #expect(rejections == ["ext-wrong"])
        }
    }

    @Test func losslessAACPassthroughPreservesUntouchedAudioBitForBitAcrossTrimRestoreSplitAndMerge() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await store.close() } }

        let (key, _) = try await makePackedOnlyMeeting(store)
        let id = key.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        var origByChannel: [Channel: [Int16]] = [:]
        for ch in [Channel.mic, .remote] {
            origByChannel[ch] = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
            #expect(origByChannel[ch]?.count == 3 * PCMClock.rate)
        }

        // 1. Trim `.before` 1.5s -> kept tail [36000..<72000] decodes bit-for-bit identically (0 LSB difference!).
        let op1 = UUID()
        let p1 = try await store.trimRecording(id, .before, at: 1_500_000, operation: op1, now: now, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(op1, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let trimmed = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 1_500_000)!)
            #expect(trimmed == Array(origByChannel[ch]![36_000..<72_000]))
        }

        // 2. Trim `.after` 1.0s -> kept [36000..<60000] decodes bit-for-bit identically.
        let op2 = UUID()
        let p2 = try await store.trimRecording(id, .after, at: 1_000_000, operation: op2, now: now, editedAt: 2000, writer: "mac-b")
        try await store.finishSplit(op2, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let trimmed = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 1_000_000)!)
            #expect(trimmed == Array(origByChannel[ch]![36_000..<60_000]))
        }

        // 3. Restore both pieces -> exact original 72,000 samples bit-for-bit identically (0 re-encoding!).
        let op3 = UUID()
        _ = try await store.restorePiece(p1.meetingID, to: id, operation: op3, editedAt: 3000, writer: "mac-b")
        try await store.finishSplit(op3, meetCommitted: true)
        let op4 = UUID()
        _ = try await store.restorePiece(p2.meetingID, to: id, operation: op4, editedAt: 4000, writer: "mac-b")
        try await store.finishSplit(op4, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let restored = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
            #expect(restored == origByChannel[ch]!)
        }

        // 4. Split at 1.5s and undo split -> both halves and rejoined full recording match bit-for-bit!
        let splitOp = UUID()
        let second = UUID()
        let pendingSplit = try await store.splitRecording(id, at: 1_500_000, into: second, operation: splitOp, editedAt: 5000, writer: "mac-b")
        try await store.finishSplit(splitOp, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let left = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 1_500_000)!)
            let right = try await readRenderedSamples(store, meetingID: second, channel: ch, range: Span(0, 1_500_000)!)
            #expect(left == Array(origByChannel[ch]![0..<36_000]))
            #expect(right == Array(origByChannel[ch]![36_000..<72_000]))
        }
        let mergeOp = UUID()
        _ = try await store.mergeRecording(id, second, people: pendingSplit.people, operation: mergeOp, now: now, editedAt: 6000, writer: "mac-b")
        try await store.finishSplit(mergeOp, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let merged = try await readRenderedSamples(store, meetingID: id, channel: ch, range: Span(0, 3 * trimSec)!)
            #expect(merged == origByChannel[ch]!)
        }
    }

    @Test func sequentialRemoteTrimPreservesDisjointLocalCutPieceFor30DaysAndAllowsRestore() async throws {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let id = kA.meetingID

        // Mac A trims `.before` 1.0s (keeping [1s..3s], cutting piece1 = [0..1s] for 30 days) and syncs to Mac B.
        let opA = UUID()
        let pieceA = try await sA.trimRecording(id, .before, at: 1_000_000, operation: opA, now: now, editedAt: 1000, writer: "mac-a")
        try await sA.finishSplit(opA, meetCommitted: true)
        _ = try await sA.packMeeting(id)

        let snapA1 = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initB = try await sB.importSyncRecordingWithOutcome(snapA1, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initB.result else {
            Issue.record("Expected import on Mac B")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Mac B sequentially trims `.after` 1.0s (leaving original [1s..2s]) and sends back to Mac A the same day.
        let opB = UUID()
        _ = try await sB.trimRecording(id, .after, at: 1_000_000, operation: opB, now: now.addingTimeInterval(60), editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(opB, meetCommitted: true)
        let snapB = try await sB.exportSyncRecording(id, writer: "mac-b")

        let onA = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
        guard case .replacedByIncoming = onA.timelineOutcome else {
            Issue.record("Expected replacedByIncoming on Mac A")
            return
        }
        // Install Mac B's trimmed packed audio on Mac A.
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sB.packedAudio(for: id, channel: ch))
            let tmp = fA.root.appending(path: "dl2-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sA.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // P1 #2: Mac A's disjoint head cut piece MUST still exist in `cutPieces` and on disk, and restore cleanly!
        #expect(try await sA.cutPieceIDs(for: id) == [pieceA.meetingID.uuidString])
        #expect(FileManager.default.fileExists(atPath: sA.disk.pieceFolder(id, pieceA.meetingID).path))

        let restoreOp = UUID()
        _ = try await sA.restorePiece(pieceA.meetingID, to: id, operation: restoreOp, editedAt: 3000, writer: "mac-a")
        try await sA.finishSplit(restoreOp, meetCommitted: true)
        #expect(try await sA.recording(id).durationUS == 2_000_000)
        let restoredText = try await sA.transcript(kA).map(\.text).joined(separator: " ")
        #expect(restoredText.contains("альфа") && restoredText.contains("дельта") && restoredText.contains("эпсилон"))
    }

    @Test(arguments: [true, false])
    func speakerLineUndoSurvivesConcurrentPeerTrimWithoutResurrecting(undoerReceivesFirst: Bool) async throws {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }
        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let id = kA.meetingID
        let zetaBefore = try #require(try await sA.review(kA).meeting.turns.first { $0.text.contains("дзета") })
        try await sA.assign(.new("Олег"), to: .turn(zetaBefore.id), in: kA, externalID: "ext-oleg", editedAt: 1000, writer: "mac-a")

        let baseSnap = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initRes = try await sB.importSyncRecordingWithOutcome(baseSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initRes.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Offline: Mac A undoes the manual line override on "дзета"; Mac B trims `.before` 1.0s (keeping "дзета").
        try await sA.undoAssignment(in: kA)
        #expect(try await sA.review(kA).authors.isEmpty)

        let trimOp = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await sB.trimRecording(id, .before, at: 1_000_000, operation: trimOp, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(trimOp, meetCommitted: true)

        let snapA = try await sA.exportSyncRecording(id, writer: "mac-a")
        let snapB = try await sB.exportSyncRecording(id, writer: "mac-b")

        if undoerReceivesFirst {
            _ = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            let mergedA = try await sA.exportSyncRecording(id, writer: "mac-a")
            _ = try await sB.importSyncRecordingWithOutcome(mergedA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        } else {
            _ = try await sB.importSyncRecordingWithOutcome(snapA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            let mergedB = try await sB.exportSyncRecording(id, writer: "mac-b")
            _ = try await sA.importSyncRecordingWithOutcome(mergedB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
        }

        // P2 #8: Undone manual line override MUST NOT resurrect on either Mac!
        let kB = try await sB.analysisRun(for: id).key
        for (store, key) in [(sA, kA), (sB, kB)] {
            let rev = try await store.review(key)
            #expect(rev.authors.isEmpty)
            let zeta = try #require(rev.meeting.turns.first { $0.text.contains("дзета") })
            #expect(rev.author(of: zeta) != "Олег")
        }
    }

    @Test func retainedCutPieceWithCutOnlyLinePersonRestoresCleanlyAfterRemoteDisjointTrim() async throws {
        // Round-2 P1 #2: Person referenced ONLY in `cut_assignments` must survive a peer's disjoint
        // timeline import so restoring the retained cut piece within 30 days passes FK checks and restores the name.
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }
        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: true)
        let id = kA.meetingID
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Mac A assigns a manual line override ONLY on the first remote turn ("дельта"), then trims `.before` 1.0s
        // (moving "Нина" exclusively into `cut_assignments`), and syncs with Mac B.
        let deltaTurn = try #require(try await sA.review(kA).meeting.turns.first { $0.text.contains("дельта") })
        try await sA.assign(.new("Нина"), to: .turn(deltaTurn.id), in: kA, externalID: "ext-nina", editedAt: 900, writer: "mac-a")

        let opA = UUID()
        let cutPieceA = try await sA.trimRecording(id, .before, at: 1_000_000, operation: opA, now: now, editedAt: 1000, writer: "mac-a")
        try await sA.finishSplit(opA, meetCommitted: true)

        let snapA1 = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initRes = try await sB.importSyncRecordingWithOutcome(snapA1, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initRes.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Mac B sequentially trims `.after` 1.0s (disjoint from Mac A's front cut piece).
        let opB = UUID()
        _ = try await sB.trimRecording(id, .after, at: 1_000_000, operation: opB, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(opB, meetCommitted: true)

        let snapB2 = try await sB.exportSyncRecording(id, writer: "mac-b")
        let onA = try await sA.importSyncRecordingWithOutcome(snapB2, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
        #expect(onA.timelineOutcome == .replacedByIncoming(winningHistory: [opA.uuidString, opB.uuidString]))
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sB.packedAudio(for: id, channel: ch))
            let tmp = fA.root.appending(path: "dl-b2-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sA.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Mac A restores its retained first cut piece within 30 days: must succeed AND restore "Нина"!
        let opRestore = UUID()
        _ = try await sA.restorePiece(cutPieceA.meetingID, to: id, operation: opRestore, now: now, editedAt: 3000, writer: "mac-a")
        try await sA.finishSplit(opRestore, meetCommitted: true)
        let revAfter = try await sA.review(kA)
        let restoredDelta = try #require(revAfter.meeting.turns.first { $0.text.contains("дельта") })
        #expect(revAfter.author(of: restoredDelta) == "Нина")
        #expect(revAfter.authors[restoredDelta.id]?.externalID == "ext-nina")
    }

    @Test func trailingGapNonAlignedTrimAndNonContiguousRestorePreserveUntouchedAACPackets() async throws {
        // Round-2 P1 #4:
        // (A) 4-second packed track with trailing gap up to 4_000_000 us trimmed `.before` at 1_000_041 us
        //     must NOT overflow `packed.frames` or re-encode untouched audio.
        // (B) Double `.before` 1s trim followed by restoring the first piece while leaving the second cut
        //     (24_000-frame non-1024-multiple gap) must keep untouched AAC packets of the larger side bit-for-bit intact.
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await store.close() } }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Part A: 4s meeting where parts cover 0..3s and a trailing gap reaches 4_000_000 us.
        let idA = UUID()
        let writerA = try await store.createRecording(id: idA)
        for i in 0..<3 {
            let startUS = Int64(i) * trimSec
            _ = try await writerA.accept(toneSamples(frames: PCMClock.rate, frequency: 240.0 + Double(i) * 100), channel: .mic, startUS: startUS)
            _ = try await writerA.accept(toneSamples(frames: PCMClock.rate, frequency: 320.0 + Double(i) * 100), channel: .remote, startUS: startUS)
        }
        _ = try await writerA.close(endUS: 4 * trimSec)
        let queueA = ProcessingQueue(
            store: store,
            transcribe: { track, _ in
                if track.channel == .mic {
                    return ([TimedWord(text: "первое", span: Span(100_000, 400_000)!),
                             TimedWord(text: "второе", span: Span(1_500_000, 1_900_000)!)], 0)
                }
                return ([TimedWord(text: "ответ", span: Span(2_100_000, 2_600_000)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(2_100_000, 2_600_000)!)] }
        )
        try await queueA.process(meeting: idA)
        _ = try await store.packMeeting(idA)
        for ch in [Channel.mic, .remote] {
            try? FileManager.default.removeItem(at: store.disk.folder(idA, ch))
        }
        var origA: [Channel: [Int16]] = [:]
        for ch in [Channel.mic, .remote] {
            origA[ch] = try await readRenderedSamples(store, meetingID: idA, channel: ch, range: Span(0, 4 * trimSec)!)
        }
        let opA = UUID()
        _ = try await store.trimRecording(idA, .before, at: 1_000_041, operation: opA, now: now, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(opA, meetCommitted: true)
        let cutFrame = try PCMClock.frame(1_000_041) // 24_001
        let trimmedAudioEnd = 3 * trimSec - 1_000_041
        for ch in [Channel.mic, .remote] {
            let trimmed = try await readRenderedSamples(store, meetingID: idA, channel: ch, range: Span(0, trimmedAudioEnd)!)
            let activeCount = Int(3 * Int64(PCMClock.rate) - cutFrame) // 47_999 active frames
            #expect(Array(trimmed[0..<activeCount]) == Array(origA[ch]![Int(cutFrame)..<(Int(cutFrame) + activeCount)]))
        }

        // Part B: 4s packed-only meeting, cut 1s from start (p1), cut another 1s from start (p2),
        // restore p1 while leaving p2 cut (24_000-frame gap skipped), then restore p2 in the middle.
        let idB = UUID()
        let writerB = try await store.createRecording(id: idB)
        for i in 0..<4 {
            let startUS = Int64(i) * trimSec
            _ = try await writerB.accept(toneSamples(frames: PCMClock.rate, frequency: 220.0 + Double(i) * 110), channel: .mic, startUS: startUS)
            _ = try await writerB.accept(toneSamples(frames: PCMClock.rate, frequency: 310.0 + Double(i) * 110), channel: .remote, startUS: startUS)
        }
        _ = try await writerB.close(endUS: 4 * trimSec)
        let queueB = ProcessingQueue(
            store: store,
            transcribe: { track, _ in
                if track.channel == .mic {
                    return ([TimedWord(text: "один", span: Span(100_000, 400_000)!),
                             TimedWord(text: "два", span: Span(1_100_000, 1_400_000)!),
                             TimedWord(text: "три", span: Span(2_100_000, 2_400_000)!),
                             TimedWord(text: "четыре", span: Span(3_100_000, 3_400_000)!)], 0)
                }
                return ([TimedWord(text: "реплика", span: Span(2_500_000, 2_900_000)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(2_500_000, 2_900_000)!)] }
        )
        try await queueB.process(meeting: idB)
        _ = try await store.packMeeting(idB)
        for ch in [Channel.mic, .remote] {
            try? FileManager.default.removeItem(at: store.disk.folder(idB, ch))
        }
        var origB: [Channel: [Int16]] = [:]
        for ch in [Channel.mic, .remote] {
            origB[ch] = try await readRenderedSamples(store, meetingID: idB, channel: ch, range: Span(0, 4 * trimSec)!)
        }

        let opB1 = UUID()
        let p1 = try await store.trimRecording(idB, .before, at: trimSec, operation: opB1, now: now, editedAt: 1000, writer: "mac-b")
        try await store.finishSplit(opB1, meetCommitted: true)
        let opB2 = UUID()
        let p2 = try await store.trimRecording(idB, .before, at: trimSec, operation: opB2, now: now, editedAt: 2000, writer: "mac-b")
        try await store.finishSplit(opB2, meetCommitted: true)

        // Restore p1 ([0..1s]) onto remaining [2s..4s] while leaving p2 ([1s..2s]) cut.
        let opRestore1 = UUID()
        _ = try await store.restorePiece(p1.meetingID, to: idB, operation: opRestore1, now: now, editedAt: 3000, writer: "mac-b")
        try await store.finishSplit(opRestore1, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let decoded = try await readRenderedSamples(store, meetingID: idB, channel: ch, range: Span(0, 3 * trimSec)!)
            #expect(decoded.count == 72_000)
            // Untouched tail of the larger side ([2s..4s], past the 3072-frame seam margin) is BIT-FOR-BIT identical (0 LSB diff!).
            let margin = 4_096
            #expect(Array(decoded[(24_000 + margin)..<72_000]) == Array(origB[ch]![(48_000 + margin)..<96_000]))
        }

        // Now restore the middle piece p2 ([1s..2s]): untouched suffix [2s..4s] stays bit-for-bit identical!
        let opRestore2 = UUID()
        _ = try await store.restorePiece(p2.meetingID, to: idB, operation: opRestore2, now: now, editedAt: 4000, writer: "mac-b")
        try await store.finishSplit(opRestore2, meetCommitted: true)
        for ch in [Channel.mic, .remote] {
            let full = try await readRenderedSamples(store, meetingID: idB, channel: ch, range: Span(0, 4 * trimSec)!)
            #expect(full.count == 96_000)
            let margin = 4_096
            #expect(Array(full[(48_000 + margin)..<96_000]) == Array(origB[ch]![(48_000 + margin)..<96_000]))
        }
    }

    @Test(arguments: [true, false])
    func speakerLineUndoSurvivesConcurrentMidLineTrimWithoutResurrecting(undoerReceivesFirst: Bool) async throws {
        // Round-2 P2 #5: Mac A undoes a 3-word manual line override ("дельта пункт один") while Mac B
        // concurrently trims `.before` INSIDE that line (625_000 us, keeping "пункт один").
        // Per-word source timeline digests must drop the trimmed remnant instead of resurrecting the undone name.
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }
        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let id = kA.meetingID
        let deltaBefore = try #require(try await sA.review(kA).meeting.turns.first { $0.text.contains("дельта") })
        try await sA.assign(.new("Олег"), to: .turn(deltaBefore.id), in: kA, externalID: "ext-oleg", editedAt: 1000, writer: "mac-a")

        let baseSnap = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initRes = try await sB.importSyncRecordingWithOutcome(baseSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initRes.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Mac A undoes the 3-word line override; Mac B cuts `.before` at 625_000 us (between "дельта" and "пункт").
        try await sA.undoAssignment(in: kA)
        #expect(try await sA.review(kA).authors.isEmpty)

        let trimOp = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await sB.trimRecording(id, .before, at: 625_000, operation: trimOp, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(trimOp, meetCommitted: true)

        let snapA = try await sA.exportSyncRecording(id, writer: "mac-a")
        let snapB = try await sB.exportSyncRecording(id, writer: "mac-b")

        if undoerReceivesFirst {
            _ = try await sA.importSyncRecordingWithOutcome(snapB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
            let mergedA = try await sA.exportSyncRecording(id, writer: "mac-a")
            _ = try await sB.importSyncRecordingWithOutcome(mergedA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        } else {
            _ = try await sB.importSyncRecordingWithOutcome(snapA, lastAccepted: acceptedFP, localWriter: "mac-b", mergePolicy: .lastWriteWins)
            let mergedB = try await sB.exportSyncRecording(id, writer: "mac-b")
            _ = try await sA.importSyncRecordingWithOutcome(mergedB, lastAccepted: acceptedFP, localWriter: "mac-a", mergePolicy: .lastWriteWins)
        }

        let kB = try await sB.analysisRun(for: id).key
        for (store, key) in [(sA, kA), (sB, kB)] {
            let rev = try await store.review(key)
            #expect(rev.authors.isEmpty)
            let remnant = try #require(rev.meeting.turns.first { $0.text.contains("пункт") && $0.text.contains("один") })
            #expect(rev.author(of: remnant) != "Олег")
        }
    }

    @Test func packTrackRefusesMissingWAVFilesWithoutEncodingSilence() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        defer { Task { try? await store.close() } }

        let (key, _) = try await makePackedOnlyMeeting(store, deleteWAVs: false)
        let id = key.meetingID

        // Remove all packed rows and all WAV files (simulating missing audio sources without packed copy).
        try await store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM packedAudio WHERE meeting=?", arguments: [id.uuidString])
        }
        for ch in [Channel.mic, .remote] {
            let wavDir = store.disk.folder(id, ch)
            if FileManager.default.fileExists(atPath: wavDir.path) {
                try FileManager.default.removeItem(at: wavDir)
            }
            let m4a = store.disk.packedFile(id, ch)
            if FileManager.default.fileExists(atPath: m4a.path) {
                try FileManager.default.removeItem(at: m4a)
            }
        }

        // Packing a track with no source files MUST fail and never produce a silent m4a.
        await #expect(throws: MeetingAudioError.audioNotDownloaded) {
            _ = try await store.packTrack(id, channel: .mic)
        }
        #expect(try await store.packedAudio(for: id, channel: .mic) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.disk.packedFile(id, .mic).path))
    }

    @Test func timelineReplacementKeepsLocalWAVsUntilNewPackedAudioInstalledAndVerified() async throws {
        let fA = ReviewFixture(), fB = ReviewFixture()
        defer {
            try? FileManager.default.removeItem(at: fA.root)
            try? FileManager.default.removeItem(at: fB.root)
        }
        let sA = try await MeetingStore.open(in: fA.directory, deadlineClock: TestRecordingClock())
        let sB = try await MeetingStore.open(in: fB.directory, deadlineClock: TestRecordingClock())
        defer {
            Task {
                try? await sA.close()
                try? await sB.close()
            }
        }

        let (kA, _) = try await makePackedOnlyMeeting(sA, deleteWAVs: false)
        let id = kA.meetingID
        let origSnap = try await sA.exportSyncRecording(id, writer: "mac-a")
        let initRes = try await sB.importSyncRecordingWithOutcome(origSnap, localWriter: "mac-b", mergePolicy: .lastWriteWins)
        guard case .applied(let acceptedFP, _, _) = initRes.result else {
            Issue.record("Expected initial import")
            return
        }
        for ch in [Channel.mic, .remote] {
            let p = try #require(try await sA.packedAudio(for: id, channel: ch))
            let tmp = fB.root.appending(path: "dl-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: tmp)
            _ = try await sB.installDownloadedPackedAudio(id, channel: ch, from: tmp, expectedSHA256: p.sha256, expectedFrames: p.frames)
        }

        // Mac B trims end by 0.2s (leaving 2.8s); Mac A still has its original 3.0s WAV files on disk.
        let trimOp = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await sB.trimRecording(id, .after, at: 2_800_000, operation: trimOp, now: now, editedAt: 2000, writer: "mac-b")
        try await sB.finishSplit(trimOp, meetCommitted: true)
        let snapB = try await sB.exportSyncRecording(id, writer: "mac-b")
        let packedMicB = try #require(try await sB.packedAudio(for: id, channel: .mic))
        let packedRemB = try #require(try await sB.packedAudio(for: id, channel: .remote))

        let origMicDir = sA.disk.folder(id, .mic)
        let origRemDir = sA.disk.folder(id, .remote)
        let staleMicDir = sA.disk.staleAudioFolder(id, .mic)
        let staleRemDir = sA.disk.staleAudioFolder(id, .remote)
        #expect(FileManager.default.fileExists(atPath: origMicDir.path))
        #expect(FileManager.default.fileExists(atPath: origRemDir.path))

        // Importing Mac B's winning timeline MUST NOT delete Mac A's old WAVs before replacement audio is verified & installed
        // (they are moved into `.stale-<channel>` backup directories until verified install commits).
        let outcomeA = try await sA.importSyncRecordingWithOutcome(
            snapB,
            lastAccepted: acceptedFP,
            localWriter: "mac-a",
            mergePolicy: .lastWriteWins
        )
        #expect(outcomeA.timelineOutcome == .replacedByIncoming(winningHistory: [trimOp.uuidString]))
        #expect(FileManager.default.fileExists(atPath: staleMicDir.path))
        #expect(FileManager.default.fileExists(atPath: staleRemDir.path))
        // `hasLocalPartFiles` reports false with zero WAV reads because active channel folders moved to `.stale-*`.
        let tracker = PartFile.beginWAVReadTracking(under: fA.root)
        #expect(try await sA.hasLocalPartFiles(id) == false)
        #expect(PartFile.endWAVReadTracking(tracker) == 0)

        // Failed install (corrupted download) must keep preserved backup WAVs intact and leave DB without ready audio.
        let badDownload = fA.root.appending(path: "bad.m4a")
        try Data("not-an-m4a".utf8).write(to: badDownload)
        await #expect(throws: MeetingAudioError.self) {
            _ = try await sA.installDownloadedPackedAudio(
                id, channel: .mic, from: badDownload,
                expectedSHA256: packedMicB.sha256, expectedFrames: packedMicB.frames
            )
        }
        #expect(FileManager.default.fileExists(atPath: staleMicDir.path))

        // Valid verified install replaces audio, commits `packedAudio(state='ready')`, and THEN removes stale WAV backups.
        for (ch, p) in [(Channel.mic, packedMicB), (Channel.remote, packedRemB)] {
            let dl = fA.root.appending(path: "good-\(ch.rawValue).m4a")
            try FileManager.default.copyItem(at: p.file, to: dl)
            let installed = try await sA.installDownloadedPackedAudio(
                id, channel: ch, from: dl, expectedSHA256: p.sha256, expectedFrames: p.frames
            )
            #expect(installed.state == .ready)
            #expect(installed.frames == p.frames)
        }
        #expect(!FileManager.default.fileExists(atPath: staleMicDir.path))
        #expect(!FileManager.default.fileExists(atPath: staleRemDir.path))
    }
}
