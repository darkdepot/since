import Foundation
import GRDB
import os
import Testing
import SinceCore
@testable import SinceMeetings

struct MeetingSplitAudioTests {
    private let files = FileManager.default

    private func call(_ store: MeetingStore) async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        for channel in [Channel.mic, .remote] {
            for n in 0..<3 {
                let pcm = (1...2_400).map { Int16(n * 2_400 + $0) }
                let signal = channel == .mic ? pcm : pcm.map { -$0 }
                try await recorder.requireAccepted(signal, channel: channel, startUS: Int64(n) * 100_000)
                try await recorder.requireCheckpoint(channel, atLeast: Int64(n + 1) * 100_000)
            }
        }
        _ = try await recorder.waitForClose(endUS: 300_000)
        let key = try await store.analysisRun(for: recorder.id).key
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,300000)", arguments: [run])
            try db.execute(sql: """
                INSERT INTO words VALUES (?,'remote',0,'луна',0,50000),(?,'remote',1,'звезда',250000,300000)
                """, arguments: [run, run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',0,300000,7,'луна звезда',0,1)",
                           arguments: [run])
        }
        return key
    }

    private func inode(_ file: URL) throws -> UInt64 {
        try #require(files.attributesOfItem(atPath: file.path)[.systemFileNumber] as? UInt64)
    }

    @Test(arguments: [Int64(100_000), 150_000, 150_001])
    func splitKeepsExactSamplesAndClonesWholeFiles(cut: Int64) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        let original = try await store.recording(key.meetingID)
        let result = try await store.splitAnalysis(key.meetingID, at: cut)
        let left = try await store.recording(key.meetingID)
        let right = try await store.recording(result.meetingID)
        #expect(left.durationUS == cut && right.durationUS == 300_000 - cut)
        for (index, ch) in [Channel.mic, .remote].enumerated() {
            let signal = (1...7_200).map { Int16(ch == .mic ? $0 : -$0) }
            let split = cut == 100_000 ? 2_400 : (cut == 150_000 ? 3_600 : 3_601)
            let a = try await store.samples(left.id, channel: ch, range: Span(0, left.durationUS)!)
            let b = try await store.samples(right.id, channel: ch, range: Span(0, right.durationUS)!)
            #expect(a.elementsEqual(signal.prefix(split)))
            #expect(b.elementsEqual(signal.dropFirst(split)))
            let parts = right.tracks[index].parts
            try #require(parts.count == 2)
            #expect(parts.map(\.number) == [0, 1])
            #expect(parts.map(\.startUS) == [0, cut == 150_001 ? 49_958 : 200_000 - cut])
            // Whole parts are cloned, not resealed: the same bytes under a new name.
            let sealed = original.tracks[index].parts
            #expect(parts[1].sha256 == sealed[2].sha256 && parts[1].file != sealed[2].file)
            #expect(try PartFile.inspect(parts[1].file, channel: ch).sampleCount == sealed[2].sampleCount)
            if cut == 100_000 { #expect(parts[0].sha256 == sealed[1].sha256) }
            for part in left.tracks[index].parts + parts {
                #expect(try PartFile.inspect(part.file, channel: ch).sha256 == part.sha256)
                #expect(try files.attributesOfItem(atPath: part.file.path)[.referenceCount] as? Int == 1)
            }
        }
        try await store.close()
    }
}

