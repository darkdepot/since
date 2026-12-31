import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

private enum Scenario: CaseIterable, Sendable {
    case clean, gap, empty, quietEmpty, quietOff, quietFallback, noEcho, cleanerFails, recognitionFails, missingModel, disabled

    var marked: Bool { [.clean, .gap, .empty, .quietEmpty, .quietOff, .noEcho].contains(self) }
}

private func syntheticRecording(_ store: MeetingStore, gap: Bool, quietRemote: Bool = false) async throws -> ReviewKey {
    let writer = try await store.createRecording()
    for channel in [Channel.mic, .remote] {
        let first = channel == .mic ? 2 : 0
        for second in first..<6 {
            let start = Int64(second) * 1_000_000
            if second == 3 && gap {
                _ = try await writer.recordGap(Span(start, start + 1_000_000)!, channel: channel, kind: .loss, reason: .noPackets)
            } else {
                let samples: [Int16] = if channel == .mic {
                    (0..<24_000).map { Int16(sin(Double($0) * 2.0 * .pi * 500.0 / 24_000.0) * 512.0) }
                } else {
                    Array(repeating: quietRemote ? 0 : 37, count: 24_000)
                }
                try await writer.requireAccepted(samples, channel: channel, startUS: start)
            }
            try await writer.requireCheckpoint(channel, atLeast: start + 1_000_000)
        }
    }
    _ = try await writer.waitForClose(endUS: 6_000_000)
    try Data("""
        {"positionUS":1000000,"reason":"noPackets"}
        {"positionUS":2000000,"reason":"defaultOutput"}
        {"positionUS":4000000,"reason":"sampleRate"}
        {"positionUS":8000000,"reason":"defaultOutput"}
        """.utf8)
        .write(to: writer.directory.appending(path: "mac-rebuilds.jsonl"))
    return try await store.analysisRun(for: writer.id).key
}

@Test func cleanedRecognitionDropsSubstepResidueAtMeetingTime() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    // Mac-only, followed by a microphone pulse in the middle of the recording.
    var mic = [Int16](repeating: 0, count: 24_000)
    mic.replaceSubrange(12_000..<18_000, with: repeatElement(8192, count: 6000))
    for (channel, samples) in [(Channel.mic, mic), (.remote, [Int16](repeating: 512, count: 24_000))] {
        try await writer.requireAccepted(samples, channel: channel, startUS: 0)
        try await writer.requireCheckpoint(channel, atLeast: 1_000_000)
    }
    _ = try await writer.waitForClose(endUS: 1_000_000)
    let interval = Span(550_000, 650_000)!
    let step: Float = 1 / 32_768
    let queue = ProcessingQueue(store: store, makeCleaner: {
        EchoCleaner { samples, _ in
            samples.enumerated().map { index, sample in
                sample + (index.isMultiple(of: 2) ? 0.49 : -0.49) * step
            }
        }
    }, transcribe: { track, source in
        guard track.channel == .mic, source.url.lastPathComponent != "mic.wav" else { return ([], 0) }
        let input = try GigaAMAudio.Input(file: source.url)
        #expect(input.count == 16_000)
        #expect(source.timeline.extent == Span(0, 1_000_000))
        #expect(try Array(input.read(1600..<1602)) == [0, 0])
        #expect(try Array(input.read(9600..<9602)) == [0.25, 0.25])
        let span = try #require(source.timeline.meetingSpan(interval))
        return ([TimedWord(text: "A", span: span)], 0)
    }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: writer.id)
    let key = try await store.analysisRun(for: writer.id).key
    #expect(try await store.microphoneCopy(key).map(\.span) == [interval])
}

