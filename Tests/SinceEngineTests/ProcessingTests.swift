import AVFoundation
import CryptoKit
import Foundation
import GRDB
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

/// A synthetic WAV containing a distinct sample at each position modulo 997.
private func fixture(_ root: URL, seconds: Int = 2) throws -> URL {
    let file = root.appending(path: "synthetic.wav")
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(seconds * 24_000)))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.int16ChannelData?[0])
    for i in 0..<Int(buffer.frameLength) { samples[i] = Int16(i % 997) }
    let output = try AVAudioFile(forWriting: file, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
    try output.write(from: buffer)
    return file
}

private actor ModelFixture {
    var calls: [Channel] = []
    var workspaces: [URL] = []
    func recognize(_ track: AudioTrack, _ source: DerivedAudio) throws -> ([TimedWord], Int64) {
        calls.append(track.channel)
        workspaces.append(source.url.deletingLastPathComponent())
        let wav = try AVAudioFile(forReading: source.url)
        #expect(wav.fileFormat.sampleRate == 16_000)
        if track.channel == .remote && calls.filter({ $0 == .remote }).count == 1 {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: "/synthetic/private-marker"])
        }
        let tokens = track.channel == .mic ? [("облако", 3_950_000, 4_050_000)]
            : [("река", 3_950_000, 4_050_000), ("да", 4_350_000, 4_430_000)]
        let offset = source.timeline.extent.durationUS < 3_000_000 ? 3_900_000 : 0
        let words = try tokens.map { text, left, right in
            let span = try #require(source.timeline.meetingSpan(Span(Int64(left - offset), Int64(right - offset))!))
            return TimedWord(text: text, span: span)
        }
        return (words, 1024)
    }
}