extension MeetingSplitAudioTests {
    private func verifyFiles(_ store: MeetingStore, _ ids: Set<UUID>) async throws {
        let directory = store.root.appending(path: "Meetings")
        let folders = try files.contentsOfDirectory(atPath: directory.path)
        #expect(Set(folders) == Set(ids.map(\.uuidString)))
        for id in ids {
            let recording = try await store.recording(id)
            let expected = recording.tracks.flatMap(\.parts).map { $0.file.resolvingSymlinksInPath().path }
            let entries = try #require(files.enumerator(at: store.disk.folder(id), includingPropertiesForKeys: nil))
            let actual = entries.compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
            #expect(Set(actual.map { $0.resolvingSymlinksInPath().path }) == Set(expected))
            for track in recording.tracks {
                for part in track.parts {
                    #expect(try PartFile.inspect(part.file, channel: track.channel).sha256 == part.sha256)
                    #expect(try files.attributesOfItem(atPath: part.file.path)[.referenceCount] as? Int == 1)
                }
            }
        }
        try await store.disk.db.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") == 0)
            #expect(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name GLOB 'original_*'").isEmpty)
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func splitStagingAllowsAnotherRecordingToCheckpoint() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let staged = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, point in
            if point == .splitStaged {
                staged.continuation.finish()
                release.wait()
            }
        }
        let key = try await call(store)
        let other = try await store.createRecording()
        let operation = UUID(), target = UUID()
        let split = Task { try await store.splitRecording(key.meetingID, at: 150_000, into: target, operation: operation) }
        try await withTestWatchdog("split file staging") { for await _ in staged.stream {} }
        #expect(try await other.accept([11, 12, 13], channel: .mic, startUS: 0) == .accepted)
        #expect(try await other.waitForCheckpoint(.mic) == 125)
        #expect(try await withTestWatchdog("pendingSplit while staging is held") {
            try await store.pendingSplit()
        } == nil)
        await #expect(throws: MeetingAudioError.busy) {
            try await withTestWatchdog("finishSplit busy check while staging is held") {
                try await store.finishSplit(operation, appCommitted: false)
            }
        }
        release.signal()
        _ = try await withTestWatchdog("split to finish after release") { try await split.value }
        try await withTestWatchdog("final finishSplit after split release") {
            try await store.finishSplit(operation, appCommitted: true)
        }
        _ = try await other.waitForClose(endUS: 125)
        #expect(try await store.samples(other.id, channel: .mic, range: Span(0, 125)!) == [11, 12, 13])
        try await store.close()
    }

    @Test func splitRejectedCleanupCanRetryWithoutReopening() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let failOnce = OSAllocatedUnfairLock(initialState: true)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, point in
            if point == .splitCleanup, failOnce.withLock({ first in
                defer { first = false }
                return first
            }) { throw MeetingAudioError.unavailable }
        }
        let source = try await call(store).meetingID
        let before = try await rows(store)
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(source, at: 150_000, into: target, operation: operation)
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(operation, appCommitted: false)
        }
        #expect(try await rows(store) == before)
        #expect(files.fileExists(atPath: store.disk.folder(target).path))
        let pending = try #require(try await store.pendingSplit())
        #expect(pending.operation == operation && pending.appRejected)
        try await store.finishSplit(pending.operation, appCommitted: false)
        #expect(try await store.pendingSplit() == nil)
        try await verifyFiles(store, [source])
        _ = try await store.splitAnalysis(source, at: 150_000, into: target)
        try await store.deleteMeeting(source)
        try await verifyFiles(store, [target])
        try await store.close()
    }

    @Test func splitRejectionAfterForgetRestoresOnlySurvivingAssignments() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        try await store.assign(.new("Снег"), to: .group(7), in: key, externalID: "snow")
        let expected = try await rows(store)
        try await store.assign(.new("Лёд"), to: .turn("remote-0"), in: key, externalID: "ice")
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(key.meetingID, at: 150_000, into: target, operation: operation)
        #expect(try await store.forget(externalID: "ice") == [key.meetingID, target])
        try await store.finishSplit(operation, appCommitted: false)
        #expect(try await store.pendingSplit() == nil)
        #expect(try await rows(store) == expected)
        try await verifyFiles(store, [key.meetingID])
        for ch in [Channel.mic, .remote] {
            let pcm = try await store.samples(key.meetingID, channel: ch, range: Span(0, 300_000)!)
            #expect(pcm.elementsEqual((1...7_200).map { Int16(ch == .mic ? $0 : -$0) }))
        }
        try await store.close()
    }

    @Test func splitRepeatedlyBetweenSamplesKeepsExactTail() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            try db.execute(sql: "UPDATE words SET ordinal=2 WHERE run=? AND ordinal=1", arguments: [run])
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',1,'небо',180000,200000)", arguments: [run])
            try db.execute(sql: "UPDATE turns SET text='луна небо звезда' WHERE run=?", arguments: [run])
        }
        let second = try await store.splitAnalysis(key.meetingID, at: 150_001).meetingID
        let third = try await store.splitAnalysis(second, at: 75_001).meetingID
        let duration = try await store.recording(third).durationUS
        #expect(duration == 74_998)
        for ch in [Channel.mic, .remote] {
            let pcm = try await store.samples(third, channel: ch, range: Span(0, duration)!)
            #expect(pcm.count == 1_798)
            #expect(pcm.elementsEqual((5_403...7_200).map { Int16(ch == .mic ? $0 : -$0) }))
        }
        try await store.close()
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged])
    func splitRestartBeforeCommitRemovesOnlyNewFiles(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point || event == .splitCleanup { throw MeetingAudioError.unavailable }
        }
        let key = try await call(store)
        let target = UUID()
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.splitAnalysis(key.meetingID, at: 150_000, into: target)
        }
        let names = try await store.disk.db.read { db -> [String] in
            let data = try #require(try Data.fetchOne(db, sql: "SELECT files FROM splitJournal WHERE state='prepared'"))
            return try JSONDecoder().decode([String].self, from: data)
        }
        #expect(Set(names) == ["prefix/mic-1-100000.wav", "prefix/remote-1-100000.wav",
                               "mic/mic-0-0.wav", "mic/mic-1-50000.wav", "remote/remote-0-0.wav", "remote/remote-1-50000.wav"])
        for name in names {
            #expect(files.fileExists(atPath: store.disk.folder(target).appending(path: name).path) == (point == .splitStaged))
        }
        try await store.close()
        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(try await reopened.recording(key.meetingID).durationUS == 300_000)
        #expect(try await reopened.closedMeetingIDs() == [key.meetingID])
        try await verifyFiles(reopened, [key.meetingID])
        try await reopened.close()
    }

    private func rows(_ store: MeetingStore) async throws -> [String] {
        try await store.disk.db.read { db in
            try ["meetings","meetingNumbers","runs","tracks","parts","gaps","people","assignments",
                 "turns","words","voiceGroups","activity","echoParts","meetingDevices"].flatMap { table in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY rowid").map(\.description)
            }
        }
    }

    @Test(arguments: [true, false])
    func splitPendingRestartKeepsOriginalsUntilAppDecides(commit: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        try await store.assign(.new("Лёд"), to: .turn("remote-0"), in: key, externalID: "ice")
        try await store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO echoParts VALUES (?,180000,5,1)", arguments: [key.runID.uuidString])
            try db.execute(sql: "INSERT INTO meetingDevices VALUES (?,'output',190000,'A','usb',2)",
                           arguments: [key.meetingID.uuidString])
            try db.execute(sql: "UPDATE tracks SET closed=0,unknownTail=1 WHERE channel='mic'")
            try db.execute(sql: "UPDATE meetings SET outcome='partial'")
        }
        let before = try await rows(store)
        let originals = try await store.recording(key.meetingID).tracks.flatMap(\.parts)
        let nodes = try originals.map { try inode($0.file) }
        let audio = try originals.map { try Data(contentsOf: $0.file) }
        let operation = UUID(), target = UUID()
        let split = try await store.splitRecording(key.meetingID, at: 150_000, into: target, operation: operation)
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let pending = try #require(try await reopened.pendingSplit())
        #expect(!pending.appRejected)
        #expect(pending.operation == operation && pending.source == key.meetingID && pending.meetingID == target)
        #expect(pending.cutUS == 150_000 && pending.people == split.people && pending.people.count == 1)
        for id in [key.meetingID, target] {
            await #expect(throws: MeetingAudioError.busy) { try await reopened.deleteMeeting(id) }
        }
        #expect(try originals.map { try inode($0.file) } == nodes)
        #expect(try originals.map { try Data(contentsOf: $0.file) } == audio)
        let prefix = try await reopened.recording(key.meetingID).tracks[0].parts[1]
        #expect(try PartFile.inspect(prefix.file, channel: .mic).sampleCount == 1_200)
        try await reopened.finishSplit(operation, appCommitted: commit)
        try await reopened.close()
        let final = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(try await final.pendingSplit() == nil)
        if commit {
            try await verifyFiles(final, [key.meetingID, target])
            #expect(try await final.recording(target).outcome == .partial)
        } else {
            #expect(try await rows(final) == before)
            #expect(try originals.map { try inode($0.file) } == nodes)
            #expect(try originals.map { try Data(contentsOf: $0.file) } == audio)
            try await verifyFiles(final, [key.meetingID])
        }
        try await final.close()
    }
}