@Test(arguments: Scenario.allCases) private func newMeetingKeepsRawAudioAndBuildsMeFromCommittedMicrophone(_ scenario: Scenario) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await syntheticRecording(store, gap: scenario == .gap,
                                           quietRemote: [.quietEmpty, .quietOff, .quietFallback].contains(scenario))
    let parts = try await store.recording(key.meetingID).tracks.flatMap(\.parts)
    let originalAudio = try parts.map { try Data(contentsOf: $0.file) }
    let factory: @Sendable () throws -> EchoCleaner = {
        if scenario == .missingModel { return try EchoCleaner(kit: ModelKit(root: f.root)) }
        return EchoCleaner { mic, _ in
            if scenario == .cleanerFails || scenario == .quietFallback { throw ProcessingError.failed }
            return mic
        }
    }
    let queue = ProcessingQueue(store: store, makeCleaner: scenario == .disabled ? nil : factory, quietMic: scenario != .quietOff, transcribe: { track, source in
        let cleaned = track.channel == .mic && source.url.lastPathComponent != "mic.wav"
        if cleaned && scenario == .recognitionFails { throw ProcessingError.failed }
        if cleaned && [Scenario.empty, .quietEmpty].contains(scenario) { return ([], 12) }
        var tokens: [(String, Int64)] = [("парус", 2_000_000), ("да", 5_000_000)]
        if scenario == .noEcho && track.channel == .remote { tokens = [("река", 3_000_000)] }
        if cleaned && scenario != .noEcho { tokens.removeFirst() }
        return (try tokens.map { text, time in
            // The raw file starts two seconds into the meeting; the copy starts at zero.
            let offset: Int64 = !cleaned && track.channel == .mic ? 2_000_000 : 0
            let relative = Span(time - offset, time - offset + 100_000)!
            return TimedWord(text: text, span: try #require(source.timeline.meetingSpan(relative)))
        }, 12)
    }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: key.meetingID)
    let run = try await store.analysisRun(key)
    #expect(run.status == .complete && run.rawMicSaved)
    #expect(run.echo == (scenario.marked ? EchoProcessing.marker(quietMic: scenario != .quietOff) : nil))
    let raw = try await store.rawMicrophone(key)
    #expect(raw.map(\.text) == ["парус", "да"])
    let (selected, remote, _) = try await store.analysisInputs(key)
    let expected = scenario == .empty ? [] : ([Scenario.clean, .gap, .quietOff].contains(scenario) ? ["да"] : ["парус", "да"])
    let copied = try await store.microphoneCopy(key)
    let expectedCopy = !scenario.marked || [.empty, .quietEmpty].contains(scenario) ? [] : (scenario == .noEcho ? ["парус", "да"] : ["да"])
    #expect(copied.map(\.text) == expectedCopy)
    #expect(selected.map(\.text) == expected)
    #expect(remote.map(\.text) == (scenario == .noEcho ? ["река"] : ["парус", "да"]))
    let turns = try await store.transcript(key)
    let me = turns.filter { $0.speaker == .me }
    #expect(me.map(\.text) == expected)
    #expect(me.allSatisfy { $0.channel == .mic && $0.overlap == (scenario != .noEcho) })
    if let last = me.last { #expect(last.span.startUS == 5_000_000) }
    #expect(turns.filter { $0.channel == .remote }.map(\.overlap) == remote.map { expected.contains($0.text) })
    #expect(try parts.map { try Data(contentsOf: $0.file) } == originalAudio)

    func alignment(_ run: ReviewKey) async throws -> [[Int64]] {
        try await store.disk.db.read { db in
            try Row.fetchAll(db, sql: "SELECT startUS,leadUS,measured FROM echoParts WHERE run=? ORDER BY startUS",
                             arguments: [run.runID.uuidString]).map { [$0["startUS"], $0["leadUS"], $0["measured"]] }
        }
    }
    let expectedParts: [[Int64]] = [[0, 40_000, 0], [2_000_000, 40_000, 0], [4_000_000, 40_000, 0]]
    #expect(try await alignment(key) == ([Scenario.disabled, .missingModel].contains(scenario) ? [] : expectedParts))
    if scenario.marked {
        let trial = try await store.createTrial(for: key.meetingID, mode: .offline, cleanEcho: true, quietMic: scenario != .quietOff)
        #expect(try await alignment(trial) == expectedParts)
        #expect(try await store.analysisRun(trial).step == .diarization)
        let trialQueue = ProcessingQueue(store: store, transcribe: { _, _ in
            Issue.record("Inherited words must bypass recognition")
            throw ProcessingError.failed
        }, diarize: { _, _, _ in [] })
        try await trialQueue.processTrial(trial)
        #expect(try await store.analysisRun(trial).echo == run.echo)
        #expect(try await store.microphoneCopy(trial).map(\.text) == expectedCopy)
        #expect(try await store.analysisInputs(trial).0.map(\.text) == expected)
        #expect(try await store.rawMicrophone(trial).map(\.text) == raw.map(\.text))
    }
}

@Test(arguments: [false, true]) func comparisonTrialsInheritMicrophoneWordsWithoutRecognition(cleanedBase: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await syntheticRecording(store, gap: false)
    let cleaner: @Sendable () -> EchoCleaner = { EchoCleaner { mic, _ in mic } }
    let raw = TimedWord(text: "парус", span: Span(2_000_000, 2_100_000)!)
    let clean = TimedWord(text: "река", span: Span(3_000_000, 3_100_000)!)
    let baseQueue = ProcessingQueue(store: store, makeCleaner: cleanedBase ? cleaner : nil, transcribe: { _, source in
        (source.url.lastPathComponent == "mic.wav" ? [raw] : [clean], 0)
    }, diarize: { _, _, _ in [] })
    try await baseQueue.process(meeting: base.meetingID)
    let baseRun = try await store.analysisRun(base)
    let words = try await store.analysisInputs(base).0
    #expect(baseRun.echo == (cleanedBase ? EchoProcessing.marker : nil))
    #expect(words.map(\.text) == [cleanedBase ? clean.text : raw.text])

    let calls = OSAllocatedUnfairLock(initialState: 0)
    let queue = ProcessingQueue(store: store, makeCleaner: cleaner, transcribe: { _, _ in
        calls.withLock { $0 += 1 }
        return ([clean], 0)
    }, diarize: { _, _, _ in [] })
    for mode in DiarizationMode.allCases {
        let trial = try await store.createTrial(for: base.meetingID, mode: mode)
        #expect(try await store.analysisRun(trial).step == .diarization)
        try await queue.processTrial(trial)
        let finished = try await store.analysisRun(trial)
        #expect(finished.status == .complete && finished.echo == baseRun.echo)
        #expect((finished.reprocessingDurationUS ?? 0) > 0)
        let inherited = try await store.analysisInputs(trial).0
        #expect(inherited.map(\.text) == words.map(\.text))
        #expect(inherited.map(\.span) == words.map(\.span))
    }
    #expect(calls.withLock { $0 } == 0)
}

@Test(arguments: [true, false]) func rawCheckpointSurvivesInterruptedMicrophoneStep(reopen: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await syntheticRecording(store, gap: false)
    let attempt = try await store.claim(key)
    try await store.save(.prepared, key: key, attempt: attempt, appRSS: 0, workerRSS: 0)
    let raw = [TimedWord(text: "исходник", span: Span(2_000_000, 2_100_000)!)]
    try await store.checkpointMicrophone(raw, key: key, attempt: attempt, workerRSS: 5)
    if reopen {
        try await store.close()
        store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    } else { try await store.fail(key, attempt: attempt, appRSS: 0) }
    let queue = ProcessingQueue(store: store, makeCleaner: { EchoCleaner { mic, _ in mic } }, transcribe: { track, file in
        #expect(file.url.lastPathComponent != "mic.wav")
        return ([], 0)
    }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: key.meetingID)
    #expect(try await store.analysisRun(key).echo == EchoProcessing.marker)
    #expect(try await store.rawMicrophone(key).map(\.text) == ["исходник"])
    #expect(try await store.transcript(key).isEmpty)
}

@Test func defaultCleanupUsesOnlyTheRecognizedCopy() {
    #expect(EchoProcessing.enabled)
    #expect(!EchoProcessing.quietMic)
    #expect(EchoProcessing.marker == "localvqe-v1.2-256ms lead=per-output-v1 pcm=s16 gate=-60db phrases=3 linear=v1 silent-words=-60db")
}

@Test func migrationFromNinePreservesLegacyRawWordsWithoutEcho() async throws {
    let seed = ReviewFixture(), f = ReviewFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: seed.root); try? fm.removeItem(at: f.root) }
    try await MeetingStore.open(in: seed.directory, deadlineClock: TestRecordingClock()).close()
    let backups = try fm.contentsOfDirectory(at: seed.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let v9 = try #require(backups.first { $0.lastPathComponent.hasPrefix("before-10-") })
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true)
    let file = f.root.appending(path: "localcalls.sqlite")
    try fm.copyItem(at: v9, to: file)
    let old = try DatabaseQueue(path: file.path)
    let key = ReviewKey(meetingID: UUID(), runID: UUID())
    try await old.write { db in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 9)
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'saved')", arguments: [key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt,nextStep,status,publication) VALUES (?,?,0,5,'complete',1)",
                       arguments: [key.runID.uuidString, key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO words VALUES (?, 'mic', 0, 'снег', 0, 500)", arguments: [key.runID.uuidString])
    }
    try old.close()
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let run = try await store.analysisRun(key)
    #expect(run.echo == nil && run.rawMicSaved)
    #expect(try await store.analysisInputs(key).0.map(\.text) == ["снег"])
}

