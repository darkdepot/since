import Foundation
import GRDB
import os
import Testing
import WhisprCore
@testable import WhisprMeetings

extension MeetingTrimTests {
    func split(_ store: MeetingStore, _ id: UUID, at cut: Int64) async throws -> (UUID, [String: String]) {
        let operation = UUID(), target = UUID()
        let edit = try await store.splitRecording(id, at: cut, into: target, operation: operation)
        try await store.finishSplit(operation, meetCommitted: true)
        return (target, edit.people)
    }

    func merge(_ store: MeetingStore, _ first: UUID, _ second: UUID, _ people: [String: String]) async throws {
        let operation = UUID()
        let edit = try await store.mergeRecording(first, second, people: people, operation: operation,
                                                  now: now.addingTimeInterval(100))
        #expect(edit.kind == .merge && edit.source == first && edit.meetingID == second)
        try await store.finishSplit(operation, meetCommitted: true)
    }

    func expectNames(_ store: MeetingStore, _ key: ReviewKey, _ expected: [String?],
                     sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let review = try await store.review(key)
        let people = Dictionary(uniqueKeysWithValues: review.meeting.people.map { ($0.id, $0.name) })
        let run = key.runID.uuidString
        // Resolved author of every remote word, before short lines are folded into their neighbours.
        let authors = try await store.disk.db.read { db in
            try MeetingStore.splitHistory(db, run, MeetingStore.numberedWords(db, run: run, channel: "remote")).authors
        }
        let names = authors.map { author -> String? in
            switch author {
            case .person(let id): people[id]
            case .voice(let voice): review.groupNames[voice]?.name
            default: nil
            }
        }
        #expect(names == expected, sourceLocation: sourceLocation)
    }