extension MeetingSplitAudioTests {
    @Test(arguments: [WritePoint.splitCleanup, .splitFileRemoved])
    func splitRestartFinishesConfirmedCleanup(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point { throw MeetingAudioError.unavailable }
        }
        let key = try await call(store)
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(key.meetingID, at: 150_000, into: target, operation: operation)
        await #expect(throws: MeetingAudioError.unavailable) { try await store.finishSplit(operation, appCommitted: true) }
        #expect(try await store.disk.db.read { try String.fetchOne($0, sql: "SELECT state FROM splitJournal") } == "done")
        try await store.close()
        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await verifyFiles(reopened, [key.meetingID, target])
        for ch in [Channel.mic, .remote] {
            let left = try await reopened.samples(key.meetingID, channel: ch, range: Span(0, 150_000)!)
            let right = try await reopened.samples(target, channel: ch, range: Span(0, 150_000)!)
            let expected = (1...7_200).map { Int16(ch == .mic ? $0 : -$0) }
            #expect((left + right).elementsEqual(expected))
        }
        try await reopened.close()
    }

    @Test(arguments: [true, false])
    func splitDeletionErasesOnlyItsOwnAudio(deleteFirst: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        let target = try await store.splitAnalysis(key.meetingID, at: 150_000).meetingID
        let (removed, kept) = deleteFirst ? (key.meetingID, target) : (target, key.meetingID)
        try await store.deleteMeeting(removed)
        try await verifyFiles(store, [kept])
        let signal = try await store.samples(kept, channel: .remote, range: Span(0, 150_000)!)
        #expect(signal.first == (deleteFirst ? -3601 : -1))
        try await store.deleteMeeting(kept)
        try await verifyFiles(store, [])
        try await store.close()
    }

    @Test(arguments: [0, 1, 2], [true, false])
    func splitLossReservesItsNumberAndOnlyMarksAffectedSidesPartial(index: Int, known: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        let missing = try await store.recording(key.meetingID).tracks[0].parts[index]
        try files.removeItem(at: missing.file)
        if known { _ = try await store.samples(key.meetingID, channel: .mic, range: Span(0, 300_000)!) }
        let target = try await store.splitAnalysis(key.meetingID, at: 150_000).meetingID
        try await store.close()
        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let left = try await reopened.recording(key.meetingID)
        let right = try await reopened.recording(target)
        #expect(left.outcome == (index < 2 ? .partial : .saved))
        #expect(right.outcome == (index > 0 ? .partial : .saved))
        #expect(right.tracks[0].parts.map(\.number) == [0, 1].filter { $0 != index - 1 })
        let unreadable = try await reopened.disk.db.read { db in
            try Int.fetchAll(db, sql: "SELECT unreadablePart FROM gaps WHERE meeting=? AND reason='unreadable'",
                             arguments: [target.uuidString])
        }
        #expect(unreadable == (index > 0 ? [index - 1] : []))
        let a = try await reopened.samples(key.meetingID, channel: .mic, range: Span(0, 150_000)!)
        let b = try await reopened.samples(target, channel: .mic, range: Span(0, 150_000)!)
        let expected = (0..<7_200).map { Int16($0 / 2_400 == index ? 0 : $0 + 1) }
        #expect((a + b).elementsEqual(expected))
        try await verifyFiles(reopened, [key.meetingID, target])
        try await reopened.close()
    }
}

extension MeetingSplitAudioTests {
    @Test func splitMissingTrackDirectoryStillOpensWithLoss() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        try files.removeItem(at: store.disk.folder(key.meetingID, .mic))
        let split = try await store.splitAnalysis(key.meetingID, at: 150_000)
        try await store.close()
        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        for id in [key.meetingID, split.meetingID] {
            let recording = try await reopened.recording(id)
            #expect(recording.outcome == .partial)
            #expect(recording.tracks[0].parts.isEmpty)
            #expect(recording.tracks[1].parts.count == 2)
        }
        try await verifyFiles(reopened, [key.meetingID, split.meetingID])
        try await reopened.close()
    }
}

