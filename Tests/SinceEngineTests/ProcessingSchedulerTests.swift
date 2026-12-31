import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

@MainActor
struct ProcessingSchedulerTests {
    private func record(_ store: MeetingStore) async throws -> ReviewKey {
        let writer = try await store.createRecording()
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: 100, count: 2_400), channel: channel, startUS: 0)
        }
        _ = try await writer.waitForClose(endUS: 100_000)
        return try await store.analysisRun(for: writer.id).key
    }

    private func attempts(_ store: MeetingStore) async throws -> [String] {
        try await store.disk.db.read { db in
            try String.fetchAll(db, sql: "SELECT run FROM attempts ORDER BY id")
        }
    }

    private func outcomes(_ store: MeetingStore, _ key: ReviewKey) async throws -> [String] {
        try await store.disk.db.read { db in
            try String.fetchAll(db, sql: "SELECT outcome FROM attempts WHERE run=? ORDER BY id",
                                arguments: [key.runID.uuidString])
        }
    }

    private func cancelAndJoin(_ task: Task<Void, Error>) async throws {
        task.cancel()
        try await withTestWatchdog("scheduler cancellation to join recognition") {
            do {
                try await task.value
                Issue.record("Cancelled scheduler returned normally")
            } catch is CancellationError {}
        }
    }

    enum AttemptExit: CaseIterable { case complete, failure, cancel, delete }

    @Test(arguments: AttemptExit.allCases)
    func processingOwnsOneActivityOnlyDuringAnAttempt(until exit: AttemptExit) async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let counts = OSAllocatedUnfairLock(initialState: [0, 0])
        let started = OSAllocatedUnfairLock(initialState: false)
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let queue = ProcessingQueue(store: store, activity: {
            counts.withLock { $0[0] += 1 }
            return RecordingActivity { counts.withLock { $0[1] += 1 } }
        }, transcribe: { _, _ in
            started.withLock { $0 = true }
            for await _ in hold {}
            try Task.checkCancellation()
            if exit == .failure { throw RecognitionFailure.workerFailed }
            return ([], 0)
        }, diarize: { _, _, _ in [] })
        var readEmpty = false
        var finished = false
        let scheduler = ProcessingScheduler(queue: queue, readRuns: { catalog in
            let runs = try await catalog.processingRuns()
            if runs.isEmpty { readEmpty = true }
            // The next selection happens after the queue has returned, unlike a database notification.
            finished = runs.contains { $0.status == .complete || $0.status == .failed }
            return runs
        })
        let task = Task { try await scheduler.run() }
        defer { task.cancel() }
        try await waitForTestEvent("empty queue selection") { readEmpty }
        #expect(counts.withLock { $0 } == [0, 0])
        let key = try await record(store)
        try await waitForTestEvent("recognition to start") { started.withLock { $0 } }
        #expect(counts.withLock { $0 } == [1, 0])
        switch exit {
        case .complete, .failure:
            release.finish()
            try await waitForTestEvent("selection after the attempt") { finished }
            let run = try await store.analysisRun(key)
            #expect(run.status == (exit == .complete ? .complete : .failed))
            if exit == .complete { try await queue.process(meeting: key.meetingID) }
        case .cancel:
            try await cancelAndJoin(task)
            #expect(try await outcomes(store, key) == ["interrupted"])
        case .delete:
            try await scheduler.delete(meeting: key.meetingID)
        }
        #expect(counts.withLock { $0 } == [1, 1])
    }

    @Test func restartResumesMacBeforeOlderQueuedMeetingsWithoutRepeatingMicrophone() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let first = try await record(store)
        let second = try await record(store)
        let resumed = try await record(store)
        let attempt = try await store.claim(resumed)
        try await store.save(.prepared, key: resumed, attempt: attempt, appRSS: 0, workerRSS: 0)
        try await store.checkpointMicrophone([], key: resumed, attempt: attempt, workerRSS: 0)
        try await store.save(.microphone(cleaned: nil, turns: []), key: resumed, attempt: attempt, appRSS: 0, workerRSS: 0)
        try await store.close()

        let reopened = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let run = try await reopened.analysisRun(resumed)
        try #require(run.status == .failed && run.step == .macAudio)
        let calls = OSAllocatedUnfairLock(initialState: [Channel]())
        let queue = ProcessingQueue(store: reopened, transcribe: { track, _ in
            calls.withLock { $0.append(track.channel) }
            return ([], 0)
        }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("last queued meeting to complete") {
            try await reopened.analysisRun(second).status == .complete
        }
        #expect(try await reopened.analysisRun(resumed).status == .complete)
        #expect(try await reopened.analysisRun(first).status == .complete)
        #expect(calls.withLock { $0 } == [.remote, .mic, .remote, .mic, .remote])
        #expect(try await attempts(reopened) == [resumed, resumed, first, second].map { $0.runID.uuidString })
    }

    @Test func explicitRetryGoesFirstAndNewErrorAfterInterruptionWaitsWithIntactAudio() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let queued = try await record(store)
        let retry = try await record(store)
        let interrupted = try await record(store)
        let attempt = try await store.claim(retry)
        try await store.fail(retry, attempt: attempt, appRSS: 0)
        _ = try await store.claim(interrupted)
        let tracks = try await store.recording(interrupted.meetingID).tracks
        let files = tracks.flatMap(\.parts).map(\.file)
        try #require(files.count == 2)
        let original = try files.map { try Data(contentsOf: $0) }
        try await store.close()

        let reopened = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let failOnce = OSAllocatedUnfairLock(initialState: true)
        let queue = ProcessingQueue(store: reopened, transcribe: { track, _ in
            if track.parts.first?.file == files[0], failOnce.withLock({ current in
                defer { current = false }
                return current
            }) { throw RecognitionFailure.workerFailed }
            return ([], 0)
        }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        scheduler.retry(try await reopened.analysisRun(retry))
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("ordinary work to progress past the failure") {
            try await reopened.analysisRun(queued).status == .complete
        }
        let failed = try await reopened.analysisRun(interrupted)
        #expect(failed.status == .failed)
        #expect(try await outcomes(reopened, interrupted) == ["interrupted", "failed"])
        #expect(try await attempts(reopened) == [retry, interrupted, retry, interrupted, queued].map { $0.runID.uuidString })
        #expect(try files.map { try Data(contentsOf: $0) } == original)
        scheduler.retry(failed)
        try await waitForTestEvent("manual retry to finish the original run") {
            try await reopened.analysisRun(interrupted).status == .complete
        }
        #expect(try await reopened.measurements(interrupted).count == 3)
        #expect(try files.map { try Data(contentsOf: $0) } == original)
    }

    @Test func secondConsecutiveInterruptionWaitsForRetryAndLetsTheQueueAdvance() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let repeated = try await record(store)
        let other = try await record(store)
        let queued = try await record(store)
        func interrupt(_ catalog: MeetingStore) async throws {
            let (hold, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let started = OSAllocatedUnfairLock(initialState: false)
            let queue = ProcessingQueue(store: catalog, transcribe: { _, _ in
                started.withLock { $0 = true }
                for await _ in hold {}
                try Task.checkCancellation()
                return ([], 0)
            }, diarize: { _, _, _ in [] })
            let scheduler = ProcessingScheduler(queue: queue)
            let task = Task { try await scheduler.run() }
            defer { task.cancel() }
            try await waitForTestEvent("recognition to start") { started.withLock { $0 } }
            try #require(try await catalog.analysisRun(repeated).status == .running)
            try await cancelAndJoin(task)
        }
        try await interrupt(store)
        try await store.close()

        let restarted = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        // Another run's failure must not reset this run's interruption count.
        let attempt = try await restarted.claim(other)
        try await restarted.fail(other, attempt: attempt, appRSS: 0)
        try await interrupt(restarted)
        #expect(try await outcomes(restarted, repeated) == ["interrupted", "interrupted"])
        try await restarted.close()

        let reopened = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let queue = ProcessingQueue(store: reopened, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("queued work to pass the twice-interrupted run") {
            try await reopened.analysisRun(queued).status == .complete
        }
        let failed = try await reopened.analysisRun(repeated)
        try #require(failed.status == .failed)
        #expect(try await attempts(reopened) == [repeated, other, repeated, queued].map { $0.runID.uuidString })
        scheduler.retry(failed)
        try await waitForTestEvent("explicit retry to admit the third attempt") {
            try await reopened.analysisRun(repeated).status == .complete
        }
        #expect(try await reopened.measurements(repeated).count == 3)
    }

    @Test func ordinaryFailureBreaksTheInterruptionStreakOfTheSameRun() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let key = try await record(store)
        _ = try await store.claim(key)
        try await store.close()

        let restarted = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let attempt = try await restarted.claim(key)
        try await restarted.fail(key, attempt: attempt, appRSS: 0)
        #expect(try await !restarted.analysisRun(key).canResumeAfterInterruption)
        _ = try await restarted.claim(key)
        try await restarted.close()

        let reopened = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        #expect(try await reopened.analysisRun(key).canResumeAfterInterruption)
    }

    @Test func cancellingSchedulerJoinsRecognitionAndResumesOnlyMacAfterReopen() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let key = try await record(store)
        let files = try await store.recording(key.meetingID).tracks.flatMap(\.parts).map(\.file)
        try #require(files.count == 2)
        let original = try files.map { try Data(contentsOf: $0) }
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let calls = OSAllocatedUnfairLock(initialState: [Channel]())
        func makeScheduler(for catalog: MeetingStore) -> ProcessingScheduler {
            let queue = ProcessingQueue(store: catalog, transcribe: { track, _ in
                let firstMac = calls.withLock { history in
                    defer { history.append(track.channel) }
                    return track.channel == .remote && !history.contains(.remote)
                }
                if firstMac {
                    for await _ in hold {}
                    try Task.checkCancellation()
                }
                let word = track.channel == .mic
                    ? TimedWord(text: "метка", span: Span(0, 50_000)!)
                    : TimedWord(text: "ответ", span: Span(50_000, 100_000)!)
                return ([word], 0)
            }, diarize: { _, _, _ in [] })
            return ProcessingScheduler(queue: queue)
        }
        let scheduler = makeScheduler(for: store)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("Mac recognition after microphone commit") {
            calls.withLock { $0.contains(.remote) }
        }
        try await cancelAndJoin(observation)
        let scratch = fixture.root.appending(path: "AnalysisScratch")
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        let interrupted = try await store.analysisRun(key)
        try #require(interrupted.status == .failed && interrupted.step == .macAudio)
        #expect(try await outcomes(store, key) == ["interrupted"])
        try #require(interrupted.canResumeAfterInterruption)
        #expect(try await store.measurements(key).first?.elapsedUS != nil)
        #expect(try await store.transcript(key).map(\.text) == ["метка"])
        #expect(try files.map { try Data(contentsOf: $0) } == original)

        try await store.close()
        let reopened = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let next = makeScheduler(for: reopened)
        let restarted = Task { try await next.run() }
        defer { restarted.cancel() }
        try await waitForTestEvent("a new scheduler to finish the remaining track automatically") {
            try await reopened.analysisRun(key).status == .complete
        }
        #expect(calls.withLock { $0 } == [.mic, .remote, .remote])
        #expect(try await reopened.transcript(key).map(\.text) == ["метка", "ответ"])
        #expect(try files.map { try Data(contentsOf: $0) } == original)
    }

    @Test func deletionDuringCatalogReadExcludesBothQueuedAndRetriedMeetings() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let queued = try await record(store)
        let failed = try await record(store)
        let other = try await record(store)
        let attempt = try await store.claim(failed)
        try await store.fail(failed, attempt: attempt, appRSS: 0)
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var snapshotTaken = false
        let scheduler = ProcessingScheduler(queue: queue, readRuns: { storage in
            let runs = try await storage.processingRuns()
            snapshotTaken = true
            for await _ in hold {}
            return runs
        })
        scheduler.retry(try await store.analysisRun(failed))
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("selection to be holding an outdated snapshot") { snapshotTaken }
        try await scheduler.delete(meeting: queued.meetingID) { _, id in
            #expect(id == queued.meetingID)
        }
        await #expect(throws: MeetingAudioError.diskFull) {
            try await scheduler.delete(meeting: failed.meetingID) { _, _ in throw MeetingAudioError.diskFull }
        }
        release.finish()
        try await waitForTestEvent("only the unrelated meeting to complete") {
            try await store.analysisRun(other).status == .complete
        }
        #expect(try await attempts(store) == [failed, other].map { $0.runID.uuidString })
        #expect(try await store.analysisRun(queued).status == .queued)
        #expect(try await store.analysisRun(failed).status == .failed)
    }

    @Test func deletionCancelsAndJoinsOnlyItsOwnAttemptBeforeStorageRuns() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock())
        let active = try await record(store)
        let skipped = try await record(store)
        let other = try await record(store)
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            let first = started.withLock { started in
                defer { started = true }
                return !started
            }
            if first {
                for await _ in hold {}
                cancelled.withLock { $0 = Task.isCancelled }
                try Task.checkCancellation()
            }
            return ([], 0)
        }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("recognition to start") { started.withLock { $0 } }
        try await scheduler.delete(meeting: skipped.meetingID) { _, _ in }
        #expect(try await store.analysisRun(active).status == .running)
        let removed = OSAllocatedUnfairLock(initialState: false)
        try await withTestWatchdog("deletion to cancel recognition and wait for catalog cleanup") {
            try await scheduler.delete(meeting: active.meetingID) { storage, id in
                #expect(id == active.meetingID)
                #expect(cancelled.withLock { $0 })
                let run = try await storage.analysisRun(active)
                let measurement = try await storage.measurements(active).first
                #expect(run.status == .failed)
                #expect(!run.canResumeAfterInterruption)
                #expect(measurement?.elapsedUS != nil)
                removed.withLock { $0 = true }
            }
        }
        #expect(removed.withLock { $0 })
        scheduler.retry(try await store.analysisRun(active))
        try await waitForTestEvent("remaining meeting to complete") {
            try await store.analysisRun(other).status == .complete
        }
        #expect(try await attempts(store) == [active, other].map { $0.runID.uuidString })
    }
}