@Test func retryAfterImportUsesTheOriginalRunAndOnlyTheUnfinishedTrack() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let wav = try fixture(root)
    let a = try await store.createRecording()
    for channel in [Channel.mic, .remote] {
        try await store.importWAV(wav, into: a, channel: channel, startUS: 1_000_000)
        try await store.importWAV(wav, into: a, channel: channel, startUS: 4_000_000)
    }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.analysisRun(for: a.id) }
    let stopped = try await a.waitForClose(endUS: 6_000_000)
    let parts = stopped.tracks.flatMap(\.parts)
    func hashes() throws -> [SHA256.Digest] { try parts.map { SHA256.hash(data: try Data(contentsOf: $0.file)) } }
    let initial = try hashes()
    let models = ModelFixture()
    func queue(_ storage: MeetingStore) -> ProcessingQueue {
        ProcessingQueue(store: storage, transcribe: { try await models.recognize($0, $1) }, diarize: { _, file, _ in
            let span = try #require(file.timeline.meetingSpan(Span(3_900_000, 4_050_000)!))
            return [Activity(group: 2, span: span)]
        })
    }
    let id = try await store.analysisRun(for: a.id).key
    await #expect(throws: ProcessingError.failed) { try await queue(store).process(meeting: a.id) }
    let failed = try await store.analysisRun(for: a.id)
    #expect(failed.status == .failed && failed.step == .macAudio)
    let mic = try #require(try await store.transcript(id).first)
    #expect(mic.text == "облако" && mic.speaker == .me)
    let b = try await store.createRecording()
    for channel in [Channel.mic, .remote] { try await store.importWAV(wav, into: b, channel: channel) }
    _ = try await b.waitForClose(endUS: 2_000_000)
    try await store.close()
    let reopened = try await MeetingStore.open(in: directory)
    try await queue(reopened).process(meeting: a.id)
    #expect(try await reopened.analysisRun(for: a.id).key == id)
    #expect(try await reopened.analysisRun(for: b.id).status == .queued)
    let turns = try await reopened.sourceTurns(id)
    #expect(turns.map(\.speaker) == [.me, .remote(2), .remote(2)])
    #expect(turns.map(\.text) == ["облако", "река", "да"])
    #expect(turns.map(\.overlap) == [true, true, false])
    #expect(turns.first?.id == mic.id)
    #expect(turns[1].channel == .remote && turns[1].span == Span(4_950_000, 5_050_000))
    let guesses = try await reopened.disk.db.read { db in
        try Row.fetchAll(db, sql: "SELECT guessed FROM turns WHERE run=? ORDER BY id",
                         arguments: [id.runID.uuidString]).map { $0["guessed"] as Bool? }
    }
    #expect(guesses == [nil, false, true])
    #expect(try await reopened.turnGuessesForScoring(id) == ["remote-0": false, "remote-1": true])
    let otherRun = try await reopened.analysisRun(for: b.id)
    #expect(try await reopened.turnGuessesForScoring(otherRun.key).isEmpty)
    let review = try await reopened.review(id)
    #expect(try await reopened.transcript(id) == review.meeting.turns)
    #expect(review.meeting.turns.map(\.text) == ["облако", "река да"])
    func fieldNames(_ value: Any) -> Set<String> {
        Set(Mirror(reflecting: value).children.compactMap(\.label))
    }
    #expect(fieldNames(turns[1]) == ["id", "span", "speaker", "text", "channel", "overlap"])
    #expect(fieldNames(review.meeting) == ["key", "title", "people", "turns", "groups"])
    #expect(fieldNames(review) == ["meeting", "groupNames", "voiceNames", "authors", "finished", "canUndo"])
    let answer = try #require(review.meeting.turns.last)
    try await reopened.assign(.new("Илья"), to: .group(2), in: id)
    try await reopened.assign(.new("Мария"), to: .turn(answer.id), in: id)
    try await reopened.assign(.new("Никита"), to: .group(2), in: id)
    let renamed = try await reopened.review(id)
    let macTurns = review.meeting.turns.filter { $0.channel == .remote }
    #expect(macTurns.map(renamed.author) == ["Мария"])
    try await reopened.undoAssignment(in: id)
    let restored = try await reopened.review(id)
    #expect(macTurns.map(restored.author) == ["Мария"])
    let bytes = try await reopened.samples(a.id, channel: turns[1].channel, range: turns[1].span)
    #expect(bytes == (22_800..<25_200).map { Int16($0 % 997) })
    #expect(try hashes() == initial)
    #expect(await models.calls == [.mic, .remote, .remote])
    let attempts = try await reopened.measurements(id)
    #expect(attempts.count == 2)
    #expect(attempts.allSatisfy { ($0.elapsedUS ?? 0) > 0 && $0.applicationPeakBytes > 0 && $0.workerPeakBytes == 1024 })
    #expect(attempts[0].stopToTextUS == nil)
    #expect((attempts[1].stopToTextUS ?? 0) >= attempts.compactMap(\.elapsedUS).reduce(0, +))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "AnalysisScratch").path).isEmpty)
    for workspace in await models.workspaces {
        #expect(!FileManager.default.fileExists(atPath: workspace.path))
    }
}

@Test func unreadableMacPartKeepsMicrophoneTranscript() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    let wav = try fixture(root)
    for channel in [Channel.mic, .remote] { try await store.importWAV(wav, into: writer, channel: channel) }
    let saved = try await writer.waitForClose(endUS: 2_000_000)
    let part = try #require(saved.tracks.first { $0.channel == .remote }?.parts.first)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: part.file.path)
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in
        ([TimedWord(text: "метка", span: Span(0, 300_000)!)], 512)
    }, diarize: { _, _, _ in [] })
    try await queue.process(meeting: writer.id)
    let run = try await store.analysisRun(for: writer.id)
    #expect(run.status == .complete)
    let meeting = try await store.recording(writer.id)
    let end = PCMClock.time(try PCMClock.frame(part.startUS) + Int64(part.sampleCount))
    #expect(meeting.outcome == .partial)
    #expect(meeting.tracks[1].audioGaps == [AudioGap(span: Span(part.startUS,end)!, kind: .loss, reason: .unreadable)])
    #expect(!FileManager.default.fileExists(atPath: part.file.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.disk.folder(writer.id).appending(path: "Quarantine").path).count == 1)
    let mic = try #require(try await store.transcript(run.key).first { $0.channel == .mic })
    #expect(mic.speaker == .me && mic.text == "метка")
    let fallback = try #require(try await store.transcript(run.key).first { $0.channel == .remote })
    #expect(fallback.speaker == .remote(1))
    #expect(try await store.analysisInputs(run.key).2.isEmpty)
    try await store.assign(.new("Мария"), to: .group(1), in: run.key)
    #expect(try await store.review(run.key).author(of: fallback) == "Мария")
}