extension MeetingSplitAudioTests {
    @Test func splitDuringAnOlderReadDoesNotQuarantineTheNewPrefix() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await call(store)
        let target = UUID()
        // The reader still expects the old, longer WAV at the boundary path.
        try await store.render(key.meetingID, channel: .mic, range: Span(0, 300_000)!) { samples in
            if samples.first == 1 { _ = try await store.splitAnalysis(key.meetingID, at: 150_000, into: target) }
        }
        let prefix = try await store.samples(key.meetingID, channel: .mic, range: Span(0, 150_000)!)
        #expect(prefix.last == 3_600)
        #expect(try await store.recording(key.meetingID).outcome == .saved)
        try await verifyFiles(store, [key.meetingID, target])
        try await store.close()
    }
}

extension MeetingSplitAudioTests {
    @Test(arguments: [0, 1, 2], [true, false])
    func splitNeverDeletesDamagedAudioDuringRecovery(index: Int, commit: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, point in
            if point == .splitCleanup { throw MeetingAudioError.unavailable }
        }
        let key = try await call(store)
        let original = try await store.recording(key.meetingID).tracks[1].parts[index].file
        var damaged = try Data(contentsOf: original)
        damaged[index == 1 ? 0 : 44] ^= 1
        try damaged.write(to: original)
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(key.meetingID, at: 150_000, into: target, operation: operation)
        #expect(try Data(contentsOf: original) == damaged)
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(operation, appCommitted: commit)
        }
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        if commit {
            let owner = index == 2 ? target : key.meetingID
            let quarantine = reopened.disk.folder(owner).appending(path: "Quarantine")
            let saved = try files.contentsOfDirectory(at: quarantine, includingPropertiesForKeys: nil)
            try #require(saved.count == 1)
            #expect(try Data(contentsOf: saved[0]) == damaged)
            #expect(try await reopened.recording(key.meetingID).outcome == (index == 2 ? .saved : .partial))
            #expect(try await reopened.recording(target).outcome == (index == 0 ? .saved : .partial))
            try await reopened.deleteMeeting(owner)
            #expect(!files.fileExists(atPath: saved[0].path))
        } else {
            #expect(try Data(contentsOf: original) == damaged)
            #expect(try await reopened.closedMeetingIDs() == [key.meetingID])
            #expect(!files.fileExists(atPath: reopened.disk.folder(target).path))
        }
        try await reopened.close()
    }
}