@Test private func echoOverlapsRemoteRecognitionAndReleasesBeforeCleanMicrophone() async throws {
    final class EchoLifetime: Sendable {
        let released: OSAllocatedUnfairLock<Bool>
        init(_ released: OSAllocatedUnfairLock<Bool>) { self.released = released }
        deinit { released.withLock { $0 = true } }
    }
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await syntheticRecording(store, gap: false)
    let echoStarted = AsyncStream<Void>.makeStream()
    let remoteStarted = AsyncStream<Void>.makeStream()
    let released = OSAllocatedUnfairLock(initialState: false)
    let queue = ProcessingQueue(store: store, makeCleaner: {
        let lifetime = EchoLifetime(released)
        return EchoCleaner { mic, _ in
            echoStarted.continuation.finish()
            try await withTestWatchdog("remote recognition to overlap echo cleanup") {
                for await _ in remoteStarted.stream {}
            }
            return withExtendedLifetime(lifetime) { mic }
        }
    }, transcribe: { track, file in
        if track.channel == .remote {
            #expect(try await store.analysisRun(key).rawMicSaved)
            remoteStarted.continuation.finish()
            try await withTestWatchdog("echo cleanup to overlap remote recognition") {
                for await _ in echoStarted.stream {}
            }
            throw ProcessingError.failed
        }
        if file.url.lastPathComponent != "mic.wav" { #expect(released.withLock { $0 }) }
        return ([TimedWord(text: "вымысел", span: Span(2_000_000, 2_200_000)!)], 0)
    }, diarize: { _, _, _ in [] })
    await #expect(throws: ProcessingError.failed) { try await queue.process(meeting: key.meetingID) }
    let run = try await store.analysisRun(key)
    #expect(run.step == .macAudio && run.status == .failed && run.echo == EchoProcessing.marker)
    #expect(try await store.analysisInputs(key).0.map(\.text) == ["вымысел"])
    try await store.close()
}

@Test(arguments: ["localvqe-v1.2-256ms lead=0", EchoProcessing.marker, "future-cleaner", ""])
func publicationChecksInheritedMarkerForPresence(marker: String) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await syntheticRecording(store, gap: false)
    try await f.queue(store).process(meeting: base.meetingID)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET echo=? WHERE id=?", arguments: [marker, base.runID.uuidString])
    }
    let trial = try await store.createTrial(for: base.meetingID, mode: .offline)
    try await f.queue(store).processTrial(trial)
    #expect(try await store.analysisRun(trial).echo == marker)
    if marker.isEmpty {
        await #expect(throws: MeetingAudioError.unavailable) { try await store.publishTrial(trial, requireEcho: true) }
    } else { try await store.publishTrial(trial, requireEcho: true) }
    #expect(try await store.analysisRun(for: base.meetingID).key == (marker.isEmpty ? base : trial))
}

