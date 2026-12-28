import Foundation
import GRDB
import Testing
@testable import WhisprAnalysis
@testable import WhisprCore
@testable import WhisprMeetings

@Test func publicationShowsTransferredAuthorsOnMacAudioAndPreservesBothVersionsAcrossUndoAndReopen() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    try await f.queue(store).process(meeting: base.meetingID)
    let baseTurns = try await store.transcript(base)
    let mic = try #require(baseTurns.first { $0.channel == .mic })
    let remote = try #require(baseTurns.first { $0.channel == .remote && $0.span == mic.span })
    try await store.assign(.new("Прежняя метка"), to: .group(2), in: base)
    try await store.assign(.new("Участник А"), to: .group(2), in: base)
    try await store.assign(.new("Участник Б"), to: .turn(remote.id), in: base)
    try await store.setReviewFinished(true, in: base)
    let original = try await store.review(base)
    let metrics = try ReviewMetrics(in: f.directory)
    let originalRows = try await metrics.ownerRows()

    let trial = try await store.createTrial(for: base.meetingID, mode: .offline)
    let queue = ProcessingQueue(store: store, transcribe: { _, _ in throw ProcessingError.failed }, diarize: { _, _, _ in
        [Activity(group: 4, span: Span(735_000_000, 766_000_000)!)]
    })
    try await queue.processTrial(trial)
    let before = try #require(try await store.reviewChoices().first)
    let visibleBefore = try await store.review(before.run.key)
    #expect(visibleBefore.meeting.key == base && visibleBefore.groupNames == original.groupNames)
    #expect(try await store.publishTrial(trial) == 0)
    #expect(try await store.analysisRun(trial).publication == 2)
    #expect(try await metrics.ownerRows() == originalRows)
    #expect(try await store.reviewChoices().map(\.run.key) == [trial])

    let published = try await store.review(trial)
    #expect(published.finished && !published.canUndo)
    #expect(published.groupNames[4]?.name == "Участник А")
    #expect(published.meeting.turns.map(published.author) == ["Я", "Участник Б", "Участник А"])
    #expect(published.authors.count == 1 && published.authors[mic.id] == nil)
    try await store.undoAssignment(in: trial)
    let eventCount = try await store.disk.db.read {
        try Int.fetchOne($0, sql: "SELECT count(*) FROM reviewEvents WHERE run=?", arguments: [trial.runID.uuidString])
    }
    #expect(eventCount == 0)

    try await store.assign(.new("Участник В"), to: .turn(remote.id), in: trial)
    let changes = try await store.disk.db.read { $0.totalChangesCount }
    #expect(try await store.publishTrial(trial) == 0)
    #expect(try await store.disk.db.read { $0.totalChangesCount } == changes)
    let edited = try await store.review(trial)
    #expect(edited.canUndo && edited.authors[remote.id]?.name == "Участник В")
    try await store.undoAssignment(in: trial)
    try await store.close()

    let reopened = try await MeetingStore.open(in: f.directory)
    let old = try await reopened.review(base)
    let latest = try await reopened.review(trial)
    #expect(old.meeting.turns == baseTurns && old.groupNames == original.groupNames && old.authors == original.authors)
    #expect(try await reopened.analysisRun(for: base.meetingID).key == trial)
    #expect(latest.meeting.turns == published.meeting.turns && latest.authors == published.authors)
    #expect(latest.groupNames == published.groupNames && !latest.canUndo && latest.finished)
}

@Test func publicationPreservesTheSamePersonOnTwoMatchedVoicesAfterReopening() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    let spans = [735_000_000, 735_500_000, 765_000_000].map { Span($0, $0 + 100_000)! }
    func queue(firstVoice: Int) -> ProcessingQueue {
        ProcessingQueue(store: store, transcribe: { track, _ in
            let words = track.channel == .remote ? spans.map { TimedWord(text: "Метка", span: $0) } : []
            return (words, 0)
        }, diarize: { _, _, _ in
            spans.enumerated().map { Activity(group: firstVoice + $0.offset, span: $0.element) }
        })
    }
    try await queue(firstVoice: 1).process(meeting: base.meetingID)
    try await store.assign(.new("Анна"), to: .group(1), in: base)
    let anna = try #require(try await store.review(base).groupNames[1])
    try await store.assign(.existing(anna.id), to: .group(3), in: base)
    try await store.assign(.new("Борис"), to: .group(2), in: base)
    let boris = try #require(try await store.review(base).groupNames[2])

    let trial = try await store.createTrial(for: base.meetingID, mode: .offline, cleanEcho: false)
    try await queue(firstVoice: 4).processTrial(trial)
    #expect(try await store.publishTrial(trial) == 0)
    try await store.close()

    let reopened = try await MeetingStore.open(in: f.directory)
    #expect(try await reopened.review(base).groupNames == [1: anna, 2: boris, 3: anna])
    #expect(try await reopened.review(trial).groupNames == [4: anna, 5: boris, 6: anna])
    #expect(try await reopened.publishTrial(trial) == 0)
    try await reopened.close()
}