private func legacyV8Meeting(in f: ReviewFixture) async throws -> ReviewKey {
    let seed = ReviewFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: seed.root) }
    try await MeetingStore.open(in: seed.directory).close()
    let backups = try fm.contentsOfDirectory(at: seed.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let v8 = try #require(backups.first { $0.lastPathComponent.hasPrefix("before-9-") })
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true)
    let url = f.root.appending(path: "localcalls.sqlite")
    try fm.copyItem(at: v8, to: url)
    let old = try DatabaseQueue(path: url.path)
    let key = ReviewKey(meetingID: UUID(), runID: UUID())
    try await old.write { db in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 8)
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'saved')", arguments: [key.meetingID.uuidString])
        try db.execute(sql: """
            INSERT INTO runs(id,meeting,status,nextStep,stoppedAt,publication) VALUES (?,?,'complete',5,0,1)
            """, arguments: [key.runID.uuidString, key.meetingID.uuidString])
        try db.execute(sql: """
            INSERT INTO words VALUES (?, 'remote', 0, 'да', 0, 100000),
                                     (?, 'remote', 1, 'лёд', 100000, 200000)
            """, arguments: [key.runID.uuidString, key.runID.uuidString])
        try db.execute(sql: """
            INSERT INTO turns VALUES (?, 'remote-0', 'remote', 0, 100000, NULL, 'да', 0),
                                     (?, 'remote-1', 'remote', 100000, 200000, 2, 'лёд', 0)
            """, arguments: [key.runID.uuidString, key.runID.uuidString])
    }
    try old.close()
    return key
}

@Test func v8MigrationKeepsLegacyTurnAndLeavesItsGuessUnavailable() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let key = try await legacyV8Meeting(in: f)
    let reopened = try await MeetingStore.open(in: f.directory)
    let before = try await reopened.review(key)
    #expect(try await reopened.turnGuessesForScoring(key).isEmpty)
    let turn = try #require(before.meeting.turns.first)
    #expect(turn.speaker == .unknown && before.author(of: turn) == "Не определён")
    #expect(before.meeting.turns.map(before.author) == ["Не определён", "Голос 2"])
    try await ProcessingQueue(store: reopened, kit: ModelKit(root: f.root)).process(meeting: key.meetingID)
    #expect(try await reopened.analysisRun(for: key.meetingID).key == key)
    #expect(try await reopened.transcript(key) == before.meeting.turns)
    #expect(try await reopened.measurements(key).isEmpty)
}

@Test(.enabled { try await installedModelsReady.value })
func installedNemotronConsumesTheDerivedWAVFromStorage() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let wav = try fixture(root)
    let end = try await store.importWAV(wav, into: recorder, channel: .remote, startUS: 1_000_000)
    let saved = try await recorder.waitForClose(endUS: end)
    let track = try #require(saved.tracks.first { $0.channel == .remote })
    let workspace = try RecognitionWorkspace(in: root)
    let derived = try #require(try await DerivedAudio.write(track: track, meeting: recorder.id, store: store, workspace: workspace))
    let model = root.appending(path: "Models/Nemotron3")
    try FileManager.default.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
    let installed = try #require(installedDirectory).root
    try FileManager.default.createSymbolicLink(at: model, withDestinationURL: installed.appending(path: "Models/Nemotron3"))
    let activity = try await LocalDiarizer(source: derived, kit: ModelKit(root: root))
        .activity(inRemoteTrack: track)
    #expect(activity.allSatisfy { (1...8).contains($0.group) && $0.span.startUS >= 1_000_000 && $0.span.endUS <= end })
}