@Test func processingQueueStoresMeasuredLeadsOnBothSidesOfAnOutputSwitch() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    var seed: UInt32 = 41
    let remote: [Int16] = (0..<40 * 24_000).map { _ in
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Int16(truncatingIfNeeded: seed >> 16) / 2
    }
    for second in 0..<40 {
        let range = second * 24_000..<(second + 1) * 24_000
        let side = second < 20 ? 0..<480_000 : 480_000..<remote.count
        let mic = range.map { frame -> Int16 in
            let source = frame - (second < 20 ? 12_000 : -7200)
            return side.contains(source) ? remote[source] : 0
        }
        for (channel, samples) in [(Channel.mic, mic), (.remote, Array(remote[range]))] {
            try await writer.requireAccepted(samples, channel: channel, startUS: Int64(second) * 1_000_000)
            try await writer.requireCheckpoint(channel, atLeast: Int64(second + 1) * 1_000_000)
        }
    }
    _ = try await writer.waitForClose(endUS: 40_000_000)
    try Data("""
        {"positionUS":9000000,"reason":"noPackets"}
        {"positionUS":20000000,"reason":"defaultOutput"}
        """.utf8).write(to: writer.directory.appending(path: "mac-rebuilds.jsonl"))
    let queue = ProcessingQueue(store: store, makeCleaner: { EchoCleaner { mic, _ in mic } },
                                transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: writer.id)
    let original = try await store.analysisRun(for: writer.id)
    #expect(original.echo == EchoProcessing.marker)
    let trial = try await store.createTrial(for: writer.id, mode: .offline, cleanEcho: true)
    try await queue.processTrial(trial)
    for key in [original.key, trial] {
        try await store.disk.db.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT startUS,leadUS,measured FROM echoParts WHERE run=? ORDER BY startUS",
                                        arguments: [key.runID.uuidString])
            #expect(rows.map { $0["startUS"] as Int64 } == [0, 20_000_000])
            #expect(rows.map { $0["leadUS"] as Int64 } == [-460_000, 340_000])
            #expect(rows.map { $0["measured"] as Bool } == [true, true])
        }
    }
    try await store.close()
}