extension ProcessingSchedulerTests {
    @Test func continuationNeverRunsAndExclusionJoinsActiveAttemptBeforeRebuildingInSession() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let first = try await record(store)
        let counts = OSAllocatedUnfairLock(initialState: [Int]())
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .mic else { return ([], 0) }
            counts.withLock { $0.append(track.parts.count) }
            if track.parts.count == 1 {
                for await _ in hold {}
                try Task.checkCancellation()
            }
            return ([], 0)
        }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        let runner = Task { try await scheduler.run() }
        defer { runner.cancel() }
        try await waitForTestEvent("recognition of the first part") { counts.withLock { !$0.isEmpty } }
        let writer = try await store.createRecording()
        await scheduler.exclude(meeting: writer.id)
        for channel in [Channel.mic, .remote] {
            _ = try await writer.accept(Array(repeating: 22, count: 2400), channel: channel, startUS: 0)
        }
        _ = try await writer.waitForClose(endUS: 100_000)
        try await withTestWatchdog("cancel before joining recordings") {
            await scheduler.exclude(meeting: first.meetingID)
        }
        #expect(try await store.analysisRun(first).status == .failed)
        #expect(try await store.analysisRun(for: writer.id).status == .queued)
        try await store.appendRecording(writer.id, to: first.meetingID, at: 100_000)
        let rebuilt = try await store.analysisRun(for: first.meetingID)
        scheduler.include(meeting: first.meetingID)
        try await waitForTestEvent("new combined run without restarting") {
            try await store.analysisRun(rebuilt.key).status == .complete
        }
        #expect(counts.withLock { $0 } == [1, 2])
        #expect(try await attempts(store) == [first.runID.uuidString, rebuilt.id.uuidString])
        try await cancelAndJoin(runner)
        try await store.close()
    }

    enum ImportTiming: CaseIterable { case duringTranscription, afterCatalogRead }

    @Test(arguments: ImportTiming.allCases)
    func importWhileProcessingSurvivesAnOlderCatalogRead(timing: ImportTiming) async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock(),
                                                databaseClock: SuspendingClock())
        let a = try await record(store).meetingID
        let (release, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            if timing == .duringTranscription { for await _ in release {} }
            return ([TimedWord(text: "метка", span: Span(0, 50_000)!)], 0)
        }, diarize: { _, _, _ in [] })
        var holdingSnapshot = false
        var runs: [AnalysisRun] = []
        let scheduler = ProcessingScheduler(queue: queue, readRuns: { storage in
            let snapshot = try await storage.processingRuns()
            if timing == .afterCatalogRead && !holdingSnapshot && snapshot.contains(where: { $0.key.meetingID == a && $0.status == .complete }) {
                holdingSnapshot = true
                for await _ in release { break }
            }
            return snapshot
        })
        let observation = Task {
            try await scheduler.run { event in
                if case .runs(let values) = event { runs = values }
            }
        }
        defer { observation.cancel() }
        try await waitForTestEvent("first transcription or old catalog snapshot to be held") {
            timing == .afterCatalogRead ? holdingSnapshot : runs.contains { $0.status == .running }
        }
        let b = try await record(store).meetingID
        try await waitForTestEvent("second meeting to be queued") { runs.contains { $0.key.meetingID == b && $0.status == .queued } }
        signal.finish()
        try await waitForTestEvent("second meeting to complete") { runs.contains { $0.key.meetingID == b && $0.status == .complete } }
        for meeting in [a, b] {
            let run = try await store.analysisRun(for: meeting)
            #expect(run.status == .complete)
            #expect(try await store.transcript(run.key).map(\.text) == ["метка", "метка"])
            #expect(try await store.measurements(run.key).count == 1)
        }
        try await cancelAndJoin(observation)
        try await store.close()
    }

    @Test func failedCatalogReadRecoversWithoutAnotherImport() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock(),
                                                databaseClock: SuspendingClock())
        let meeting = try await record(store).meetingID
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let retry = AsyncStream<Void>.makeStream()
        defer { retry.continuation.finish() }
        var firstRead = true
        var unavailable = false
        var runs: [AnalysisRun] = []
        let scheduler = ProcessingScheduler(queue: queue, readRuns: { storage in
            if firstRead {
                firstRead = false
                throw CocoaError(.fileReadUnknown)
            }
            for await _ in retry.stream { break }
            return try await storage.processingRuns()
        })
        let observation = Task {
            try await scheduler.run { event in
                switch event {
                case .runs(let values): runs = values
                case .catalogUnavailable(let state): unavailable = state
                case .modelFailure: break
                }
            }
        }
        defer { observation.cancel() }
        try await waitForTestEvent("failed catalog read to report unavailability") { unavailable }
        retry.continuation.finish()
        try await waitForTestEvent("catalog retry to complete the meeting") {
            !unavailable && runs.contains { $0.key.meetingID == meeting && $0.status == .complete }
        }
        try await cancelAndJoin(observation)
        try await store.close()
    }

    @Test func schedulerReportsDistinctModelAndWorkerFailures() async throws {
        let fixture = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = try await MeetingStore.open(in: fixture.directory, deadlineClock: TestRecordingClock(),
                                                databaseClock: SuspendingClock())
        let kit = ModelKit(root: URL(filePath: "/tmp").appending(path: "whispr-synthetic-" + UUID().uuidString))
        let issues = try await kit.readiness().flatMap(\.issues)
        #expect(!issues.isEmpty)
        let missing = try await record(store).meetingID
        let worker = try await record(store).meetingID
        let recording = try await store.recording(missing)
        let micFile = try #require(recording.tracks.first { $0.channel == .mic }?.parts.first?.file)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            if track.parts.first?.file == micFile {
                throw RecognitionFailure.unavailable(issues)
            }
            throw RecognitionFailure.workerFailed
        }, diarize: { _, _, _ in [] })
        var runs: [AnalysisRun] = []
        var failures: [UUID: ModelFailure] = [:]
        let scheduler = ProcessingScheduler(queue: queue)
        let observation = Task {
            try await scheduler.run { event in
                switch event {
                case .runs(let values): runs = values
                case .catalogUnavailable: break
                case .modelFailure(let id, let failure): failures[id] = failure
                }
            }
        }
        defer { observation.cancel() }
        try await waitForTestEvent("model and worker errors to reach the scheduler observer") {
            runs.count == 2 && runs.allSatisfy { $0.status == .failed && failures[$0.id] != nil }
        }
        let a = try #require(runs.first { $0.key.meetingID == missing })
        let b = try #require(runs.first { $0.key.meetingID == worker })
        #expect(failures[a.id] == .unavailable)
        #expect(failures[b.id] == .worker)
        try await cancelAndJoin(observation)
        try await store.close()
    }
}