    @Test func undoSplitReturnsEveryWordSampleAndEachPartsNames() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Лес"), to: .group(7), in: key)
        try await store.assign(.new("Залив"), to: .turn("remote-5"), in: key)
        let (second, people) = try await split(store, id, at: 300_000)
        let part = try await store.analysisRun(for: second).key
        // The same voice gets another name in the second part, and an unnamed voice gets a new person.
        try await store.assign(.new("Река"), to: .group(7), in: part)
        try await store.assign(.new("Гора"), to: .group(8), in: part)
        try await expectNames(store, part, ["Гора", "Река", "Залив"])
        try await merge(store, id, second, people)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        // The voice named only in the second part keeps its name everywhere; the renamed voice keeps each part's name.
        try await expectNames(store, key, ["Лес", "Гора", "Лес", "Гора", "Река", "Залив"])
        #expect(try await store.closedMeetingIDs() == [id])
        #expect(try await store.pendingSplit() == nil)
        #expect(!files.fileExists(atPath: store.disk.folder(second).path))
        try await store.disk.db.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE meeting=?", arguments: [second.uuidString]) == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM people WHERE meeting=?", arguments: [second.uuidString]) == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM cut_words") == 0)
            #expect(try !db.tableExists("original_words"))
        }
        // The joined meeting can be split again at the same place.
        let (again, _) = try await split(store, id, at: 300_000)
        try await check(store, try await store.analysisRun(for: again).key, [3, 4, 5])
        try await store.close()
    }

    /// Undo split and restore place cloned WAVs; deleting the meeting afterwards leaves no audio file.
    @Test func deletionAfterUndoSplitAndRestoreLeavesNoAudio() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let piece = try await trim(store, id, .before, 100_000)
        let (second, people) = try await split(store, id, at: 200_000)
        try await merge(store, id, second, people)
        try await restore(store, id, piece)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        func audio() throws -> [String] {
            let entries = try #require(files.enumerator(at: store.root, includingPropertiesForKeys: nil))
            return entries.compactMap { ($0 as? URL)?.lastPathComponent }.filter { $0.hasSuffix(".wav") }
        }
        let recording = try await store.recording(id)
        #expect(try audio().count == recording.tracks.flatMap(\.parts).count, "No stray names after the returns")
        try await store.deleteMeeting(id)
        #expect(try audio() == [])
        #expect(!files.fileExists(atPath: store.disk.folder(id).path))
        try await store.close()
    }

    /// A split in the middle of a phrase and its undo leave the phrase one line again.
    @Test func undoSplitInTheMiddleOfAPhraseKeepsItOneLine() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { [tokens] db in
            let run = key.runID.uuidString
            try db.execute(sql: "DELETE FROM turns WHERE run=?", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',0,580000,7,?,0,1)",
                           arguments: [run, tokens.joined(separator: " ")])
        }
        let phrase = try await store.review(key).meeting.turns.map(\.text)
        #expect(phrase == [tokens.joined(separator: " ")])
        let (second, people) = try await split(store, id, at: 300_000)
        #expect(try await store.review(key).meeting.turns.map(\.text) == [tokens[0...2].joined(separator: " ")])
        try await merge(store, id, second, people)
        let joined = try await store.review(key).meeting.turns
        #expect(joined.map(\.text) == phrase)
        #expect(joined.map(\.id) == ["remote-0"])
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.close()
    }

    @Test func returnedPieceOfTheSecondPartKeepsItsNameForARenamedVoice() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Лес"), to: .group(8), in: key)
        let (second, people) = try await split(store, id, at: 300_000)
        let part = try await store.analysisRun(for: second).key
        try await store.assign(.new("Гора"), to: .group(8), in: part)
        let tail = try await trim(store, second, .after, 200_000)
        try await merge(store, id, second, people)
        try await expectNames(store, key, [nil, "Лес", nil, "Гора", nil])
        try await restore(store, id, tail)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await expectNames(store, key, [nil, "Лес", nil, "Гора", nil, "Гора"])
        try await store.close()
    }

    @Test func rejectedUndoSplitLeavesBothPartsAfterRestart() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        var store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let (second, people) = try await split(store, id, at: 300_000)
        let part = try await store.analysisRun(for: second).key
        try await store.assign(.new("Гора"), to: .group(8), in: part)
        let operation = UUID()
        _ = try await store.mergeRecording(id, second, people: people, operation: operation, now: now)
        try await store.close()
        store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(try await store.pendingSplit()?.kind == .merge)
        try await store.finishSplit(operation, meetCommitted: false)
        try await check(store, key, [0, 1, 2])
        try await check(store, part, [3, 4, 5])
        try await expectNames(store, part, ["Гора", nil, "Гора"])
        #expect(Set(try await store.closedMeetingIDs()) == [id, second])
        try await merge(store, id, second, people)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await expectNames(store, key, [nil, "Гора", nil, "Гора", nil, "Гора"])
        try await store.close()
    }

    @Test(arguments: [WritePoint.splitPrepared, .splitStaged, .splitCleanup, .splitFileRemoved])
    func interruptedUndoSplitKeepsAudioNamesAndPieces(_ point: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let armed = OSAllocatedUnfairLock(initialState: false)
        var store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, event in
            guard event == point else { return }
            if armed.withLock({ armed in defer { armed = false }; return armed }) { throw MeetingAudioError.unavailable }
        }
        try await store.assign(.new("Лес"), to: .turn("remote-5"), in: key)
        let (second, people) = try await split(store, id, at: 300_000)
        let part = try await store.analysisRun(for: second).key
        let head = try await trim(store, second, .before, 100_000)
        armed.withLock { $0 = true }
        let operation = UUID()
        if point == .splitPrepared || point == .splitStaged {
            await #expect(throws: MeetingAudioError.self) {
                try await store.mergeRecording(id, second, people: people, operation: operation, now: now)
            }
            try await check(store, key, [0, 1, 2])
            try await check(store, part, [4, 5])
            try await expectNames(store, part, [nil, "Лес"])
            #expect(try await store.cutPieces(second, now: now).map(\.id) == [head])
            #expect(try await store.pendingSplit() == nil)
            try await merge(store, id, second, people)
        } else {
            _ = try await store.mergeRecording(id, second, people: people, operation: operation, now: now)
            await #expect(throws: MeetingAudioError.self) {
                try await store.finishSplit(operation, meetCommitted: true)
            }
            // Meet already shows one meeting. It stays readable while the cleanup waits.
            try await check(store, key, [0, 1, 2, 4, 5])
            try await store.close()
            store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        }
        try await check(store, key, [0, 1, 2, 4, 5])
        try await expectNames(store, key, [nil, nil, nil, nil, "Лес"])
        #expect(try await store.closedMeetingIDs() == [id])
        #expect(!files.fileExists(atPath: store.disk.folder(second).path))
        // The second part's piece now belongs to the joined meeting and returns into the middle.
        #expect(try await store.cutPieces(id, now: now).map(\.id) == [head])
        try await restore(store, id, head)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.close()
    }

    @Test(arguments: [false, true])
    func undoSplitBetweenReturnsOfTwoHeadTrims(firstPieceFirst: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Лес"), to: .group(7), in: key)
        let a = try await trim(store, id, .before, 100_000)
        let b = try await trim(store, id, .before, 100_000)
        let (second, people) = try await split(store, id, at: 200_000)
        let part = try await store.analysisRun(for: second).key
        try await store.assign(.new("Гора"), to: .group(8), in: part)
        try await store.assign(.new("Река"), to: .group(7), in: part)
        try await check(store, part, [4, 5])
        try await restore(store, id, firstPieceFirst ? a : b)
        try await merge(store, id, second, people)
        try await check(store, key, firstPieceFirst ? [0, 2, 3, 4, 5] : [1, 2, 3, 4, 5])
        try await restore(store, id, firstPieceFirst ? b : a)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await expectNames(store, key, ["Лес", "Гора", "Лес", "Гора", "Река", "Гора"])
        #expect(try await store.cutPieces(id, now: now).isEmpty)
        try await store.close()
    }

    @Test func undoSplitRefusesAPartReprocessedAfterTheSplit() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let (second, people) = try await split(store, id, at: 300_000)
        #expect(try await !store.partProcessedAgainSinceSplit(id, second))
        _ = try await store.createTrial(for: second, mode: .offline, cleanEcho: false)
        #expect(try await store.partProcessedAgainSinceSplit(id, second))
        await #expect(throws: MeetingAudioError.self) {
            try await store.mergeRecording(id, second, people: people, operation: UUID(), now: now)
        }
        try await check(store, key, [0, 1, 2])
        #expect(try await store.pendingSplit() == nil)
        try await store.close()
    }

    @Test(arguments: [false, true])
    func undoSplitRefusesAPartContinuedAfterTheSplit(continueFirst: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let id = try await call(store).meetingID
        let (second, people) = try await split(store, id, at: 300_000)
        // A calendar re-record of one part, joined and processed.
        let continued = continueFirst ? id : second
        let extra = try await call(store).meetingID
        try await store.appendRecording(extra, to: continued, at: try await store.recording(continued).durationUS)
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='complete' WHERE meeting=?", arguments: [continued.uuidString])
        }
        #expect(try await store.partProcessedAgainSinceSplit(id, second))
        await #expect(throws: MeetingAudioError.self) {
            try await store.mergeRecording(id, second, people: people, operation: UUID(), now: now)
        }
        #expect(try await store.pendingSplit() == nil)
        #expect(Set(try await store.closedMeetingIDs()) == [id, second])
        try await store.close()
    }

    @Test func rejectedUndoSplitRemovesThePinsItAddedToPieces() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Лес"), to: .group(8), in: key)
        let (second, people) = try await split(store, id, at: 300_000)
        let part = try await store.analysisRun(for: second).key
        try await store.assign(.new("Гора"), to: .group(8), in: part)
        let tail = try await trim(store, second, .after, 200_000)
        func pieceRows() async throws -> [String] {
            try await store.disk.db.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM cut_assignments WHERE piece=? ORDER BY id", arguments: [tail.uuidString])
                    .map(\.description)
            }
        }
        let before = try await pieceRows()
        let operation = UUID()
        _ = try await store.mergeRecording(id, second, people: people, operation: operation, now: now)
        #expect(try await pieceRows().count > before.count)
        try await store.finishSplit(operation, meetCommitted: false)
        #expect(try await pieceRows() == before)
        // The returned piece follows the second part's current group name, not a pin left by the undo.
        try await store.assign(.new("Река"), to: .group(8), in: part)
        try await restore(store, second, tail)
        try await check(store, part, [3, 4, 5])
        try await expectNames(store, part, ["Река", nil, "Река"])
        try await store.close()
    }

    @Test func undoSplitKeepsDamagedAudioTheSecondPartPreserved() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let id = try await call(store).meetingID
        let original = try await store.recording(id).tracks[1].parts[2].file
        var damaged = try Data(contentsOf: original)
        damaged[44] ^= 1
        try damaged.write(to: original)
        let (second, people) = try await split(store, id, at: 300_000)
        let kept = store.disk.folder(second).appending(path: "Quarantine")
        #expect(try files.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil).count == 1)
        try await merge(store, id, second, people)
        #expect(!files.fileExists(atPath: store.disk.folder(second).path))
        let saved = try files.contentsOfDirectory(at: store.disk.folder(id).appending(path: "Quarantine"),
                                                  includingPropertiesForKeys: nil)
        try #require(saved.count == 1)
        #expect(try Data(contentsOf: saved[0]) == damaged)
        try await store.deleteMeeting(id)
        #expect(!files.fileExists(atPath: saved[0].path))
        try await store.close()
    }
}