@Test func switchedSummaryAttributesCrossBoundaryMatchesToTheRemoteWord() throws {
    func word(_ text: String, _ time: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(time, time + 100)!)
    }
    let remote = [word("река", 10), word("ветер", 2_000_000), word("снег", 3_000_000), word(".", 100)]
    let counts = EchoWordCounts(raw: [], remote: remote, cleaned: [word("река", 1_100_000), word("снег", 3_000_000)],
                                switchUS: 1_000_000)
    let split = try #require(counts.split)
    #expect(split.before.duplicates == 1 && split.before.remoteWords == 1 && split.before.share == 1)
    #expect(split.after.duplicates == 1 && split.after.remoteWords == 2 && split.after.share == 0.5)
    #expect(split.whole.duplicates == 2 && split.whole.remoteWords == 3 && split.whole.share == 2.0 / 3)
    let silence = EchoWordCounts(raw: [], remote: remote, cleaned: [], switchUS: 4_000_000)
    #expect(silence.split?.after.remoteWords == 0 && silence.split?.after.share == nil)
}

@Test(arguments: [false, true])
func processingRemovesRepeatedRemotePhraseFromOwnerTurnsWhilePreservingRawCopyAndAudio(cleaningFails: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await syntheticRecording(store, gap: false)
    let parts = try await store.recording(key.meetingID).tracks.flatMap(\.parts)
    let originalAudio = try parts.map { try Data(contentsOf: $0.file) }

    func w(_ text: String, _ startUS: Int64, _ endUS: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(startUS, endUS)!)
    }
    let ownerBefore = w("слушаю", 2_000_000, 2_100_000)
    let echoPhrase = [
        w("Тёплый,", 2_300_000, 2_450_000),
        w("синий", 2_500_000, 2_650_000),
        w("парус!", 2_700_000, 2_850_000)
    ]
    let ownerAfter = w("хорошо", 3_100_000, 3_250_000)
    let remoteWords = [
        w("теплый", 2_320_000, 2_460_000),
        w("синий", 2_520_000, 2_660_000),
        w("парус", 2_720_000, 2_860_000)
    ]
    let micWords = [ownerBefore] + echoPhrase + [ownerAfter]

    let queue = ProcessingQueue(store: store, makeCleaner: {
        EchoCleaner { mic, _ in
            if cleaningFails { throw ProcessingError.failed }
            return mic
        }
    }, transcribe: { track, _ in
        (track.channel == .remote ? remoteWords : micWords, 0)
    }, diarize: { _, _, _ in [Activity(group: 1, span: Span(2_300_000, 2_900_000)!)] })
    try await queue.process(meeting: key.meetingID)

    let run = try await store.analysisRun(key)
    #expect(run.status == .complete)
    #expect(run.echo == (cleaningFails ? nil : EchoProcessing.marker))

    // AC1 + AC3 + AC4: repeated 3-word phrase is gone from owner turns/lines, owner words remain intact.
    let turns = try await store.transcript(key)
    let meTurns = turns.filter { $0.channel == .mic }
    #expect(meTurns.map(\.text) == ["слушаю", "хорошо"])
    #expect(meTurns.map(\.span) == [ownerBefore.span, ownerAfter.span])
    let sourceMe = try await store.sourceTurns(key).filter { $0.channel == .mic }
    #expect(sourceMe.map(\.text) == ["слушаю", "хорошо"])
    let reviewMe = try await store.review(key).meeting.turns.filter { $0.channel == .mic }
    #expect(reviewMe.map(\.text) == ["слушаю", "хорошо"])

    // AC5: saved raw `mic`, `micCopy` and recorded audio are preserved unchanged.
    #expect(try await store.rawMicrophone(key).map(\.text) == micWords.map(\.text))
    #expect(try await store.rawMicrophone(key).map(\.span) == micWords.map(\.span))
    let expectedCopy = cleaningFails ? [] : micWords.map(\.text)
    #expect(try await store.microphoneCopy(key).map(\.text) == expectedCopy)
    #expect(try parts.map { try Data(contentsOf: $0.file) } == originalAudio)
    try await store.close()
}

