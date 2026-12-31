import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

@MainActor
struct MeetingDeletionTests {
    @Test func recordingRefusalLeavesAudioWritableAndEligibleForProcessing() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let scheduler = ProcessingScheduler(queue: f.queue(store))
        let writer = try await store.createRecording()
        _ = try await writer.accept([11, 12, 13], channel: .mic, startUS: 0)
        await #expect(throws: MeetingAudioError.recordingInProgress) {
            try await scheduler.delete(meeting: writer.id)
        }
        #expect(MeetingAudioError.recordingInProgress.localizedDescription.contains("остановите запись"))
        #expect(try await store.recording(writer.id).outcome == .recording)
        #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM deletedMeetings") } == 0)
        _ = try await writer.accept([14, 15, 16], channel: .mic, startUS: 125)
        _ = try await writer.waitForClose(endUS: 250)
        #expect(try await store.samples(writer.id, channel: .mic, range: Span(0, 250)!) == [11, 12, 13, 14, 15, 16])
        let other = try await f.record(store)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("both recordings to leave the queue") {
            try await store.analysisRun(other).status == .complete
        }
        #expect(try await store.analysisRun(for: writer.id).status == .complete)
    }

    @Test func removesAllVersionsAndAudioFromCatalogAndMigrationCopiesOnlyForSelectedMeeting() async throws {
        let f = ReviewFixture()
        let files = FileManager.default
        defer { try? files.removeItem(at: f.root) }
        let seed = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await f.record(seed)
        let other = try await f.record(seed)
        for run in [key, other] {
            try await f.queue(seed).process(meeting: run.meetingID)
            try await seed.assign(.new("Участник"), to: .group(2), in: run, externalID: "same")
            _ = try await seed.pinReference(.id(run.meetingID), reviewed: [Span(0, 766_000_000)!],
                                            replace: false, synthetic: true)
        }
        let trial = try await seed.createTrial(for: key.meetingID, mode: .offline)
        let kept = try await seed.recording(other.meetingID).tracks.flatMap(\.parts).map(\.file)
        let original = try kept.map { try Data(contentsOf: $0) }
        let id = key.meetingID.uuidString
        try await seed.disk.db.write { db in
            try db.execute(sql: "INSERT INTO meetingDevices VALUES (?,'microphone',0,'Test','usb',0)", arguments: [id])
            try db.execute(sql: "INSERT INTO echoParts VALUES (?,0,0,1)", arguments: [trial.runID.uuidString])
            try db.removeTrimSchema()
            try db.execute(sql: "DROP TABLE splitJournal; DROP TABLE recordingJoins; DROP TABLE deletedMeetings; PRAGMA user_version=15")
        }
        try await seed.close()
        let directory = f.root.appending(path: "Backups")
        let existing = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        // The very first recording schema has neither runs nor the numbering trigger.
        let oldest = try #require(existing.first { $0.lastPathComponent.hasPrefix("before-2-") })
        let legacy = try DatabaseQueue(path: oldest.path)
        try await legacy.write { db in
            try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved'),(?,'saved')", arguments: [id, other.meetingID.uuidString])
            try db.execute(sql: "INSERT INTO tracks(meeting, channel) VALUES (?,'mic')", arguments: [id])
        }
        try legacy.close()
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let added = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "sqlite" && !existing.contains($0) }
        try #require(added.count == 11)
        let scheduler = ProcessingScheduler(queue: f.queue(store))
        try await scheduler.delete(meeting: key.meetingID)
        #expect(!files.fileExists(atPath: f.root.appending(path: "Meetings/\(id)").path))
        #expect(try await store.closedMeetingIDs() == [other.meetingID])
        #expect(try await store.review(other).groupNames[2]?.externalID == "same")
        #expect(try kept.map { try Data(contentsOf: $0) } == original)
        let v1 = try DatabaseQueue(path: oldest.path)
        let v15 = try DatabaseQueue(path: #require(added.first { $0.lastPathComponent.hasPrefix("before-16-") }).path)
        for (queue, version) in [(store.disk.db, 26), (v1, 1), (v15, 15)] {
            try await queue.read { db throws -> Void in
                #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == version)
                #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
                #expect(try String.fetchAll(db, sql: "SELECT id FROM meetings") == [other.meetingID.uuidString])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM tracks") == (version == 1 ? 0 : 2))
                if version == 1 { return }
                #expect(try String.fetchAll(db, sql: "SELECT id FROM runs") == [other.runID.uuidString])
                #expect(try String.fetchAll(db, sql: "SELECT meeting FROM people") == [other.meetingID.uuidString])
                #expect(try String.fetchAll(db, sql: "SELECT run FROM assignments") == [other.runID.uuidString])
                #expect(try String.fetchAll(db, sql: "SELECT meeting FROM referencePeople") == [other.meetingID.uuidString])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM echoParts") == 0)
            }
        }
        try v1.close()
        try v15.close()
        try await scheduler.delete(meeting: key.meetingID)
        try await store.close()
    }

    @Test func transactionFailureRollsBackMarkerAndEveryRowBeforeTouchingAudio() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await f.record(store)
        try await f.queue(store).process(meeting: key.meetingID)
        try await store.assign(.new("Участник"), to: .group(2), in: key, externalID: "same")
        try await store.disk.db.write { db in
            try db.execute(sql: "CREATE TRIGGER stopDelete BEFORE DELETE ON meetings BEGIN SELECT RAISE(ABORT, 'stop'); END")
        }
        let scheduler = ProcessingScheduler(queue: f.queue(store))
        await #expect(throws: MeetingAudioError.unavailable) {
            try await scheduler.delete(meeting: key.meetingID)
        }
        #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM deletedMeetings") } == 0)
        #expect(try await store.review(key).groupNames[2]?.externalID == "same")
        let parts = try await store.recording(key.meetingID).tracks.flatMap(\.parts)
        #expect(parts.count == 4 && parts.allSatisfy { FileManager.default.fileExists(atPath: $0.file.path) })
        try await store.close()
    }

    @Test(arguments: [false, true])
    func reopeningFinishesInterruptedDeletionBeforeRecovery(afterAudio: Bool) async throws {
        let f = ReviewFixture()
        let files = FileManager.default
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await f.record(store)
        let id = key.meetingID
        let audio = store.disk.folder(id)
        let copy = f.root.appending(path: "Backups/before-17-\(UUID().uuidString).sqlite")
        let backup = try DatabaseQueue(path: copy.path)
        try store.disk.db.backup(to: backup)
        try backup.close()
        if afterAudio {
            let blocked = f.root.appending(path: "Backups/before-17-invalid.sqlite")
            let unrelated = f.root.appending(path: "unrelated.sqlite")
            try files.copyItem(at: copy, to: unrelated)
            try files.createSymbolicLink(at: blocked, withDestinationURL: unrelated)
            let scheduler = ProcessingScheduler(queue: f.queue(store))
            await #expect(throws: MeetingAudioError.unavailable) { try await scheduler.delete(meeting: id) }
            try files.removeItem(at: blocked)
            let valid = try DatabaseQueue(path: copy.path)
            #expect(try await valid.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM meetings") } == 0)
            try valid.close()
            let untouched = try DatabaseQueue(path: unrelated.path)
            #expect(try await untouched.read { try String.fetchOne($0, sql: "SELECT id FROM meetings") } == id.uuidString)
            try untouched.close()
        } else {
            #expect(try store.disk.beginDeletion(id))
        }
        #expect(files.fileExists(atPath: audio.path) == !afterAudio)
        #expect(try await store.closedMeetingIDs().isEmpty)
        #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT pending FROM deletedMeetings") } == 1)
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(!files.fileExists(atPath: audio.path))
        #expect(try await reopened.processingRuns().isEmpty)
        #expect(reopened.takeRecoveredRecordings().isEmpty)
        #expect(try await reopened.disk.db.read { try Int.fetchOne($0, sql: "SELECT pending FROM deletedMeetings") } == 0)
        let cleaned = try DatabaseQueue(path: copy.path)
        #expect(try await cleaned.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM meetings") } == 0)
        try cleaned.close()
        try await reopened.close()
    }

    @Test func deleteDuringRecognitionSkipsQueuedWorkAndDiscardsLateResultsEvenWithReusedAttemptID() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let active = try await f.record(store)
        let queued = try await f.record(store)
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let late = TimedWord(text: "Поздно", span: Span(735_000_000, 735_100_000)!)
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            started.withLock { $0 = true }
            for await _ in hold {}
            cancelled.withLock { $0 = Task.isCancelled }
            return ([late], 8)
        }, diarize: { _, _, _ in [] })
        let scheduler = ProcessingScheduler(queue: queue)
        let observation = Task { try await scheduler.run() }
        defer { observation.cancel() }
        try await waitForTestEvent("recognition to start") { started.withLock { $0 } }
        let attempt = try #require(try await store.disk.db.read { try Int64.fetchOne($0, sql: "SELECT id FROM attempts") })
        try await scheduler.delete(meeting: queued.meetingID)
        #expect(!FileManager.default.fileExists(atPath: store.disk.folder(queued.meetingID).path))
        #expect(try await store.analysisRun(active).status == .running)
        try await withTestWatchdog("delete to wait for recognition") {
            try await scheduler.delete(meeting: active.meetingID)
        }
        #expect(cancelled.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: store.disk.folder(active.meetingID).path))
        #expect(try await store.processingRuns().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.appending(path: "AnalysisScratch").path).isEmpty)
        observation.cancel()
        _ = await observation.result
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let next = try await f.record(reopened)
        let reused = try await reopened.claim(next)
        try #require(reused == attempt)
        try await reopened.checkpointMicrophone([late], key: active, attempt: attempt, workerRSS: 42)
        try await reopened.save(.macAudio([late]), key: active, attempt: attempt, appRSS: 42, workerRSS: 42)
        try await reopened.save(.turns([]), key: active, attempt: attempt, appRSS: 42, workerRSS: 42)
        try await reopened.fail(active, attempt: attempt, appRSS: 42)
        #expect(try await reopened.closedMeetingIDs() == [next.meetingID])
        #expect(try await reopened.analysisRun(next).status == .running)
        #expect(try await reopened.measurements(next).first?.applicationPeakBytes == 0)
        #expect(try await reopened.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM words") } == 0)
        await #expect(throws: MeetingAudioError.busy) {
            try await reopened.save(.macAudio([late]), key: next, attempt: reused, appRSS: 0, workerRSS: 0)
        }
        try await reopened.close()
    }

    @Test func cancellationAtCommitStillCompletesAudioAndBackupRemoval() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await f.record(store)
        let copy = f.root.appending(path: "Backups/before-17-\(UUID().uuidString).sqlite")
        let backup = try DatabaseQueue(path: copy.path)
        try store.disk.db.backup(to: backup)
        try backup.close()
        let scheduler = ProcessingScheduler(queue: f.queue(store))
        let deletion = OSAllocatedUnfairLock(initialState: Task<Void, Error>?.none)
        try await store.disk.db.writeWithoutTransaction { db in
            db.afterNextTransaction { _ in deletion.withLock { $0?.cancel() } }
        }
        let task = Task { try await scheduler.delete(meeting: key.meetingID) }
        deletion.withLock { $0 = task }
        try await task.value
        #expect(task.isCancelled)
        #expect(!FileManager.default.fileExists(atPath: store.disk.folder(key.meetingID).path))
        let cleaned = try DatabaseQueue(path: copy.path)
        #expect(try await cleaned.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM meetings") } == 0)
        try cleaned.close()
        try await store.close()
    }

    @Test func deletedTextDoesNotRemainInCatalogOrBackupPagesAndWAL() async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await f.record(store)
        let token = "Synthetic-" + UUID().uuidString
        let bytes = Data(token.utf8)
        let file = f.root.appending(path: "localcalls.sqlite")
        let copy = f.root.appending(path: "Backups/before-17-\(UUID().uuidString).sqlite")
        try await store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',0,?,0,1000)",
                           arguments: [key.runID.uuidString, String(repeating: token, count: 500)])
        }
        try await store.disk.db.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
        let backup = try DatabaseQueue(path: copy.path)
        try store.disk.db.backup(to: backup)
        try backup.close()
        for url in [file, copy] { try #require(try Data(contentsOf: url).range(of: bytes) != nil) }
        try await store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO people(id,meeting,name) VALUES ('sample',?,?)",
                           arguments: [key.meetingID.uuidString, token])
        }
        let scheduler = ProcessingScheduler(queue: f.queue(store))
        try await scheduler.delete(meeting: key.meetingID)
        for url in [file, copy] {
            #expect(try Data(contentsOf: url).range(of: bytes) == nil)
            let wal = URL(filePath: url.path + "-wal")
            if FileManager.default.fileExists(atPath: wal.path) {
                #expect(try Data(contentsOf: wal).range(of: bytes) == nil)
            }
        }
        try await store.close()
    }
}