extension MeetingSplitAudioTests {
    private func fourWordCall(_ store: MeetingStore) async throws -> ReviewKey {
        let key = try await call(store)
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            try db.execute(sql: "DELETE FROM words WHERE run=?", arguments: [run])
            try db.execute(sql: "DELETE FROM turns WHERE run=?", arguments: [run])
            let words: [(Int, String, Int64, Int64)] = [
                (0, "луна", 10_000, 40_000),
                (1, "море", 80_000, 120_000),
                (2, "ветер", 160_000, 190_000),
                (3, "звезда", 240_000, 290_000)
            ]
            for (ordinal, text, start, end) in words {
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, ordinal, text, start, end])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,7,?,0,1)",
                               arguments: [run, "remote-\(ordinal)", start, end, text])
            }
        }
        return key
    }

    @Test(arguments: [WritePoint.splitCleanup, .splitFileRemoved])
    func splitConfirmedCleanupVisibleAndRetriesViaFinishSplitWithoutReopening(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == point, shouldFail.withLock({ $0 }) { throw MeetingAudioError.unavailable }
        }
        let source = try await fourWordCall(store).meetingID
        let unrelated = try await call(store).meetingID
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(source, at: 150_000, into: target, operation: operation)

        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(operation, appCommitted: true)
        }

        // Confirmed cleanup leftover is visible in pendingSplit and blocks follow-up edits/deletions while failing.
        let pending = try #require(try await store.pendingSplit())
        #expect(pending.kind == .split)
        #expect(pending.operation == operation)
        #expect(pending.source == source)
        #expect(pending.meetingID == target)
        #expect(pending.appCommitted && !pending.appRejected)

        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.splitRecording(source, at: 50_000, into: UUID(), operation: UUID())
        }
        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.splitRecording(target, at: 50_000, into: UUID(), operation: UUID())
        }
        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.trimRecording(source, .before, at: 50_000, operation: UUID())
        }
        await #expect(throws: MeetingAudioError.busy) { try await store.deleteMeeting(source) }
        await #expect(throws: MeetingAudioError.busy) { try await store.deleteMeeting(target) }
        await #expect(throws: MeetingAudioError.busy) { try await store.requireNoPendingSplit() }
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(source) }
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(target) }
        await #expect(throws: MeetingAudioError.busy) { try await store.finishSplit(operation, appCommitted: false) }

        // Deleting an unrelated meeting is still allowed while source/target cleanup waits.
        try await store.deleteMeeting(unrelated)
        #expect(try await store.pendingSplit()?.operation == operation)

        // Clearing the fault leaves pendingSplit visible until retry runs; explicit finishSplit completes it.
        shouldFail.withLock { $0 = false }
        let visible = try #require(try await store.pendingSplit())
        #expect(visible.operation == operation && visible.appCommitted)

        try await store.finishSplit(visible.operation, appCommitted: true)
        #expect(try await store.pendingSplit() == nil)
        try await verifyFiles(store, [source, target])
        for ch in [Channel.mic, .remote] {
            let left = try await store.samples(source, channel: ch, range: Span(0, 150_000)!)
            let right = try await store.samples(target, channel: ch, range: Span(0, 150_000)!)
            let expected = (1...7_200).map { Int16(ch == .mic ? $0 : -$0) }
            #expect((left + right).elementsEqual(expected))
        }

        // Without reopening, both meetings can be split further and deleted.
        let sourceChild = try await store.splitAnalysis(source, at: 50_000).meetingID
        let targetChild = try await store.splitAnalysis(target, at: 50_000).meetingID
        try await verifyFiles(store, [source, sourceChild, target, targetChild])
        for id in [source, sourceChild, target, targetChild] {
            try await store.deleteMeeting(id)
        }
        try await verifyFiles(store, [])
        try await store.close()
    }

    @Test(arguments: [WritePoint.splitCleanup, .splitFileRemoved])
    func splitConfirmedCleanupRetriesAutomaticallyByTimerWithoutReopening(point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, event in
            if event == point, shouldFail.withLock({ $0 }) { throw MeetingAudioError.unavailable }
        }
        let source = try await fourWordCall(store).meetingID
        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(source, at: 150_000, into: target, operation: operation)

        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(operation, appCommitted: true)
        }
        try await clock.waitForArm(.expiryRetry, count: 1)
        #expect(try await store.pendingSplit()?.appCommitted == true)

        // While fault persists, the retry timer runs and re-arms; once cleared, timer finishes cleanup automatically.
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await clock.waitForArm(.expiryRetry, count: 2)
        #expect(try await store.pendingSplit()?.appCommitted == true)

        shouldFail.withLock { $0 = false }
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("automatic retry of confirmed split cleanup") {
            try await store.pendingSplit() == nil
        }

        try await verifyFiles(store, [source, target])
        let sourceChild = try await store.splitAnalysis(source, at: 50_000).meetingID
        let targetChild = try await store.splitAnalysis(target, at: 50_000).meetingID
        for id in [source, sourceChild, target, targetChild] {
            try await store.deleteMeeting(id)
        }
        try await verifyFiles(store, [])
        try await store.close()
    }

    @Test func splitAndTrimConfirmedCleanupRetriesOnNextOperationWithoutReopening() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            if event == .splitCleanup, shouldFail.withLock({ $0 }) { throw MeetingAudioError.unavailable }
        }

        // Case 1: failed confirmed split cleanup is retried automatically by the next splitRecording.
        let source1 = try await fourWordCall(store).meetingID
        let op1 = UUID(), target1 = UUID()
        _ = try await store.splitRecording(source1, at: 150_000, into: target1, operation: op1)
        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(op1, appCommitted: true)
        }
        #expect(try await store.pendingSplit()?.appCommitted == true)

        shouldFail.withLock { $0 = false }
        let child1 = UUID(), opChild1 = UUID()
        _ = try await store.splitRecording(target1, at: 50_000, into: child1, operation: opChild1)
        try await store.finishSplit(opChild1, appCommitted: true)
        #expect(try await store.pendingSplit() == nil)
        try await verifyFiles(store, [source1, target1, child1])

        // Case 2: failed confirmed split cleanup is retried automatically by deleteMeeting on both parts.
        let op2 = UUID(), target2 = UUID()
        _ = try await store.splitRecording(source1, at: 50_000, into: target2, operation: op2)
        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(op2, appCommitted: true)
        }
        #expect(try await store.pendingSplit()?.appCommitted == true)

        shouldFail.withLock { $0 = false }
        try await store.deleteMeeting(target2)
        #expect(try await store.pendingSplit() == nil)
        try await store.deleteMeeting(source1)
        try await verifyFiles(store, [target1, child1])

        // Case 3: failed confirmed trim cleanup is visible in pendingSplit and retried by restorePiece.
        let source3 = try await fourWordCall(store).meetingID
        let trimOp = UUID()
        let trim = try await store.trimRecording(source3, .before, at: 50_000, operation: trimOp)
        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(trimOp, appCommitted: true)
        }
        let pendingTrim = try #require(try await store.pendingSplit())
        #expect(pendingTrim.kind == .before && pendingTrim.operation == trimOp && pendingTrim.appCommitted)

        shouldFail.withLock { $0 = false }
        let restoreOp = UUID()
        _ = try await store.restorePiece(trim.meetingID, to: source3, operation: restoreOp)
        try await store.finishSplit(restoreOp, appCommitted: true)
        #expect(try await store.pendingSplit() == nil)
        #expect(try await store.recording(source3).durationUS == 300_000)

        for id in [target1, child1, source3] {
            try await store.deleteMeeting(id)
        }
        try await verifyFiles(store, [])
        try await store.close()
    }

    @Test func trimConfirmedCleanupDuringPlaybackReadDoesNotMarkHealthyAudioUnreadable() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, event in
            if event == .splitCleanup, shouldFail.withLock({ $0 }) { throw MeetingAudioError.unavailable }
        }
        let source = try await fourWordCall(store).meetingID
        let trimOp = UUID()
        _ = try await store.trimRecording(source, .after, at: 250_000, operation: trimOp)

        shouldFail.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(trimOp, appCommitted: true)
        }
        try await clock.waitForArm(.expiryRetry, count: 1)

        // Start reading while snapshot still points into stage-<op>/mic; let cleanup finish mid-read.
        let promoted = OSAllocatedUnfairLock(initialState: false)
        let collected = OSAllocatedUnfairLock(initialState: [Int16]())
        try await store.render(source, channel: .mic, range: Span(0, 250_000)!) { chunk in
            collected.withLock { $0.append(contentsOf: chunk) }
            let trigger = promoted.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if trigger {
                shouldFail.withLock { $0 = false }
                clock.advance(by: RecordingDeadline.expiryRetry.duration)
                try await waitForTestEvent("timer finishes trim cleanup mid-playback") {
                    try await store.pendingSplit() == nil
                }
            }
        }

        let expected = (1...6_000).map(Int16.init)
        #expect(collected.withLock { $0 } == expected)
        let recording = try await store.recording(source)
        #expect(recording.outcome == .saved)
        #expect(recording.tracks[0].parts.count == 3)
        let unreadable = try await store.disk.db.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM gaps WHERE meeting=? AND reason='unreadable'",
                             arguments: [source.uuidString])
        }
        #expect(unreadable == 0)

        // Also verify a reader holding an older active-folder path cannot mark a part unreadable
        // while cleanTrim was interrupted mid-swap at .splitFileRemoved.
        let failSwap = OSAllocatedUnfairLock(initialState: false)
        let swapStore = try await MeetingStore.open(in: TestCatalog.directory(at: f.root.appending(path: "swap")),
                                                    deadlineClock: TestRecordingClock()) { _, event in
            if event == .splitFileRemoved, failSwap.withLock({ $0 }) { throw MeetingAudioError.unavailable }
        }
        let swapID = try await fourWordCall(swapStore).meetingID
        let preTrimPart = try await swapStore.recording(swapID).tracks[0].parts[0]
        let swapOp = UUID()
        _ = try await swapStore.trimRecording(swapID, .after, at: 250_000, operation: swapOp)
        failSwap.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await swapStore.finishSplit(swapOp, appCommitted: true)
        }
        #expect(!files.fileExists(atPath: preTrimPart.file.path))
        #expect(try swapStore.disk.markUnreadable(preTrimPart, swapID, .mic) == false)

        failSwap.withLock { $0 = false }
        try await swapStore.finishSplit(swapOp, appCommitted: true)
        #expect(try await swapStore.recording(swapID).outcome == .saved)
        #expect(try await swapStore.samples(swapID, channel: .mic, range: Span(0, 250_000)!) == expected)
        try await swapStore.close()
        try await store.close()
    }
}