@Test func legacyPerOutputMarkerReprocessesMicrophoneAndAppliesFix() async throws {
    let oldMarker = "localvqe-v1.2-256ms lead=per-output-v1 pcm=s16 gate=-60db phrases=3"
    #expect(EchoProcessing.marker != oldMarker)
    #expect(EchoProcessing.needsMicrophoneCleanup(oldMarker))
    #expect(EchoProcessing.needsMicrophoneCleanup("localvqe-v1.2-256ms lead=per-output-v1 pcm=s16"))
    #expect(!EchoProcessing.needsMicrophoneCleanup(EchoProcessing.marker))

    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await syntheticRecording(store, gap: false)
    func w(_ text: String, _ startUS: Int64, _ endUS: Int64) -> TimedWord {
        TimedWord(text: text, span: Span(startUS, endUS)!)
    }
    let echoPhrase = [
        w("тихий", 2_300_000, 2_450_000),
        w("снежный", 2_500_000, 2_650_000),
        w("берег", 2_700_000, 2_850_000)
    ]
    let owner = w("верно", 3_100_000, 3_250_000)
    let baseQueue = ProcessingQueue(store: store, makeCleaner: { EchoCleaner { mic, _ in mic } }, transcribe: { track, _ in
        (track.channel == .remote ? echoPhrase : echoPhrase + [owner], 0)
    }, diarize: { _, _, _ in [] })
    try await baseQueue.process(meeting: base.meetingID)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET echo=? WHERE id=?", arguments: [oldMarker, base.runID.uuidString])
    }

    let trial = try await store.createTrial(for: base.meetingID, mode: .offline, cleanEcho: true)
    let queued = try await store.analysisRun(trial)
    #expect(queued.step == .microphone && queued.echo == nil)

    let cleanCalls = OSAllocatedUnfairLock(initialState: 0)
    let trialQueue = ProcessingQueue(store: store, makeCleaner: {
        EchoCleaner { mic, _ in
            cleanCalls.withLock { $0 += 1 }
            return mic
        }
    }, transcribe: { track, _ in
        #expect(track.channel == .mic)
        return (echoPhrase + [owner], 0)
    }, diarize: { _, _, _ in [] })
    try await trialQueue.processTrial(trial)

    let completed = try await store.analysisRun(trial)
    #expect(completed.status == .complete && completed.echo == EchoProcessing.marker)
    #expect(cleanCalls.withLock { $0 } > 0)
    let meTurns = try await store.transcript(trial).filter { $0.channel == .mic }
    #expect(meTurns.map(\.text) == ["верно"])
    #expect(meTurns.map(\.span) == [owner.span])
    // Splitting a meeting whose leading 3 mic words were filtered (first mic turn is mic-3) must succeed.
    let split = try await store.splitAnalysis(base.meetingID, at: 3_000_000)
    let leftKey = try await store.analysisRun(for: base.meetingID).key
    let rightKey = try await store.analysisRun(for: split.meetingID).key
    #expect(try await store.transcript(leftKey).filter { $0.channel == .mic }.isEmpty)
    #expect(try await store.transcript(rightKey).filter { $0.channel == .mic }.map(\.text) == ["верно"])
    try await store.close()
}