@Test(arguments: [false, true])
func partialTransferKeepsOriginalCorrectionsAndThePublishedCount(legacyPublication: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    let attempt = try await store.claim(base)
    let words = [10, 11, 20, 21].map { start in
        TimedWord(text: "Метка", span: Span(Int64(start) * 1_000_000, Int64(start + 1) * 1_000_000)!)
    }
    func turns(_ voices: [Int]) -> [Transcript.AttributedTurn] {
        let activity = zip(words, voices).map { Activity(group: $1, span: $0.span) }
        return Transcript.attributedTurns(microphone: [], mac: words, activity: activity)
    }
    for step in [StepOutput.prepared, .microphone(cleaned: nil, turns: []), .macAudio(words), .activity([]), .turns(turns([1, 1, 1, 1]))] {
        try await store.save(step, key: base, attempt: attempt, appRSS: 0, workerRSS: 0)
    }
    try await store.assign(.new("Б"), to: .turn("remote-0"), in: base)
    try await store.assign(.new("В"), to: .turn("remote-2"), in: base)
    let trial = try await store.createTrial(for: base.meetingID, mode: .offline, cleanEcho: false)
    let trialAttempt = try await store.claim(trial)
    for step in [StepOutput.activity([]), .turns(turns([1, 2, 3, 3]))] {
        try await store.save(step, key: trial, attempt: trialAttempt, appRSS: 0, workerRSS: 0)
    }

    #expect(try await store.publishTrial(trial) == 1)
    let expectedCount = legacyPublication ? 0 : 1
    if legacyPublication {
        // Earlier versions stored zero for this same partial transfer.
        try await store.disk.db.write {
            try $0.execute(sql: "UPDATE runs SET untransferred=0 WHERE id=?", arguments: [trial.runID.uuidString])
        }
    }
    func expectStoredCount(_ catalog: MeetingStore) async throws {
        let changes = try await catalog.disk.db.read { $0.totalChangesCount }
        #expect(try await catalog.publishTrial(trial) == expectedCount)
        #expect(try await catalog.disk.db.read { $0.totalChangesCount } == changes)
    }
    try await expectStoredCount(store)
    try await store.close()

    let reopened = try await MeetingStore.open(in: f.directory)
    try await expectStoredCount(reopened)
    let old = try await reopened.review(base)
    #expect(old.authors.mapValues(\.name) == ["remote-0": "Б", "remote-2": "В"])
    let visible = try await reopened.review(trial)
    #expect(visible.meeting.turns.map(visible.author) == ["Голос 1", "Голос 2", "В"])
    try await reopened.close()
}

@Test func publicationRollsBackInterruptedWritesAndRefusesStaleOrUnfinishedTrials() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let base = try await f.record(store)
    try await f.queue(store).process(meeting: base.meetingID)
    try await store.assign(.new("Участник А"), to: .group(2), in: base)
    let first = try await store.createTrial(for: base.meetingID, mode: .offline)
    let sibling = try await store.createTrial(for: base.meetingID, mode: .offline)
    let initial = try await store.disk.db.read { $0.totalChangesCount }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.publishTrial(first) }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.publishTrial(base) }
    #expect(try await store.disk.db.read { $0.totalChangesCount } == initial)
    try await f.queue(store).processTrial(first)
    try await f.queue(store).processTrial(sibling)
    try await store.disk.db.write {
        try $0.execute(sql: """
            CREATE TEMP TRIGGER interrupt BEFORE UPDATE OF publication ON runs
            WHEN EXISTS(SELECT 1 FROM assignments WHERE run=NEW.id AND transferred)
            BEGIN SELECT RAISE(ABORT,'synthetic interruption'); END
            """)
    }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.publishTrial(first) }
    #expect(try await store.analysisRun(for: base.meetingID).key == base)
    #expect(try await store.analysisRun(first).publication == nil)
    #expect(try await store.review(first).groupNames.isEmpty)
    try await store.disk.db.write { try $0.execute(sql: "DROP TRIGGER interrupt") }
    #expect(try await store.publishTrial(first) == 0)

    let changes = try await store.disk.db.read { $0.totalChangesCount }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.publishTrial(sibling) }
    #expect(try await store.disk.db.read { $0.totalChangesCount } == changes)
    #expect(try await store.analysisRun(sibling).publication == nil)
    #expect(try await store.review(sibling).groupNames.isEmpty)
    #expect(try await store.analysisRun(for: base.meetingID).key == first)
}

@Test func publicationMetricsIncludeManualReviewOfPublishedVersionsAndKeepOriginalProcessingMeasurements() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let metrics = try ReviewMetrics(in: f.directory)
    for _ in 0..<2 {
        let base = try await f.record(store)
        try await f.queue(store).process(meeting: base.meetingID)
        try await store.assign(.new("Участник А"), to: .group(2), in: base)
        let trial = try await store.createTrial(for: base.meetingID, mode: .offline)
        try await f.queue(store).processTrial(trial)
        try await store.publishTrial(trial)
        let session = try await store.openTranscript(trial)
        try await store.assign(.new("Участник Б"), to: .group(2), in: trial)
        try await store.undoAssignment(in: trial)
        try await store.closeTranscript(session)
        try await store.disk.db.write {
            try $0.execute(sql: "UPDATE reviewEvents SET instant=CASE kind WHEN 'opened' THEN 1 ELSE 11 END WHERE session=?",
                           arguments: [session.uuidString])
        }
    }

    let rows = try await metrics.ownerRows()
    #expect(rows.count == 2)
    for row in rows {
        #expect(row[2] > 0 && row[4] == 2048)
        #expect(row[5] == 10 * 3600.0 / 766)
        #expect(row[6] == 3 * 3600.0 / 766)
    }
    let summary = try await metrics.summary(meetings: [1, 2])
    #expect(summary[5] == 20 * 3600.0 / 1532)
    #expect(summary[6] == 6 * 3600.0 / 1532)
}