extension MeetingTrimTests {
    /// A split inside a word clips it in the first part; undo returns the word whole
    /// on both the own and the remote track, with its text, start and end, and leaves its twin with the same start as it was.
    @Test func undoSplitInsideAWordReturnsItWhole() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let run = key.runID.uuidString
        try await store.disk.db.write { db in
            // One frame may decode two words with the same start; only the one crossing the boundary is clipped.
            try db.execute(sql: "INSERT INTO words VALUES (?,'mic',0,'ownTwin',120000,140000)", arguments: [run])
            try db.execute(sql: "INSERT INTO words VALUES (?,'mic',1,'ownWord',120000,190000)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'mic-0','mic',120000,190000,NULL,'ownTwin ownWord',0,NULL)", arguments: [run])
        }
        func rows() async throws -> [String] {
            try await store.disk.db.read { db in
                try String.fetchAll(db, sql: """
                    SELECT channel||' '||ordinal||' '||text||' '||startUS||' '||endUS FROM words WHERE run=? ORDER BY channel,ordinal
                    """, arguments: [run])
                    + String.fetchAll(db, sql: """
                    SELECT id||' '||startUS||' '||endUS||' '||coalesce(speaker,'')||' '||text FROM turns WHERE run=? ORDER BY channel,id
                    """, arguments: [run])
            }
        }
        let original = try await rows()
        // «plum1» on the remote track and «ownWord» on the own track both cross 150 ms.
        let (second, people) = try await split(store, id, at: 150_000)
        #expect(try await rows() != original)
        try await merge(store, id, second, people)
        #expect(try await rows() == original)
        try await store.close()
    }
}
