import Foundation
import GRDB
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

struct RecordingJoinTests {
    @Test func rollbackAfterFilesAndRetryPreserveFramesGapsDevicesAndOneVisibleRun() async throws {
        let f = ReviewFixture()
        let files = FileManager.default
        defer { try? files.removeItem(at: f.root) }
        let seed = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let a = try await seed.createRecording(), b = try await seed.createRecording()
        for channel in [Channel.mic, .remote] {
            _ = try await a.accept([1, 2], channel: channel, startUS: 0)
            _ = try await b.accept([3, 4, 5], channel: channel, startUS: 83)
        }
        _ = try await a.waitForClose(endUS: 83)
        _ = try await b.waitForClose(endUS: 208)
        let before = try await seed.analysisRun(for: a.id)
        try await seed.disk.db.write { db in
            for id in [a.id, b.id] {
                try db.execute(sql: "INSERT INTO meetingDevices VALUES (?,'microphone',0,'Input','usb',0),(?,'output',10,'Output','usb',0)",
                               arguments: [id.uuidString, id.uuidString])
            }
            try db.execute(sql: """
                CREATE TRIGGER interruptJoin BEFORE INSERT ON deletedMeetings
                BEGIN SELECT RAISE(ABORT, 'simulated rollback'); END
                """)
        }
        await #expect(throws: MeetingAudioError.unavailable) { try await seed.appendRecording(b.id, to: a.id, at: 83) }
        #expect(try await seed.analysisRun(for: a.id) == before)
        #expect(try await seed.recording(a.id).tracks.allSatisfy { $0.parts.count == 1 })
        #expect(try await seed.recording(b.id).tracks.allSatisfy { $0.parts.count == 1 })
        try await seed.disk.db.write { try $0.execute(sql: "DROP TRIGGER interruptJoin") }
        try await seed.close()

        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.appendRecording(b.id, to: a.id, at: 83)
        let run = try await store.analysisRun(for: a.id)
        #expect(run.baseRunID == before.id && run.kind == .afterStop && run.step == .prepare && run.status == .queued)
        try await store.appendRecording(b.id, to: a.id, at: 83)
        #expect(try await store.analysisRun(for: a.id) == run)
        #expect(try await store.closedMeetingIDs() == [a.id])
        #expect(!files.fileExists(atPath: store.disk.folder(b.id).path))
        let joined = try await store.recording(a.id)
        #expect(joined.positions.map(\.confirmedUS) == [291, 291])
        for track in joined.tracks {
            #expect(track.parts.map(\.startUS) == [0, 166])
            #expect(track.gaps == [Span(83, 166)!])
            #expect(try await store.samples(a.id, channel: track.channel, range: Span(0, 291)!) == [1, 2, 0, 0, 3, 4, 5])
            for part in track.parts {
                #expect(try PartFile.inspect(part.file, channel: track.channel).sha256 == part.sha256)
            }
        }
        try await store.disk.db.read { db throws -> Void in
            #expect(try Int64.fetchAll(db, sql: "SELECT startUS FROM meetingDevices ORDER BY startUS") == [0, 10, 93])
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try await store.deleteMeeting(a.id)
        #expect(!files.fileExists(atPath: store.disk.folder(a.id).path))
        #expect(try await store.closedMeetingIDs().isEmpty)
        #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingJoins") } == 0)
        try await store.close()
    }
}

extension RecordingJoinTests {
    @Test(arguments: [false, true])
    func transfersVoiceWithinPrefixAndOnlyMatchingLineWords(changed: Bool) async throws {
        let f = ReviewFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        func record(_ length: Int) async throws -> UUID {
            let writer = try await store.createRecording()
            for channel in [Channel.mic, .remote] {
                _ = try await writer.accept(Array(repeating: 77, count: length), channel: channel, startUS: 0)
            }
            _ = try await writer.waitForClose(endUS: Int64(length) * 125 / 3)
            return writer.id
        }
        let first = try await record(2400)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .remote else { return ([], 0) }
            let joined = track.parts.count > 1
            var words = [TimedWord(text: joined && changed ? "Edited" : "Start", span: Span(0, 100_000)!)]
            if joined { words.append(TimedWord(text: "Tail", span: Span(100_000, 1_000_000)!)) }
            return (words, 0)
        }, diarize: { track, _, _ in
            [Activity(group: track.parts.count == 1 ? 2 : 7, span: Span(0, 1_000_000)!)]
        })
        try await queue.process(meeting: first)
        let key = try await store.analysisRun(for: first).key
        try await store.assign(.new("Blue"), to: .group(2), in: key, externalID: "fixture")
        try await store.assign(.new("Green"), to: .turn("remote-0"), in: key)
        let second = try await record(21600)
        try await store.appendRecording(second, to: first, at: 100_000)
        try await queue.process(meeting: first)
        let run = try await store.analysisRun(for: first)
        let review = try await store.review(run.key)
        #expect(review.groupNames[7]?.externalID == "fixture")
        #expect(review.meeting.turns.map(\.text) == [changed ? "Edited" : "Start", "Tail"])
        #expect(review.meeting.turns.map(review.author) == [changed ? "Blue" : "Green", "Blue"])
        try await store.close()
    }
}
