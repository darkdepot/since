import AVFoundation
import CryptoKit
import Foundation
import GRDB
import os
import Testing
@testable import WhisprCapture
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

struct ReviewFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var directory: LocalCallsDirectory {
        get throws { try TestCatalog.directory(at: root) }
    }

    func record(_ store: MeetingStore) async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        for channel in [Channel.mic, .remote] {
            for offset: Int64 in [735, 765] {
                let value: Int16 = channel == .mic ? 17 : Int16(offset)
                try await recorder.requireAccepted(Array(repeating: value, count: 24_000),
                                                   channel: channel, startUS: offset * 1_000_000)
                try await recorder.requireCheckpoint(channel, atLeast: (offset + 1) * 1_000_000)
            }
        }
        _ = try await recorder.waitForClose(endUS: 766_000_000)
        return try await store.analysisRun(for: recorder.id).key
    }

    func queue(_ store: MeetingStore) -> ProcessingQueue {
        ProcessingQueue(store: store, transcribe: { channel, _ in
            let spans = channel.channel == .mic ? [Span(735_000_000, 735_100_000)!]
                : [Span(735_000_000, 735_100_000)!, Span(765_000_000, 765_100_000)!]
            return (spans.map { TimedWord(text: "Синтетическая метка", span: $0) }, 2048)
        }, diarize: { _, _, _ in [Activity(group: 2, span: Span(735_000_000, 766_000_000)!)] })
    }
}

private final class SyntheticOutput: PlaybackDevice, @unchecked Sendable {
    struct State {
        var running = false
        var starts = 0
        var stops = 0
        var changed: (@Sendable () -> Void)?
        var warmAtFirstBuffer: [Bool] = []
        var samples: [Float] = []
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let engine = AVAudioEngine() // Notification identity only.
    var running: Bool { state.withLock { $0.running } }
    func start() { state.withLock { $0.running = true; $0.starts += 1 } }
    func stop() { state.withLock { $0.running = false; $0.stops += 1 } }
    func observeRoute(_ changed: @escaping @Sendable () -> Void) { state.withLock { $0.changed = changed } }
    func changeRoute() {
        let changed = state.withLock { state in
            state.running = false
            return state.changed
        }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        changed?()
    }
    func makeRange() throws -> any PlaybackRange { SyntheticRange(self) }
    func takeSamples() -> [Float] { state.withLock { state in
        let result = state.samples
        state.samples.removeAll()
        return result
    } }
}

private final class SyntheticRange: PlaybackRange {
    let output: SyntheticOutput
    let completions: PlaybackCompletions
    private var first = true
    init(_ output: SyntheticOutput) {
        self.output = output
        completions = PlaybackCompletions(engine: output.engine)
    }
    func schedule(_ buffer: AVAudioPCMBuffer) {
        let isFirst = first
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        output.state.withLock { state in
            if isFirst { state.warmAtFirstBuffer.append(state.running) }
            state.samples += samples
        }
        first = false
        completions.played()
    }
    func play() {}
    func close() { completions.stop() }
}

@Test func reviewPersistsManualAuthorAndPlaysOriginalSamplesAfterGap() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    try await f.queue(store).process(meeting: key.meetingID)
    let source = try await store.transcript(key)
    let turn = try #require(source.last)
    #expect(turn.span.timestamp == "12:45" && turn.speaker == .remote(2))
    try await store.assign(.new("Илья"), to: .group(2), in: key)
    try await store.assign(.new("Мария"), to: .turn(turn.id), in: key)
    try await store.assign(.new("Никита"), to: .group(2), in: key)
    let renamed = try await store.review(key)
    #expect(renamed.meeting.turns.filter { $0.channel == .remote }.map(renamed.author) == ["Никита", "Мария"])
    try await store.undoAssignment(in: key)
    try await store.close()

    let output = SyntheticOutput()
    let reopened = try await MeetingStore.open(in: f.directory, outputs: PlaybackOutputs { _ in output },
                                              turnLeadUS: 0, deadlineClock: TestRecordingClock())
    let latest = try #require(try await reopened.reviewChoices().first)
    #expect(latest.run.key == key)
    let review = try await reopened.review(key)
    #expect(review.meeting.turns == source)
    #expect(!review.meeting.people.contains { $0.name == "Никита" })
    #expect(review.meeting.turns.filter { $0.channel == .remote }.map(review.author) == ["Илья", "Мария"])
    try await reopened.play(turn, in: key)
    #expect(output.takeSamples() == Array(repeating: Float(765) / 32768, count: 2400))

