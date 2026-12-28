import Foundation
import GRDB
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

@Test func trialRebuildsBothTracksWithoutRecognitionAndStaysOutOfMeetingReads() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    await #expect(throws: MeetingAudioError.unavailable) {
        try await store.createTrial(for: base.meetingID, mode: .offline)
    }
    try await f.queue(store).process(meeting: base.meetingID)
    try await store.assign(.new("Участник А"), to: .group(2), in: base)
    let original = try await store.transcript(base)
    let metrics = try ReviewMetrics(in: f.directory)
    let rows = try await metrics.ownerRows()
    #expect(try await store.analysisRun(base).mode == .offline)
    let audioRange = Span(735_000_000, 736_000_000)!
    let before = try await store.samples(base.meetingID, channel: .remote, range: audioRange)
    let trial = try await store.createTrial(for: base.meetingID, mode: .fast128Filtered)
    let queued = try await store.analysisRun(trial)
    #expect(queued.step == .diarization && queued.status == .queued && queued.baseRunID == base.runID)
    #expect(queued.kind == .trial && queued.mode == .fast128Filtered && queued.publication == nil)
    #expect(try await store.processingRuns().map(\.key) == [base])
    #expect(try await store.transcript(trial).isEmpty)

    let queue = ProcessingQueue(store: store, transcribe: { _, _ in
        Issue.record("A trial invoked recognition")
        throw ProcessingError.failed
    }, diarize: { _, _, mode in
        #expect(mode == .fast128Filtered)
        return SpeechActivityFilter.clip([Activity(group: 4, span: Span(735_000_000, 766_000_000)!)],
                                         to: [Span(735_000_000, 735_050_000)!, Span(765_000_000, 765_050_000)!])
    })
    try await queue.process(meeting: base.meetingID)
    #expect(try await store.analysisRun(trial).status == .queued)
    try await queue.processTrial(trial)
    let finished = try await store.analysisRun(trial)
    #expect(finished.status == .complete && (finished.reprocessingDurationUS ?? 0) > 0)
    #expect(try await store.measurements(trial).last?.stopToTextUS == nil)
    let (baseMic, baseMac, _) = try await store.analysisInputs(base)
    let (mic, mac, activity) = try await store.analysisInputs(trial)
    #expect(activity.map(\.span) == [Span(735_000_000, 735_150_000)!, Span(764_900_000, 765_150_000)!])
    #expect(try await store.samples(base.meetingID, channel: .remote, range: audioRange) == before)
    for (words, expected) in [(mic, baseMic), (mac, baseMac)] {
        #expect(!expected.isEmpty)
        #expect(words.map(\.text) == expected.map(\.text))
        #expect(words.map(\.span) == expected.map(\.span))
    }
    let rebuilt = try await store.transcript(trial)
    #expect(rebuilt.map(\.speaker) == [.me, .remote(4), .remote(4)])
    #expect(try await store.processingRuns().map(\.key) == [base])
    let selected = try #require(try await store.reviewChoices(including: trial.runID).first?.run.key)
    #expect(selected == base && selected != trial)
    let visible = try await store.review(selected)
    #expect(visible.groupNames[2]?.name == "Участник А" && visible.meeting.turns == original)
    #expect(try await store.analysisRun(for: base.meetingID).key == base)
    #expect(try await metrics.ownerRows() == rows)
}

@Test func reopeningFailsQueuedAndRunningTrialsWithoutResumingEither() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    try await f.queue(store).process(meeting: base.meetingID)
    let running = try await store.createTrial(for: base.meetingID, mode: .offline)
    let queued = try await store.createTrial(for: base.meetingID, mode: .offline)
    _ = try await store.claim(running)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory)
    for key in [queued, running] {
        let run = try await reopened.analysisRun(key)
        #expect(run.status == .failed && run.publication == nil && run.reprocessingDurationUS == nil)
        await #expect(throws: ProcessingError.failed) { try await f.queue(reopened).processTrial(key) }
    }
    #expect(try await reopened.processingRuns().map(\.key) == [base])
    #expect(try await reopened.reviewChoices().map(\.run.key) == [base])
    let fresh = try await reopened.createTrial(for: base.meetingID, mode: .offline)
    #expect(fresh != queued && fresh != running)
}

@Test func v7PreservesLegacyReviewKeysWordsAndHistoryAndOrdersPublications() async throws {
    let seed = ReviewFixture(), f = ReviewFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: seed.root); try? fm.removeItem(at: f.root) }
    try await MeetingStore.open(in: seed.directory).close()
    let backups = try fm.contentsOfDirectory(at: seed.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let v6 = try #require(backups.first { $0.lastPathComponent.hasPrefix("before-7-") })
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true)
    let url = f.root.appending(path: "localcalls.sqlite")
    try fm.copyItem(at: v6, to: url)
    let old = try DatabaseQueue(path: url.path)
    let meeting = UUID(), first = UUID(), second = UUID()
    let key = ReviewKey(meetingID: meeting, runID: first)
    try await old.write { db in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 6)
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'saved')", arguments: [meeting.uuidString])
        for id in [first, second] {
            try db.execute(sql: "INSERT INTO runs(id,meeting,status,nextStep,stoppedAt) VALUES (?,?,'complete',5,0)",
                           arguments: [id.uuidString, meeting.uuidString])
        }
        try db.execute(sql: "INSERT INTO words VALUES (?, 'remote', 0, 'вымысел', 0, 500)", arguments: [first.uuidString])
        try db.execute(sql: "INSERT INTO turns VALUES (?, 'remote-0', 'remote', 0, 500, 2, 'вымысел', 0)", arguments: [first.uuidString])
        try db.execute(sql: "INSERT INTO people VALUES ('a', ?, 'Участник А')", arguments: [meeting.uuidString])
        try db.execute(sql: "INSERT INTO assignments(run,voice,person) VALUES (?,2,'a')", arguments: [first.uuidString])
        try db.execute(sql: "INSERT INTO reviewEvents(run,kind,instant) VALUES (?,'group',1)", arguments: [first.uuidString])
    }
    try old.close()
    let store = try await MeetingStore.open(in: f.directory)
    let saved = try fm.contentsOfDirectory(at: f.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let backup = try DatabaseQueue(path: #require(saved.first { $0.lastPathComponent.hasPrefix("before-7-") }).path)
    #expect(try await backup.read { try Int.fetchOne($0, sql: "PRAGMA user_version") } == 6)
    #expect(try await backup.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM assignments") } == 1)
    let run = try await store.analysisRun(key)
    #expect(run.kind == .afterStop && run.mode == .offline && run.publication == 1 && run.baseRunID == nil)
    let latest = try await store.analysisRun(for: meeting)
    #expect(latest.id == second && latest.publication == 2)
    #expect(try await store.analysisInputs(key).1.map(\.text) == ["вымысел"])
    let review = try await store.review(key)
    #expect(review.canUndo)
    #expect(review.author(of: try #require(review.meeting.turns.first)) == "Участник А")
    #expect(try await store.disk.db.read {
        try String.fetchAll($0, sql: "SELECT kind FROM reviewEvents WHERE run=?", arguments: [first.uuidString])
    } == ["group"])

    // A publication can be newer than one created later.
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET publication=3 WHERE id=?", arguments: [first.uuidString])
    }
    #expect(try await store.analysisRun(for: meeting).key == key)
    #expect(try await store.reviewChoices().map(\.run.key) == [key])
    #expect(try await store.processingRuns().map(\.key) == [key])
    let trial = try await store.createTrial(for: meeting, mode: .offline)
    #expect(try await store.analysisRun(trial).baseRunID == first)
}