extension MeetingSplitAudioTests {
    private func multiVoiceCall(_ store: MeetingStore,
                                words: [(text: String, startUS: Int64, endUS: Int64, voice: Int)]) async throws -> ReviewKey {
        let key = try await call(store)
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            try db.execute(sql: "DELETE FROM words WHERE run=?", arguments: [run])
            try db.execute(sql: "DELETE FROM turns WHERE run=?", arguments: [run])
            try db.execute(sql: "DELETE FROM voiceGroups WHERE run=?", arguments: [run])
            try db.execute(sql: "DELETE FROM activity WHERE run=?", arguments: [run])
            for voice in Set(words.map(\.voice)).sorted() {
                try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,?)", arguments: [run, voice])
            }
            for (ordinal, item) in words.enumerated() {
                try db.execute(sql: "INSERT INTO activity VALUES (?,?,?,?)",
                               arguments: [run, item.voice, item.startUS, item.endUS])
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, ordinal, item.text, item.startUS, item.endUS])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,?,?,0,1)",
                               arguments: [run, "remote-\(ordinal)", item.startUS, item.endUS, item.voice, item.text])
            }
        }
        return key
    }

    @Test(arguments: [Int64(150_000), 100_000, 220_000])
    func splitRejectionAfterForgetPreservesLineEditAuthorship(cut: Int64) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        // Four remote turns across distinct voices 4, 7, 9, 11:
        // - Words 0 and 1 are merged by "Лёд" (forgotten) and then reassigned to "Снег" (kept).
        // - Word 2 is edited only to "Лёд" (must revert to voice 9 after forget).
        // - Word 3 stays unedited on voice 11 (with a group name on voice 11 that survives).
        let key = try await multiVoiceCall(store, words: [
            ("луна", 10_000, 40_000, 4),
            ("море", 110_000, 140_000, 7),
            ("ветер", 170_000, 200_000, 9),
            ("звезда", 240_000, 280_000, 11)
        ])
        try await store.assign(.new("Туман"), to: .group(11), in: key, externalID: "fog")
        try await store.assign(.new("Лёд"), to: .turn("remote-0"), in: key, externalID: "ice")
        let ice = try #require(try await store.review(key).authors["remote-0"])
        try await store.assign(.existing(ice.id), to: .turn("remote-1"), in: key)
        let beforeOverride = try await store.review(key)
        #expect(beforeOverride.meeting.turns.map(\.text) == ["луна море", "ветер", "звезда"])
        try await store.assign(.new("Снег"), to: .turn("remote-0"), in: key, externalID: "snow")
        try await store.assign(.existing(ice.id), to: .turn("remote-2"), in: key)

        let preSplit = try await store.review(key)
        #expect(preSplit.meeting.turns.map(\.text) == ["луна море", "ветер", "звезда"])
        #expect(preSplit.meeting.turns.map(preSplit.author) == ["Снег", "Лёд", "Туман"])

        // Confirm the pre-split override has no pinned selectedWords yet.
        let unpinnedBeforeSplit = try await store.disk.db.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM assignments a JOIN people p ON p.id=a.person
                WHERE p.externalID='snow' AND a.selectedWords IS NULL
                """)
        }
        #expect(unpinnedBeforeSplit == 1)

        let operation = UUID(), target = UUID()
        _ = try await store.splitRecording(key.meetingID, at: cut, into: target, operation: operation)
        #expect(try await store.forget(externalID: "ice") == [key.meetingID, target])
        try await store.finishSplit(operation, appCommitted: false)

        let afterRollback = try await store.review(key)
        #expect(afterRollback.meeting.turns.map(\.text) == ["луна море", "ветер", "звезда"])
        #expect(afterRollback.meeting.turns.map(afterRollback.author) == ["Снег", "Голос 9", "Туман"])
        #expect(afterRollback.meeting.people.allSatisfy { $0.externalID != "ice" })
        try await verifyFiles(store, [key.meetingID])
        try await store.close()
    }

    @Test func splitRejectionAfterForgetInSecondHalfChainedAndAsidePreservesAuthorship() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())

        // Case 1: chained forget (A -> B -> C) on words wholly after the split cut, with reopen before rejection.
        let chainedKey = try await multiVoiceCall(store, words: [
            ("луна", 10_000, 40_000, 4),
            ("море", 160_000, 180_000, 5),
            ("ветер", 200_000, 220_000, 7),
            ("звезда", 250_000, 280_000, 9)
        ])
        try await store.assign(.new("Первый"), to: .turn("remote-1"), in: chainedKey, externalID: "first")
        let first = try #require(try await store.review(chainedKey).authors["remote-1"])
        try await store.assign(.existing(first.id), to: .turn("remote-2"), in: chainedKey)
        try await store.assign(.new("Второй"), to: .turn("remote-1"), in: chainedKey, externalID: "second")
        let second = try #require(try await store.review(chainedKey).authors["remote-1"])
        try await store.assign(.existing(second.id), to: .turn("remote-3"), in: chainedKey)
        try await store.assign(.new("Третий"), to: .turn("remote-1"), in: chainedKey, externalID: "third")
        #expect(try await store.review(chainedKey).meeting.turns.map(\.text) == ["луна", "море ветер звезда"])

        let op1 = UUID(), target1 = UUID()
        _ = try await store.splitRecording(chainedKey.meetingID, at: 150_000, into: target1, operation: op1)
        #expect(try await store.forget(externalID: "first") == [chainedKey.meetingID, target1])
        #expect(try await store.forget(externalID: "second") == [chainedKey.meetingID, target1])
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await reopened.finishSplit(op1, appCommitted: false)
        let restored = try await reopened.review(chainedKey)
        #expect(restored.meeting.turns.map(\.text) == ["луна", "море ветер звезда"])
        #expect(restored.meeting.turns.map(restored.author) == ["Голос 4", "Третий"])
        #expect(restored.meeting.people.map(\.externalID) == ["third"])

        // Follow-up split and commit on the restored meeting keeps exact authorship across the cut.
        let target2 = try await reopened.splitAnalysis(chainedKey.meetingID, at: 230_000).meetingID
        let leftReview = try await reopened.review(chainedKey)
        #expect(leftReview.meeting.turns.map(\.text) == ["луна", "море ветер"])
        #expect(leftReview.meeting.turns.map(leftReview.author) == ["Голос 4", "Третий"])
        let rightRun = try await reopened.analysisRun(for: target2)
        let rightReview = try await reopened.review(rightRun.key)
        #expect(rightReview.meeting.turns.map(\.text) == ["звезда"])
        #expect(rightReview.meeting.turns.map(rightReview.author) == ["Третий"])

        // Case 2: forgetting a mid-span edit must not let a later edit absorb the forgotten words on rollback.
        let asideKey = try await multiVoiceCall(reopened, words: [
            ("раз", 10_000, 30_000, 4),
            ("да", 40_000, 55_000, 4),
            ("нет", 60_000, 75_000, 4),
            ("точно", 80_000, 95_000, 4),
            ("два", 110_000, 130_000, 4),
            ("три", 220_000, 260_000, 7)
        ])
        // Assign words 1...3 to "Гость" inside voice 4's span, then add an unpinned edit over 0...4
        // (matching only voice 4: [0, 4]) for "Хозяин".
        try await reopened.disk.db.write { db in
            let meeting = asideKey.meetingID.uuidString
            let run = asideKey.runID.uuidString
            let guest = UUID().uuidString
            let host = UUID().uuidString
            try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?),(?,?,?,?)",
                           arguments: [guest, meeting, "Гость", "guest", host, meeting, "Хозяин", "host"])
            try db.execute(sql: """
                INSERT INTO assignments(id,run,turn,lastWord,person) VALUES (\(MeetingStore.nextAssignment),?,'remote-1',3,?)
                """, arguments: [run, guest])
            try db.execute(sql: """
                INSERT INTO assignments(id,run,turn,lastWord,person) VALUES (\(MeetingStore.nextAssignment),?,'remote-0',4,?)
                """, arguments: [run, host])
        }
        let asideBefore = try await reopened.review(asideKey)
        #expect(asideBefore.meeting.turns.map(\.text) == ["раз", "да нет точно", "два", "три"])
        #expect(asideBefore.meeting.turns.map(asideBefore.author) == ["Хозяин", "Гость", "Хозяин", "Голос 7"])

        let opAside = UUID(), targetAside = UUID()
        _ = try await reopened.splitRecording(asideKey.meetingID, at: 150_000, into: targetAside, operation: opAside)
        #expect(try await reopened.forget(externalID: "guest") == [asideKey.meetingID, targetAside])
        try await reopened.finishSplit(opAside, appCommitted: false)

        let asideAfter = try await reopened.review(asideKey)
        #expect(asideAfter.meeting.turns.map(\.text) == ["раз", "да нет точно", "два", "три"])
        #expect(asideAfter.meeting.turns.map(asideAfter.author) == ["Хозяин", "Голос 4", "Хозяин", "Голос 7"])
        #expect(asideAfter.meeting.people.allSatisfy { $0.externalID != "guest" })

        // Case 3: confirming a pending split after forget keeps surviving authorship on both halves.
        let confirmKey = try await multiVoiceCall(reopened, words: [
            ("луна", 10_000, 40_000, 4),
            ("море", 110_000, 140_000, 7),
            ("ветер", 170_000, 200_000, 9),
            ("звезда", 240_000, 280_000, 11)
        ])
        try await reopened.assign(.new("Лёд"), to: .turn("remote-0"), in: confirmKey, externalID: "ice-confirm")
        let iceConfirm = try #require(try await reopened.review(confirmKey).authors["remote-0"])
        try await reopened.assign(.existing(iceConfirm.id), to: .turn("remote-1"), in: confirmKey)
        try await reopened.assign(.existing(iceConfirm.id), to: .turn("remote-2"), in: confirmKey)
        try await reopened.assign(.new("Снег"), to: .turn("remote-0"), in: confirmKey, externalID: "snow-confirm")
        let opConfirm = UUID(), targetConfirm = UUID()
        _ = try await reopened.splitRecording(confirmKey.meetingID, at: 150_000, into: targetConfirm, operation: opConfirm)
        #expect(try await reopened.forget(externalID: "ice-confirm") == [confirmKey.meetingID, targetConfirm])
        try await reopened.finishSplit(opConfirm, appCommitted: true)

        let confirmLeft = try await reopened.review(confirmKey)
        #expect(confirmLeft.meeting.turns.map(\.text) == ["луна море"])
        #expect(confirmLeft.meeting.turns.map(confirmLeft.author) == ["Снег"])
        #expect(confirmLeft.meeting.people.map(\.externalID) == ["snow-confirm"])
        let confirmRightRun = try await reopened.analysisRun(for: targetConfirm)
        let confirmRight = try await reopened.review(confirmRightRun.key)
        #expect(confirmRight.meeting.turns.map(\.text) == ["ветер", "звезда"])
        #expect(confirmRight.meeting.turns.map(confirmRight.author) == ["Снег", "Голос 11"])
        #expect(confirmRight.meeting.people.map(\.externalID) == ["snow-confirm"])
        try await reopened.close()
    }

    @Test(arguments: [TrimEdge.before, .after])
    func trimAndRestoreRejectionAfterForgetPreservesLineEditAuthorship(edge: TrimEdge) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await multiVoiceCall(store, words: [
            ("луна", 10_000, 40_000, 4),
            ("море", 110_000, 140_000, 7),
            ("ветер", 170_000, 200_000, 9),
            ("звезда", 240_000, 280_000, 11)
        ])
        // First trim off the last word and confirm so we also have a piece to test pending restore rollback.
        let setupTrim = UUID()
        let piece = try await store.trimRecording(key.meetingID, .after, at: 220_000, operation: setupTrim)
        try await store.finishSplit(setupTrim, appCommitted: true)

        try await store.assign(.new("Лёд"), to: .turn("remote-0"), in: key, externalID: "ice")
        let ice = try #require(try await store.review(key).authors["remote-0"])
        try await store.assign(.existing(ice.id), to: .turn("remote-1"), in: key)
        try await store.assign(.new("Снег"), to: .turn("remote-0"), in: key, externalID: "snow")

        // Pending trim -> forget -> Since rejects -> rollback preserves merged authorship.
        let trimOp = UUID()
        _ = try await store.trimRecording(key.meetingID, edge, at: 150_000, operation: trimOp)
        #expect(try await store.forget(externalID: "ice") == [key.meetingID])
        try await store.finishSplit(trimOp, appCommitted: false)

        let afterTrimRollback = try await store.review(key)
        #expect(afterTrimRollback.meeting.turns.map(\.text) == ["луна море", "ветер"])
        #expect(afterTrimRollback.meeting.turns.map(afterTrimRollback.author) == ["Снег", "Голос 9"])

        // Now repeat for a pending restorePiece -> forget -> Since rejects.
        try await store.assign(.new("Иней"), to: .turn("remote-0"), in: key, externalID: "frost")
        let frost = try #require(try await store.review(key).authors["remote-0"])
        try await store.assign(.existing(frost.id), to: .turn("remote-2"), in: key)
        try await store.assign(.new("Свет"), to: .turn("remote-0"), in: key, externalID: "light")
        #expect(try await store.review(key).meeting.turns.map(\.text) == ["луна море ветер"])

        let restoreOp = UUID()
        _ = try await store.restorePiece(piece.meetingID, to: key.meetingID, operation: restoreOp)
        #expect(try await store.forget(externalID: "frost") == [key.meetingID])
        try await store.finishSplit(restoreOp, appCommitted: false)

        let afterRestoreRollback = try await store.review(key)
        #expect(afterRestoreRollback.meeting.turns.map(\.text) == ["луна море ветер"])
        #expect(afterRestoreRollback.meeting.turns.map(afterRestoreRollback.author) == ["Свет"])
        #expect(afterRestoreRollback.meeting.people.allSatisfy { $0.externalID != "frost" && $0.externalID != "ice" })
        try await store.close()
    }
}