    let b = try await f.record(reopened)
    try await f.queue(reopened).process(meeting: b.meetingID)
    let person = try #require(review.groupNames[2])
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await reopened.assign(.existing(person.id), to: .group(2), in: b)
    }
    try await reopened.assign(.new("Илья"), to: .group(2), in: b)
    let personB = try #require(try await reopened.review(b).groupNames[2])
    #expect(personB.id != person.id)
    try await reopened.assign(.existing(personB.id), to: .turn(turn.id), in: b)
    #expect(try await reopened.review(key).author(of: turn) == "Мария")
    // A failed assignment rolls back the new person. Its error carries no SQL arguments.
    do {
        try await reopened.assign(.new("Имя-маркер"), to: .turn("Синтетическая метка"), in: b)
        Issue.record("Accepted a missing turn")
    } catch {
        #expect(error as? MeetingAudioError == .invalidAssignment)
        let message = String(describing: error) + error.localizedDescription
        for marker in ["Имя-маркер", "Синтетическая метка", f.root.path] { #expect(!message.contains(marker)) }
    }
    #expect(try await reopened.review(b).meeting.people.count == 1)
}

@Test func meetingBeforeTextAndReopenedRetryKeepBothAudioTracks() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let output = SyntheticOutput()
    let store = try await MeetingStore.open(in: f.directory, outputs: PlaybackOutputs { _ in output }, deadlineClock: TestRecordingClock())
    let a = try await f.record(store)
    let noModels = ProcessingQueue(store: store, kit: ModelKit(root: f.root))
    await #expect(throws: ProcessingError.failed) { try await noModels.process(meeting: a.meetingID) }
    let reviewBefore = try await store.review(a)
    let recordingBefore = try await store.recording(a.meetingID)
    #expect(reviewBefore.meeting.turns.isEmpty)
    for channel in [Channel.mic, .remote] {
        #expect(recordingBefore.positions.first { $0.channel == channel }?.confirmedUS == 766_000_000)
        try await store.play(a, channel: channel, range: Span(765_500_000, 765_500_125)!)
    }
    #expect(output.takeSamples() == [17,17,17,765,765,765].map { Float($0) / 32768 })
    let failMac = ProcessingQueue(store: store, transcribe: { track, _ in
        if track.channel == .remote { throw ProcessingError.failed }
        return ([TimedWord(text: "Метка", span: Span(735_000_000, 735_100_000)!)], 100)
    }, diarize: { _, _, _ in [] })
    await #expect(throws: ProcessingError.failed) { try await failMac.process(meeting: a.meetingID) }
    func hashes(_ recording: StoredRecording) throws -> [SHA256.Digest] {
        try recording.tracks.flatMap(\.parts).map { SHA256.hash(data: try Data(contentsOf: $0.file)) }
    }
    let originalParts = try hashes(await store.recording(a.meetingID))
    let b = try await f.record(store)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let choices = try await reopened.reviewChoices()
    #expect(choices.map(\.run.key) == [b, a])
    let old = try #require(choices.last)
    #expect(old.run.step == .macAudio)
    let mic = try #require(try await reopened.review(old.run.key).meeting.turns.first)
    #expect(mic.speaker == .me)
    let retry = ProcessingQueue(store: reopened, transcribe: { track, _ in
        try #require(track.channel == .remote)
        return ([TimedWord(text: "Ответ", span: Span(765_000_000, 765_100_000)!)], 100)
    }, diarize: { _, _, _ in [] })
    try await retry.process(meeting: old.run.key.meetingID)
    let final = try await reopened.review(a)
    #expect(final.meeting.turns.first == mic && final.meeting.turns.count == 2)
    #expect(try hashes(await reopened.recording(a.meetingID)) == originalParts)
}

@Test func changedOutputUnblocksAnOutstandingCompletionWithoutTheDriver() async throws {
    let engine = AVAudioEngine()
    let completions = PlaybackCompletions(engine: engine)
    let waiting = Task { try await completions.next() }
    defer { waiting.cancel() }
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    completions.played() // A missed notification would now complete successfully.
    let result = try await withTestWatchdog("output change to wake the completion") { await waiting.result }
    #expect(throws: MeetingAudioError.outputChanged) { try result.get() }
}

private let systemAudioAvailable = [kAudioUnitSubType_GenericOutput, kAudioUnitSubType_DefaultOutput].allSatisfy { subtype in
    var component = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: subtype,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    return AudioComponentFindNext(nil, &component) != nil
}