@Test func processingDropsSilentWordsFromCleanedCopyWhileKeepingRawWordsAndOpeningLegacyMeetings() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await syntheticRecording(store, gap: false)
    // syntheticRecording has mic silence on [0, 2s) and audible tone on [2s, 6s).
    let silentHallucination = TimedWord(text: "мм", span: Span(300_000, 450_000)!)
    let nearBoundary = TimedWord(text: "рядом", span: Span(1_850_000, 1_920_000)!)
    let spoken = TimedWord(text: "слышу", span: Span(2_500_000, 2_700_000)!)
    let allWords = [silentHallucination, nearBoundary, spoken]

    let queue = ProcessingQueue(store: store, makeCleaner: { EchoCleaner { mic, _ in mic } }, transcribe: { track, _ in
        (track.channel == .mic ? allWords : [], 0)
    }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: key.meetingID)

    let run = try await store.analysisRun(key)
    #expect(run.status == .complete && run.echo == EchoProcessing.marker)
    // Cleaned copy and owner turns drop the hallucinated word on silence, while keeping near-boundary and spoken words.
    #expect(try await store.microphoneCopy(key).map(\.text) == ["рядом", "слышу"])
    #expect(try await store.transcript(key).filter { $0.channel == .mic }.map(\.text) == ["рядом слышу"])
    // Raw microphone words are preserved completely unchanged.
    #expect(try await store.rawMicrophone(key).map(\.text) == ["мм", "рядом", "слышу"])

    // Meetings saved with previous markers reopen and read cleanly without automatic reprocessing.
    let legacyMarker = "localvqe-v1.2-256ms lead=per-output-v1 pcm=s16 gate=-60db phrases=3"
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET echo=? WHERE id=?", arguments: [legacyMarker, key.runID.uuidString])
    }
    try await store.close()

    let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let reopenedRun = try await reopened.analysisRun(for: key.meetingID)
    #expect(reopenedRun.status == .complete && reopenedRun.echo == legacyMarker)
    #expect(try await reopened.review(reopenedRun.key).meeting.turns.filter { $0.channel == .mic }.map(\.text) == ["рядом слышу"])
    try await reopened.close()
}