@Test(.enabled(if: systemAudioAvailable, "Offline AVAudioEngine requires the system audio units."))
func changedOutputReleasesShortAndStreamingPlaybackWaits() async throws {
    for count in [1, 3] {
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 8192)
        let clock = TestRecordingClock()
        let player = PlaybackOutputs { _ in try SystemPlaybackDevice(engine: engine, deadlineClock: clock) }
        let request = try await player.begin(UUID())
        let samples: [Float] = [0,0.1,0,-0.1]
        for _ in 0..<count { try await player.enqueue(samples, for: request) }
        // No offline render is requested: the queued buffers cannot finish naturally.
        let waiting = Task {
            if count == 1 { try await player.finish(request) }
            else { try await player.enqueue(samples, for: request) }
        }
        defer { waiting.cancel() }
        try await clock.waitForArm(.playbackCompletion)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        let result = try await withTestWatchdog("output change to unblock playback") { await waiting.result }
        #expect(throws: MeetingAudioError.outputChanged) { try result.get() }
        #expect(clock.earliestElapsedDeadline == nil)
        await player.end(request)
    }
}

@Test func finishedReviewReopensWithTranscriptAndCanResume() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    try await f.queue(store).process(meeting: key.meetingID)
    let session = try await store.openTranscript(key)
    try await store.setReviewFinished(true, in: key)
    try await store.closeTranscript(session)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let finished = try await reopened.review(key)
    #expect(!finished.meeting.turns.isEmpty && finished.finished)
    try await reopened.setReviewFinished(false, in: key)
    let resumed = try await reopened.review(key)
    #expect(!resumed.meeting.turns.isEmpty && !resumed.finished)
    try await reopened.close()
}

@Test func closingTranscriptAfterStoreCloseThrowsUnavailable() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    let session = try await store.openTranscript(key)
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM reviewEvents") } == 1)
    try await store.close()
    await #expect(throws: MeetingAudioError.unavailable) { try await store.closeTranscript(session) }
}

@Test func previousMeetingRemainsAvailableUntilItsTranscriptReviewFinishes() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    func processed() async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        let span = Span(0, 100_000)!
        for channel in [Channel.mic, .remote] {
            try await recorder.requireAccepted(Array(repeating: 1, count: 2400), channel: channel, startUS: 0)
        }
        let saved = try await recorder.waitForClose(endUS: span.endUS)
        try #require(saved.outcome == .saved)
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            ([TimedWord(text: "Метка", span: span)], 100)
        }, diarize: { _, _, _ in [] })
        try await queue.process(meeting: recorder.id)
        return try await store.analysisRun(for: recorder.id).key
    }
    let a = try await processed()
    let b = try await processed()
    #expect(try await store.reviewChoices().map(\.run.key) == [b, a])
    try await store.setReviewFinished(true, in: a)
    #expect(try await store.reviewChoices().map(\.run.key) == [b])
    let selected = try await store.reviewChoices(including: a.runID)
    #expect(selected.map(\.run.key) == [b, a])
    #expect(selected.filter(\.unfinished).map(\.run.key) == [b])
    try await store.setReviewFinished(false, in: a)
    #expect(try await store.reviewChoices().map(\.run.key) == [b, a])
}

@Test func selectedPlaybackDeviceReceivesTheTurnEvenWithAWarmDefaultAndNeverFallsBack() async throws {
    let fixture = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let system = SyntheticOutput()
    let speakers = SyntheticOutput()
    let outputs = PlaybackOutputs { id in
        switch id {
        case nil: return system
        case 91: return speakers
        default: throw MeetingAudioError.unavailable
        }
    }
    let store = try await MeetingStore.open(in: fixture.directory, outputs: outputs,
                                            turnLeadUS: 0, deadlineClock: TestRecordingClock())
    let key = try await fixture.record(store)
    try await fixture.queue(store).process(meeting: key.meetingID)
    let turn = try #require(try await store.transcript(key).last)
    let listener = try await store.openPlayback(for: key.meetingID)
    try await store.play(turn, in: key, outputDeviceID: 91)
    let expected = Array(repeating: Float(765) / 32768, count: 2400)
    #expect(speakers.takeSamples() == expected)
    #expect(!speakers.running && system.running)
    await #expect(throws: MeetingAudioError.unavailable) {
        try await store.play(key, channel: turn.channel, range: turn.span, outputDeviceID: 92)
    }
    #expect(system.takeSamples().isEmpty)
    try await store.play(turn, in: key)
    #expect(system.takeSamples() == expected)
    await store.closePlayback(for: key.meetingID, listener: listener)
    try await store.close()
}

@Test func selectedPlaybackDeviceStaysWarmAcrossTurnsAndReleasesOnlyItsOwnListeners() async throws {
    let fixture = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let system = SyntheticOutput()
    let headphones = SyntheticOutput()
    let created = OSAllocatedUnfairLock(initialState: [UInt32?]())
    let outputs = PlaybackOutputs { id in
        created.withLock { $0.append(id) }
        return id == 91 ? headphones : system
    }
    let store = try await MeetingStore.open(in: fixture.directory, outputs: outputs, deadlineClock: TestRecordingClock())
    let key = try await fixture.record(store)
    let meeting = key.meetingID
    try await fixture.queue(store).process(meeting: meeting)
    let turn = try #require(try await store.transcript(key).last)
    let first = try await store.openPlayback(for: meeting, outputDeviceID: 91)
    let second = try await store.openPlayback(for: meeting, outputDeviceID: 91)
    #expect(headphones.running && !system.running)
    for _ in 0..<2 { try await store.play(turn, in: key, outputDeviceID: 91) }
    #expect(headphones.state.withLock { $0.warmAtFirstBuffer } == [true, true])
    #expect(headphones.state.withLock { $0.starts } == 1)
    headphones.changeRoute()
    try await waitForTestEvent("selected output to restart") { headphones.running }
    try await store.play(turn, in: key, outputDeviceID: 91)
    #expect(headphones.state.withLock { $0.warmAtFirstBuffer } == [true, true, true])
    #expect(headphones.state.withLock { $0.starts } == 2)
    let other = try await store.openPlayback(for: meeting)
    await store.closePlayback(for: meeting, listener: first)
    #expect(headphones.running && system.running)
    #expect(created.withLock { $0 } == [91, nil])
    await store.closePlayback(for: meeting, listener: second)
    #expect(!headphones.running && system.running)
    await store.closePlayback(for: meeting, listener: second)
    try await store.play(turn, in: key)
    #expect(system.state.withLock { $0.warmAtFirstBuffer } == [true])
    await store.closePlayback(for: meeting, listener: other)
    #expect(!system.running)
    try await store.openPlayback(for: meeting)
    try await store.openPlayback(for: meeting, outputDeviceID: 91)
    await store.closePlayback(for: meeting)
    #expect(!headphones.running && !system.running)
    try await store.close()
}

@Test func boundedTurnPlaybackUsesItsOwnRun() async throws {
    let fixture = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let output = SyntheticOutput()
    let store = try await MeetingStore.open(in: fixture.directory, outputs: PlaybackOutputs { _ in output }, deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let pcm = (0..<12000).map { Int16($0 - 3600) }
    try await recorder.requireAccepted(pcm, channel: .remote, startUS: 0)
    _ = try await recorder.waitForClose(endUS: 500_000)
    let key = try await store.analysisRun(for: recorder.id).key
    let other = ReviewKey(meetingID: key.meetingID, runID: UUID())
    try await store.disk.db.write { db in
        try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt) VALUES (?,?,0)",
                       arguments: [other.runID.uuidString, key.meetingID.uuidString])
        for (run, previousEnd) in [(key.runID, 70_000), (other.runID, 120_000)] {
            let insert = try db.makeStatement(sql: "INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap) VALUES (?,?,?,?,?,?,'Метка',0)")
            for (ordinal, channel, start, end, voice) in [
                (0, "remote", 10_000, previousEnd, 1), (1, "remote", 20_000, 30_000, 2),
                (0, "mic", 90_000, 110_000, 0),
                (2, "remote", 100_000, 120_000, 3), (3, "remote", 130_000, 150_000, 3),
                (4, "remote", 440_000, 450_000, 4)
            ] {
                try insert.execute(arguments: [run.uuidString, "\(channel)-\(ordinal)", channel, start, end, voice])
                try db.execute(sql: "INSERT INTO words VALUES (?,?,?,'Метка',?,?)", arguments: [run.uuidString, channel, ordinal, start, end])
            }
        }
    }
    func expectPlayed(_ first: Int, _ end: Int) {
        let actual = output.takeSamples()
        let expected = pcm[first..<end].map { Float($0) / 32768 }
        #expect(actual.count == expected.count)
        #expect(actual.elementsEqual(expected))
    }
    for (run, firstFrame) in [(key, 1680), (other, 2400)] {
        let turns = try await store.review(run).meeting.turns
        let selected = try #require(turns.first { $0.id == "remote-2" })
        try await store.play(selected, in: run)
        expectPlayed(firstFrame, 3600)
        try await store.play(try #require(turns.first { $0.id == "remote-0" }), in: run)
        expectPlayed(0, run == key ? 1680 : 2880)
        try await store.play(try #require(turns.last), in: run)
        expectPlayed(5760, 10800) // 440 ms − the measured 200 ms lead, through 450 ms.
        try await store.play(run, channel: .remote, range: selected.span)
        expectPlayed(2400, 3600)
        #expect(try await store.transcript(run) == turns)
    }
    try await store.close()
    let exact = try await MeetingStore.open(in: fixture.directory, outputs: PlaybackOutputs { _ in output }, turnLeadUS: 0, deadlineClock: TestRecordingClock())
    let selected = try #require(try await exact.transcript(key).first { $0.id == "remote-2" })
    try await exact.play(selected, in: key)
    expectPlayed(2400, 3600)
}
