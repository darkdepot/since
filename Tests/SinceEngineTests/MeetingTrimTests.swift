import Foundation
import GRDB
import os
import Testing
@testable import WhisprAnalysis
import WhisprCore
@testable import WhisprMeetings

struct MeetingTrimTests {
    let files = FileManager.default
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let tokens = ["apricot0", "plum1", "pear2", "peach3", "melon4", "lime5"]

    @Test func expiryRemovesOnlyUnreferencedNamesAndLinksFromEveryCopy() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE turns SET speaker=7+startUS/100000")
            try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups SELECT run,speaker FROM turns")
        }
        try await store.assign(.new("GoneRiver"), to: .turn("remote-0"), in: key, externalID: "gone-river-link")
        try await store.assign(.new("KeptLake"), to: .turn("remote-4"), in: key)
        let author = try #require(try await store.review(key).authors["remote-4"])
        try await store.assign(.existing(author.id), to: .turn("remote-1"), in: key, externalID: "gone-lake-link")
        let old = try await backup(store)
        _ = try await trim(store, id, .before, 200_000)
        let recent = try await backup(store)
        try await store.expireCutPieces(now: now.addingTimeInterval(30 * 86_400))
        let review = try await store.review(key)
        #expect(review.meeting.people.map(\.name) == ["KeptLake"])
        #expect(review.authors["remote-2"]?.name == "KeptLake")
        #expect(review.authors["remote-2"]?.externalID == nil)
        try verifyErased(f.root, ["GoneRiver", "gone-river-link", "gone-lake-link"])
        for file in [old, recent] {
            let db = try DatabaseQueue(path: file.path)
            try await db.read { db throws -> Void in
                #expect(try String.fetchAll(db, sql: "SELECT name FROM people") == ["KeptLake"])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM assignments") == 1)
            }
            try db.close()
        }
        try await store.close()
    }

    @Test(arguments: [false, true])
    func publishedTrialInheritsHiddenWordsAndSpeakerEdits(cleanEcho: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE turns SET speaker=9 WHERE startUS=0")
            try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups SELECT run,speaker FROM turns")
            try db.execute(sql: "INSERT INTO words VALUES (?,'mic',0,'hiddenMic',10000,20000)", arguments: [key.runID.uuidString])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'mic-0','mic',10000,20000,NULL,'hiddenMic',0,NULL)",
                           arguments: [key.runID.uuidString])
        }
        try await store.assign(.new("HiddenLine"), to: .turn("remote-0"), in: key)
        let piece = try await trim(store, id, .before, 200_000)
        let trial = try await store.createTrial(for: id, mode: .offline, cleanEcho: cleanEcho)
        let queue = ProcessingQueue(store: store, makeCleaner: { EchoCleaner { mic, _ in mic } },
                                    transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in
            [Activity(group: 4, span: Span(0, 400_000)!)]
        })
        try await queue.processTrial(trial)
        try await store.publishTrial(trial)
        #expect(try await store.analysisRun(for: id).key == trial)
        try await store.assign(.new("NewLine"), to: .turn("remote-0"), in: trial)
        try await restore(store, id, piece)
        try await check(store, trial, [0, 1, 2, 3, 4, 5])
        let review = try await store.review(trial)
        #expect(review.authors["remote-0"]?.name == "HiddenLine")
        #expect(review.authors["remote-2"]?.name == "NewLine")
        #expect(try await store.transcript(trial).first?.text == tokens[0])
        #expect(try await store.analysisRun(trial).echo == (cleanEcho ? EchoProcessing.marker : nil))
        #expect(try await store.analysisInputs(trial).0.map(\.text) == ["hiddenMic"])
        #expect(try await store.sourceTurns(trial).contains { $0.text == "hiddenMic" })
        try await store.close()
    }

    @Test func appendExtendsTrimmedClockAndAllowsAnotherCut() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let tail = try await trim(store, id, .after, 400_000)
        let part = try await call(store)
        try await store.appendRecording(part.meetingID, to: id, at: 400_000)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            guard track.channel == .remote else { return ([], 0) }
            return ([TimedWord(text: "afterJoin", span: Span(500_000, 560_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 1_000_000)!)] })
        try await queue.process(meeting: id)
        let next = try await trim(store, id, .after, 800_000)
        try await restore(store, id, tail)
        try await restore(store, id, next)
        let joined = try await store.analysisRun(for: id).key
        #expect(try await store.analysisInputs(joined).1.map(\.text) == ["melon4", "lime5", "afterJoin"])
        #expect(try await store.recording(id).durationUS == 1_200_000)
        try await store.close()
    }

    @Test(arguments: [TrimEdge.before, .after])
    func crossingWordRegainsOriginalEndWhenAudioReturns(_ edge: TrimEdge) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let piece = try await trim(store, id, edge, 150_000)
        if edge == .after {
            #expect(try await store.analysisInputs(key).1.last?.span.endUS == 150_000)
        }
        try await restore(store, id, piece)
        #expect(try await store.analysisInputs(key).1[1].span == Span(100_000, 180_000))
        #expect(try await store.sourceTurns(key)[1].span == Span(100_000, 180_000))
        try await store.close()
    }

    @Test(arguments: [false, true])
    func repeatedTrimInsideOneWordOnlyExtendsAcrossReturnedAudio(expireTail: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let tail = try await trim(store, id, .after, 150_000)
        let middle = try await trim(store, id, .after, 125_000, offset: 60)
        let deadline = now.addingTimeInterval(30 * 86_400)
        if expireTail {
            try await store.expireCutPieces(now: deadline)
        } else {
            try await restore(store, id, tail)
        }
        #expect(try await store.analysisInputs(key).1[1].span.endUS == 125_000)
        let op = UUID()
        _ = try await store.restorePiece(middle, to: id, operation: op, now: deadline)
        try await store.finishSplit(op, meetCommitted: true)
        let end: Int64 = expireTail ? 150_000 : 180_000
        #expect(try await store.analysisInputs(key).1[1].span.endUS == end)
        #expect(try await store.sourceTurns(key)[1].span.endUS == end)
        #expect(try await store.recording(id).durationUS == (expireTail ? 150_000 : 600_000))
        try await store.close()
    }

    // Build the synthetic call once. Only immutable bytes are shared. Each case
    // opens its own catalog and WAV files, without repeating every migration.
    static let sample = Task {
        let source = ReviewFixture()
        let files = FileManager.default
        defer { try? files.removeItem(at: source.root) }
        let store = try await MeetingStore.open(in: source.directory, deadlineClock: TestRecordingClock())
        let key = try await MeetingTrimTests().call(store)
        try await store.close()
        var contents: [String: Data] = [:]
        for path in try files.subpathsOfDirectory(atPath: source.root.path)
            where path == "localcalls.sqlite" || path.hasSuffix(".wav") {
            contents[path] = try Data(contentsOf: source.root.appending(path: path))
        }
        return (key, contents)
    }

    func prepareCall(_ fixture: ReviewFixture) async throws -> ReviewKey {
        let (key, contents) = try await Self.sample.value
        for (path, data) in contents {
            let file = fixture.root.appending(path: path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        return key
    }

    func call(_ store: MeetingStore) async throws -> ReviewKey {
        let recorder = try await store.createRecording()
        for ch in [Channel.mic, .remote] {
            for n in 0..<3 {
                let pcm = (1...4_800).map { Int16((n * 4_800 + $0) * (ch == .mic ? 1 : -1)) }
                try await recorder.requireAccepted(pcm, channel: ch, startUS: Int64(n * 200_000))
                try await recorder.requireCheckpoint(ch, atLeast: Int64((n + 1) * 200_000))
            }
        }
        _ = try await recorder.waitForClose(endUS: 600_000)
        let key = try await store.analysisRun(for: recorder.id).key
        try await store.disk.db.write { [tokens] db in
            let run = key.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7),(?,8)", arguments: [run, run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,600000)", arguments: [run])
            for (n, text) in tokens.enumerated() {
                let start = n * 100_000
                try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                               arguments: [run, n, text, start, start + 80_000])
                try db.execute(sql: "INSERT INTO turns VALUES (?,?,'remote',?,?,?,?,0,1)",
                               arguments: [run, "remote-\(n)", start, start + 80_000, 7 + n % 2, text])
            }
        }
        return key
    }

    func check(_ store: MeetingStore, _ key: ReviewKey, _ indices: [Int]) async throws {
        let words = try await store.analysisInputs(key).1
        #expect(words.map(\.text) == indices.map { tokens[$0] })
        #expect(words.map(\.span.startUS) == indices.indices.map { Int64($0 * 100_000) })
        let length = Int64(indices.count * 100_000)
        #expect(try await store.recording(key.meetingID).durationUS == length)
        for ch in [Channel.mic, .remote] {
            let actual = try await store.samples(key.meetingID, channel: ch, range: Span(0, length)!)
            let expected = indices.flatMap { n in (1...2_400).map { Int16((n * 2_400 + $0) * (ch == .mic ? 1 : -1)) } }
            #expect(actual.elementsEqual(expected))
        }
    }

    @Test func trimKeepsBoundaryAndHidesThePieceFromAllActiveQueries() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let id = key.meetingID
        let operation = UUID()
        let trim = try await store.trimRecording(id, .before, at: 100_000, operation: operation, now: now)
        try await store.finishSplit(operation, meetCommitted: true)
        try await check(store, key, [1, 2, 3, 4, 5])
        #expect(try await store.transcript(key).first?.span.startUS == 0)
        #expect(try await store.closedMeetingIDs() == [id])
        #expect(try await store.reviewChoices().map(\.run.key) == [key])
        #expect(try await store.review(key).meeting.turns.allSatisfy { !$0.text.contains(tokens[0]) })
        try await store.disk.db.read { db throws -> Void in
            for table in ["words", "turns"] {
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE text LIKE '%apricot0%'") == 0)
            }
        }
        let pieces = try await store.cutPieces(id, now: now)
        #expect(pieces.map(\.id) == [trim.meetingID])
        #expect(pieces.first?.ranges == [Span(0, 100_000)!])
        let tail = try await store.trimRecording(id, .after, at: 380_000, operation: UUID(), now: now)
        try await store.finishSplit(tail.operation, meetCommitted: true)
        #expect(try await store.analysisInputs(key).1.last?.text == tokens[4])
        #expect(try await store.recording(id).durationUS == 380_000)
        try await store.close()
    }
}

extension MeetingTrimTests {
    func trim(_ store: MeetingStore, _ id: UUID, _ edge: TrimEdge, _ us: Int64, offset: Double = 0) async throws -> UUID {
        let result = try await store.trimRecording(id, edge, at: us, operation: UUID(), now: now.addingTimeInterval(offset))
        try await store.finishSplit(result.operation, meetCommitted: true)
        return result.meetingID
    }

    func restore(_ store: MeetingStore, _ meeting: UUID, _ piece: UUID) async throws {
        let operation = UUID()
        _ = try await store.restorePiece(piece, to: meeting, operation: operation, now: now.addingTimeInterval(100))
        try await store.finishSplit(operation, meetCommitted: true)
    }

    @Test(arguments: [false, true])
    func twoPrefixesRestoreInEitherOrderWithoutOverwritingLaterEdits(first: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Лес"), to: .turn("remote-0"), in: key)
        let a = try await trim(store, id, .before, 100_000)
        let b = try await trim(store, id, .before, 100_000)
        try await store.assign(.new("Залив"), to: .turn("remote-0"), in: key)
        try await store.assign(.new("Гора"), to: .group(8), in: key)
        try await restore(store, id, first ? a : b)
        try await check(store, key, first ? [0, 2, 3, 4, 5] : [1, 2, 3, 4, 5])
        try await restore(store, id, first ? b : a)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        let review = try await store.review(key)
        #expect(review.authors["remote-0"]?.name == "Лес")
        #expect(review.authors["remote-2"]?.name == "Залив")
        #expect(review.groupNames[8]?.name == "Гора")
        #expect(try await store.cutPieces(id, now: now).isEmpty)
        try await store.close()
    }

    @Test(arguments: [false, true])
    func disjointPieceDoesNotConsumeItsNeighbour(first: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let a = try await trim(store, id, .before, 100_000)
        let b = try await trim(store, id, .before, 100_000)
        try await restore(store, id, a)
        let c = try await trim(store, id, .before, 200_000)
        let pieces = try await store.cutPieces(id, now: now)
        #expect(pieces.first { $0.id == c }?.ranges == [Span(0, 100_000)!, Span(200_000, 300_000)!])
        try await restore(store, id, first ? b : c)
        try await check(store, key, first ? [1, 3, 4, 5] : [0, 2, 3, 4, 5])
        try await restore(store, id, first ? c : b)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.close()
    }

    @Test(arguments: [
        (restoreTailFirst: false, trimDisjointPiece: false),
        (restoreTailFirst: false, trimDisjointPiece: true),
        (restoreTailFirst: true, trimDisjointPiece: false)
    ])
    func backupPreservesSourceWordOrderAcrossNonAdjacentRanges(
        _ scenario: (restoreTailFirst: Bool, trimDisjointPiece: Bool)
    ) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { db in
            try db.execute(sql: """
                UPDATE turns SET speaker=CASE startUS
                    WHEN 0 THEN 7 WHEN 100000 THEN 8 WHEN 200000 THEN 7
                    WHEN 300000 THEN 9 WHEN 400000 THEN 9 ELSE 10 END
                """)
            try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups SELECT run,speaker FROM turns")
        }
        if scenario.restoreTailFirst {
            let tail = try await trim(store, id, .after, 400_000)
            try await restore(store, id, tail)
        }
        let a = try await trim(store, id, .before, 100_000)
        _ = try await trim(store, id, .before, 100_000)
        try await restore(store, id, a)
        if scenario.trimDisjointPiece {
            _ = try await trim(store, id, .before, 200_000)
        }
        let backup = try #require(try await store.backupTranscriptEntries(id, now: now))
        #expect(backup.entries.map(\.turn.text) == ["apricot0", "plum1", "pear2", "peach3 melon4", "lime5"])
        try await store.close()
    }
}

extension MeetingTrimTests {
    private func backup(_ store: MeetingStore) async throws -> URL {
        let url = store.root.appending(path: "Backups/before-20-\(UUID().uuidString).sqlite")
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let copy = try DatabaseQueue(path: url.path)
        try store.disk.db.backup(to: copy)
        try copy.close()
        return url
    }

    private func verifyErased(_ root: URL, _ markers: [String]) throws {
        let paths = try #require(files.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in paths where url.pathExtension == "sqlite" || url.path.hasSuffix("-wal") {
            let bytes = try Data(contentsOf: url)
            for marker in markers {
                #expect(bytes.range(of: Data(marker.utf8)) == nil, "Marker in \(url.lastPathComponent)")
            }
        }
    }

    @Test func deletingTrimmedMeetingRemovesNamesAndRowsFromOldAndNewBackups() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("SyntheticRiver"), to: .turn("remote-0"), in: key)
        let old = try await backup(store)
        _ = try await trim(store, id, .before, 100_000)
        let recent = try await backup(store)
        try await store.deleteMeeting(id)
        for url in [old, recent] {
            let copy = try DatabaseQueue(path: url.path)
            try await copy.read { db throws -> Void in
                for table in ["meetings", "runs", "people", "assignments", "parts", "recordingRanges", "cutPieces"] {
                    #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") == 0)
                }
            }
            try copy.close()
        }
        try verifyErased(f.root, tokens + ["SyntheticRiver"])
        try await store.close()
    }

    @Test func deletingFirstPartPreservesTheSecondInAnOlderSharedBackup() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        _ = try await trim(store, id, .before, 100_000)
        let shared = try await backup(store)
        let second = try await store.splitAnalysis(id, at: 200_000).meetingID
        let separate = try await backup(store)
        try await store.deleteMeeting(id)
        try verifyErased(f.root, Array(tokens.prefix(3)))
        for url in [shared, separate] {
            let copy = try DatabaseQueue(path: url.path)
            try await copy.read { db throws -> Void in
                #expect(try String.fetchAll(db, sql: "SELECT id FROM meetings") == [(url == shared ? id : second).uuidString])
                #expect(try String.fetchAll(db, sql: "SELECT text FROM words ORDER BY startUS") == ["peach3", "melon4", "lime5"])
            }
            try copy.close()
        }
        try await store.deleteMeeting(second)
        try verifyErased(f.root, tokens)
        try await store.close()
    }

    @Test func deletionAfterSplitWithLivePiecesErasesOnlyItsOwnTextAndAudio() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let copy = try await backup(store)
        let tail = try await trim(store, id, .after, 500_000)
        let second = try await store.splitAnalysis(id, at: 200_000).meetingID
        #expect(try await store.cutPieces(second, now: now).map(\.id) == [tail])
        try await restore(store, second, tail)
        let secondKey = try await store.analysisRun(for: second).key
        try await check(store, secondKey, [2, 3, 4, 5])
        _ = try await trim(store, second, .before, 100_000)
        _ = try await backup(store)
        try await store.deleteMeeting(second)
        #expect(!files.fileExists(atPath: store.disk.folder(second).path))
        try verifyErased(f.root, Array(tokens[2...]))
        #expect(try Data(contentsOf: copy).range(of: Data(tokens[0].utf8)) != nil)
        try await check(store, key, [0, 1])
        try await store.deleteMeeting(id)
        try verifyErased(f.root, tokens)
        try await store.close()
    }
}

extension MeetingTrimTests {
    @Test(arguments: [false, true])
    func thirtyDaysEraseExactlyOnePieceAcrossBackupClocks(disjointExpiresFirst: Bool) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let old = try await backup(store)
        let a = try await trim(store, id, .before, 100_000)
        let b = try await trim(store, id, .before, 100_000, offset: disjointExpiresFirst ? 100 : 0)
        try await restore(store, id, a)
        _ = try await backup(store)
        let c = try await trim(store, id, .before, 200_000, offset: disjointExpiresFirst ? 0 : 100)
        let recent = try await backup(store)
        let due = now.addingTimeInterval(30 * 86_400)
        let expired = disjointExpiresFirst ? c : b, survivor = disjointExpiresFirst ? b : c
        let directory = store.disk.pieceFolder(id, expired)
        try await store.expireCutPieces(now: due.addingTimeInterval(-1))
        #expect(try await store.cutPieces(id, now: due.addingTimeInterval(-1)).count == 2)
        #expect(files.fileExists(atPath: directory.path))
        await #expect(throws: MeetingAudioError.invalidRange) {
            try await store.restorePiece(expired, to: id, operation: UUID(), now: due)
        }
        try await store.expireCutPieces(now: due)
        #expect(!files.fileExists(atPath: directory.path))
        #expect(try await store.cutPieces(id, now: due).map(\.id) == [survivor])
        try verifyErased(f.root, disjointExpiresFirst ? [tokens[0], tokens[2]] : [tokens[1]])
        #expect(try Data(contentsOf: old).range(of: Data(tokens[disjointExpiresFirst ? 1 : 0].utf8)) != nil)
        let db = try DatabaseQueue(path: recent.path)
        try await db.read { db throws -> Void in
            #expect(try String.fetchAll(db, sql: "SELECT id FROM cutPieces") == [survivor.uuidString])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM cut_parts WHERE piece=?",
                                     arguments: [expired.uuidString]) == 0)
        }
        try db.close()
        try await restore(store, id, survivor)
        try await check(store, key, disjointExpiresFirst ? [1, 3, 4, 5] : [0, 2, 3, 4, 5])
        try await store.close()
    }
}

extension MeetingTrimTests {
    @Test func silenceAndSuccessiveFractionalCutsKeepEverySample() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM words; DELETE FROM turns; DELETE FROM activity")
        }
        await #expect(throws: MeetingAudioError.splitWithoutSpeech) {
            try await store.splitAnalysis(id, at: 150_001)
        }
        let a = try await trim(store, id, .before, 150_001)
        let b = try await trim(store, id, .before, 75_001)
        let c = try await trim(store, id, .after, 174_998)
        try await restore(store, id, a)
        try await restore(store, id, c)
        try await restore(store, id, b)
        #expect(try await store.recording(id).durationUS == 600_000)
        for ch in [Channel.mic, .remote] {
            let pcm = try await store.samples(id, channel: ch, range: Span(0, 600_000)!)
            #expect(pcm.elementsEqual((1...14_400).map { Int16(ch == .mic ? $0 : -$0) }))
        }
        try await store.close()
    }

    @Test func rejectedTrimAndRestoreAreReversibleAfterRestart() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        var store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let before = try await store.recording(id).tracks.flatMap(\.parts).map(\.file)
        let trimOp = try await store.trimRecording(id, .before, at: 100_000, operation: UUID(), now: now)
        try await store.close()
        store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(try await store.pendingSplit()?.kind == .before)
        #expect(before.allSatisfy { files.fileExists(atPath: $0.path) })
        try await store.finishSplit(trimOp.operation, meetCommitted: false)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        #expect(!files.fileExists(atPath: store.disk.pieceFolder(id, trimOp.meetingID).path))
        let tail = try await trim(store, id, .after, 300_000)
        let op = try await store.restorePiece(tail, to: id, operation: UUID(), now: now)
        try await store.close()
        store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        #expect(try await store.pendingSplit()?.kind == .restore)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.finishSplit(op.operation, meetCommitted: false)
        try await check(store, key, [0, 1, 2])
        try await restore(store, id, tail)
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.close()
    }

    @Test func expiryResumesAfterRemovingAudioBeforeDatabaseCleanup() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        _ = try await backup(store)
        let piece = try await trim(store, id, .before, 100_000)
        try await store.close()
        let failing = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock()) { _, point in
            if point == .splitFileRemoved { throw MeetingAudioError.unavailable }
        }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await failing.expireCutPieces(now: now.addingTimeInterval(30 * 86_400))
        }
        #expect(!files.fileExists(atPath: failing.disk.pieceFolder(id, piece).path))
        let journal = try await failing.disk.db.read { try Row.fetchAll($0, sql: "SELECT * FROM splitJournal").map(\.description) }
        #expect(journal.count == 1 && !journal[0].contains(tokens[0]))
        try await failing.close()
        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try verifyErased(f.root, [tokens[0]])
        #expect(try await reopened.cutPieces(id, now: now).isEmpty)
        try await check(reopened, key, [1, 2, 3, 4, 5])
        try await reopened.close()
    }

    @Test func failedExpiryOnOpenLeavesOtherMeetingsAvailableAndRetries() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let id = try await prepareCall(f).meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let other = try await call(store)
        _ = try await trim(store, id, .before, 100_000)
        try await store.disk.db.write { try $0.execute(sql: "UPDATE cutPieces SET expiresAt=0") }
        let copy = try await backup(store), link = f.root.appending(path: "extra-link")
        try files.linkItem(at: copy, to: link)
        try await store.close()

        let reopened = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await check(reopened, other, [0, 1, 2, 3, 4, 5])
        #expect(try await reopened.cutPieces(id).isEmpty)
        #expect(try await reopened.disk.db.read { try String.fetchOne($0, sql: "SELECT kind FROM splitJournal") } == "expire")
        try files.removeItem(at: link)
        try await reopened.expireCutPieces()
        for db in [reopened.disk.db, try DatabaseQueue(path: copy.path)] {
            try await db.read { db throws -> Void in
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM cutPieces") == 0)
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") == 0)
            }
        }
        try await reopened.close()
    }
}

extension MeetingTrimTests {
    @Test func restoreKeepsAssignmentOrderAndDoesNotReviveForgottenPeople() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.assign(.new("Река"), to: .turn("remote-0"), in: key, externalID: "river")
        let first = try await trim(store, id, .before, 100_000)
        try await store.assign(.new("Берег"), to: .turn("remote-1"), in: key)
        try await restore(store, id, first)
        try await store.undoAssignment(in: key)
        let afterUndo = try await store.review(key)
        #expect(afterUndo.authors["remote-0"]?.externalID == "river")
        #expect(afterUndo.authors["remote-2"] == nil)
        let second = try await trim(store, id, .before, 100_000)
        _ = try await store.forget(externalID: "river")
        try await restore(store, id, second)
        #expect(try await store.review(key).authors["remote-0"] == nil)
        try await store.close()
    }

    @Test func trimRestoresRawAndCleanWordsOfEveryRunAndTheirBase() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let trial = try await store.createTrial(for: id, mode: .offline)
        try await store.disk.db.write { db in
            let other = trial.runID.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5,echo='clean',publication=2 WHERE id=?", arguments: [other])
            try db.execute(sql: "INSERT INTO words VALUES (?,'mic',0,'rawTest',10000,20000),(?,'micClean',0,'cleanTest',10000,20000)",
                           arguments: [other, other])
            try db.execute(sql: "INSERT INTO words VALUES (?,'micCopy',0,'copyTest',10000,20000)", arguments: [other])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'mic-0','mic',10000,20000,NULL,'cleanTest',0,NULL)", arguments: [other])
            try db.execute(sql: "INSERT INTO echoParts VALUES (?,0,1000,1),(?,200000,2000,1)", arguments: [other, other])
            try db.execute(sql: "INSERT INTO meetingDevices VALUES (?,'microphone',0,'Desk','usb',3000)", arguments: [id.uuidString])
        }
        let part = try await trim(store, id, .before, 100_000)
        #expect(try await store.rawMicrophone(trial).isEmpty)
        #expect(try await store.transcript(trial).isEmpty)
        #expect(try await store.analysisInputs(key).1.count == 5)
        try await restore(store, id, part)
        #expect(try await store.microphoneCopy(trial).map(\.text) == ["copyTest"])
        #expect(try await store.rawMicrophone(trial).map(\.text) == ["rawTest"])
        #expect(try await store.transcript(trial).map(\.text) == ["cleanTest"])
        #expect(try await store.analysisRun(trial).baseRunID == key.runID)
        try await store.disk.db.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM meetingDevices") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT leadUS FROM echoParts WHERE startUS=200000") == 2000)
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try await check(store, key, [0, 1, 2, 3, 4, 5])
        try await store.close()
    }
}

extension MeetingTrimTests {
    @Test func openLibraryExpiresWithoutAnotherUserAction() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f), id = key.meetingID
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let operation = try await store.trimRecording(id, .before, at: 100_000, operation: UUID(),
                                                      now: Date().addingTimeInterval(-30 * 86_400))
        try await store.finishSplit(operation.operation, meetCommitted: true)
        try await waitForTestEvent("trim deadline and WAL cleanup") {
            try await store.disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM cutPieces UNION ALL SELECT 1 FROM splitJournal") == nil
            }
        }
        try verifyErased(f.root, [tokens[0]])
        #expect(!files.fileExists(atPath: store.disk.pieceFolder(id, operation.meetingID).path))
        try await store.close()
    }

    @Test func assignmentAcrossACutReturnsAsOneUndoStep() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let key = try await prepareCall(f)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE turns SET speaker=7")
        }
        try await store.assign(.new("Парус"), to: .turn("remote-0"), in: key)
        let piece = try await trim(store, key.meetingID, .after, 300_000)
        try await restore(store, key.meetingID, piece)
        let review = try await store.review(key)
        #expect(review.meeting.turns.map(review.author) == ["Парус"])
        try await store.undoAssignment(in: key)
        #expect(try await store.review(key).authors.isEmpty)
        try await store.close()
    }

    private func callWithUniqueTokens(_ store: MeetingStore, prefix: String) async throws -> ReviewKey {
        let key = try await call(store)
        try await store.disk.db.write { db in
            let run = key.runID.uuidString
            for n in 0..<6 {
                let text = "\(prefix)\(n)"
                try db.execute(sql: "UPDATE words SET text=? WHERE run=? AND channel='remote' AND ordinal=?",
                               arguments: [text, run, n])
                try db.execute(sql: "UPDATE turns SET text=? WHERE run=? AND id=?",
                               arguments: [text, run, "remote-\(n)"])
            }
        }
        return key
    }

    @Test(arguments: [WritePoint.splitCleanup, .splitFileRemoved])
    func failedExpiryDoesNotBlockOtherPiecesOrMeetingsAndRetriesAutomatically(_ failPoint: WritePoint) async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let failQuota = OSAllocatedUnfairLock(initialState: 0)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, point in
            guard point == failPoint else { return }
            let shouldFail = failQuota.withLock { remaining -> Bool in
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }

        let keyA = try await callWithUniqueTokens(store, prefix: "alpha")
        let keyB = try await callWithUniqueTokens(store, prefix: "bravo")
        let keyC = try await callWithUniqueTokens(store, prefix: "charlie")
        let idA = keyA.meetingID, idB = keyB.meetingID, idC = keyC.meetingID
        _ = try await backup(store)

        let pieceA1 = try await trim(store, idA, .before, 100_000)
        let pieceA2 = try await trim(store, idA, .after, 400_000, offset: 1_000)
        let pieceB1 = try await trim(store, idB, .before, 100_000, offset: 10)
        let pieceC1 = try await trim(store, idC, .before, 100_000, offset: 1_000)
        _ = try await backup(store)

        let due = now.addingTimeInterval(30 * 86_400)
        // Fail pieceA1 at the configured probe point.
        failQuota.withLock { $0 = 1 }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: due)
        }
        try await clock.waitForArm(.expiryRetry, count: 1)

        // Journal holds only pieceA1's pending expiry; meetingA operations remain blocked.
        let journalAfterFail = try await store.disk.db.read { db in
            try Row.fetchAll(db, sql: "SELECT source,target,kind FROM splitJournal").map {
                ($0["source"] as String, $0["target"] as String, $0["kind"] as String)
            }
        }
        #expect(journalAfterFail.count == 1)
        #expect(journalAfterFail[0].0 == idA.uuidString)
        #expect(journalAfterFail[0].1 == pieceA1.uuidString)
        #expect(journalAfterFail[0].2 == "expire")

        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.trimRecording(idA, .before, at: 100_000, operation: UUID(), now: due)
        }
        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.splitRecording(idA, at: 200_000, into: UUID(), operation: UUID())
        }
        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.restorePiece(pieceA2, to: idA, operation: UUID(), now: due)
        }
        await #expect(throws: MeetingAudioError.busy) {
            try await store.deleteMeeting(idA)
        }
        // Reading backup entries for meetingA stays unblocked by its pending expire row,
        // includes live pieceA2, and excludes expired pieceA1 even if called with an earlier clock.
        let backupA = try #require(try await store.backupTranscriptEntries(idA, now: due))
        #expect(backupA.entries.contains { $0.piece == pieceA2 && $0.turn.text == "alpha5" })
        #expect(!backupA.entries.contains { $0.piece == pieceA1 || $0.turn.text == "alpha0" })
        let backupAEarly = try #require(try await store.backupTranscriptEntries(idA, now: now))
        #expect(!backupAEarly.entries.contains { $0.piece == pieceA1 || $0.turn.text == "alpha0" })

        // Library-wide and other-meeting backup checks are unblocked.
        try await store.requireNoPendingSplit()
        let backupC = try #require(try await store.backupTranscriptEntries(idC, now: due))
        #expect(backupC.entries.contains { $0.piece == pieceC1 && $0.turn.text == "charlie0" })

        // While pieceA1 keeps failing, pieceB1 expires cleanly in the same sweep.
        failQuota.withLock { $0 = 1 }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: due.addingTimeInterval(10))
        }
        try await clock.waitForArm(.expiryRetry, count: 2)
        #expect(!files.fileExists(atPath: store.disk.pieceFolder(idB, pieceB1).path))
        #expect(try await store.cutPieces(idB, now: due.addingTimeInterval(10)).isEmpty)
        try verifyErased(f.root, ["bravo0"])

        // Other meetings can restore, reject/roll back a trim, trim, split, and append while pieceA1 is pending.
        let restoreOp = UUID()
        _ = try await store.restorePiece(pieceC1, to: idC, operation: restoreOp, now: due)
        try await store.finishSplit(restoreOp, meetCommitted: true)
        #expect(try await store.cutPieces(idC, now: due).isEmpty)

        let rejectedOp = UUID()
        _ = try await store.trimRecording(idC, .before, at: 100_000, operation: rejectedOp, now: due)
        try await store.finishSplit(rejectedOp, meetCommitted: false)

        let trimC = try await store.trimRecording(idC, .after, at: 500_000, operation: UUID(), now: due)
        try await store.finishSplit(trimC.operation, meetCommitted: true)
        #expect(try await store.recording(idC).durationUS == 500_000)

        let secondC = UUID()
        let splitOp = UUID()
        _ = try await store.splitRecording(idC, at: 200_000, into: secondC, operation: splitOp)
        try await store.finishSplit(splitOp, meetCommitted: true)
        #expect(try await store.analysisInputs(keyC).1.map(\.text) == ["charlie0", "charlie1"])
        let secondCKey = try await store.analysisRun(for: secondC).key
        #expect(try await store.analysisInputs(secondCKey).1.map(\.text) == ["charlie2", "charlie3", "charlie4"])

        let continuationC = try await callWithUniqueTokens(store, prefix: "delta")
        try await store.appendRecording(continuationC.meetingID, to: secondC, at: 300_000)
        #expect(try await store.recording(secondC).durationUS == 900_000)

        let continuationA = try await callWithUniqueTokens(store, prefix: "echo")
        let durationA = try await store.recording(idA).durationUS
        await #expect(throws: MeetingAudioError.busy) {
            try await store.appendRecording(continuationA.meetingID, to: idA, at: durationA)
        }

        // None of those operations removed pieceA1's durable expiry journal entry.
        let stillPending = try await store.disk.db.read { db in
            try Row.fetchAll(db, sql: "SELECT target,kind FROM splitJournal").map {
                ($0["target"] as String, $0["kind"] as String)
            }
        }
        #expect(stillPending.count == 1)
        #expect(stillPending[0].0 == pieceA1.uuidString)
        #expect(stillPending[0].1 == "expire")

        // Without reopening or calling expireCutPieces manually, advancing the timer finishes pieceA1.
        failQuota.withLock { $0 = 0 }
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("automatic retry of failed piece expiry") {
            try await store.disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") == 0
            }
        }

        #expect(!files.fileExists(atPath: store.disk.pieceFolder(idA, pieceA1).path))
        try verifyErased(f.root, ["alpha0"])
        #expect(try await store.cutPieces(idA, now: due).map(\.id) == [pieceA2])
        #expect(try await store.analysisInputs(keyA).1.map(\.text) == ["alpha1", "alpha2", "alpha3", "alpha4"])

        // Once expiry completes, meetingA is unblocked and its surviving sibling piece restores cleanly.
        let restoreA2 = UUID()
        _ = try await store.restorePiece(pieceA2, to: idA, operation: restoreA2, now: due)
        try await store.finishSplit(restoreA2, meetCommitted: true)
        #expect(try await store.analysisInputs(keyA).1.map(\.text) == ["alpha1", "alpha2", "alpha3", "alpha4", "alpha5"])
        try await store.close()
    }

    @Test func failedExpiryOfOnePieceDoesNotBlockSiblingPieceExpiryOnSameMeeting() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let failQuota = OSAllocatedUnfairLock(initialState: 0)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, point in
            guard point == .splitFileRemoved else { return }
            let shouldFail = failQuota.withLock { remaining -> Bool in
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
            if shouldFail { throw MeetingAudioError.unavailable }
        }

        let key = try await callWithUniqueTokens(store, prefix: "sierra")
        let id = key.meetingID
        _ = try await backup(store)
        let first = try await trim(store, id, .before, 100_000)
        let second = try await trim(store, id, .after, 400_000, offset: 10)
        _ = try await backup(store)

        let due = now.addingTimeInterval(30 * 86_400 + 10)
        failQuota.withLock { $0 = 1 }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: due)
        }
        try await clock.waitForArm(.expiryRetry, count: 1)

        // Second piece on the same meeting expired cleanly; first remains journaled for retry.
        #expect(!files.fileExists(atPath: store.disk.pieceFolder(id, second).path))
        try verifyErased(f.root, ["sierra5"])
        let remainingJournal = try await store.disk.db.read {
            try String.fetchAll($0, sql: "SELECT target FROM splitJournal WHERE kind='expire'")
        }
        #expect(remainingJournal == [first.uuidString])

        // Automatic retry completes the first piece without touching surviving active rows.
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("automatic retry of first sibling piece") {
            try await store.disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") == 0
            }
        }
        try verifyErased(f.root, ["sierra0", "sierra5"])
        #expect(try await store.analysisInputs(key).1.map(\.text) == ["sierra1", "sierra2", "sierra3", "sierra4"])
        try await store.close()
    }

    @Test func concurrentCreateRecordingAndExpirySchedulingNeverDeadlock() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await callWithUniqueTokens(store, prefix: "quartz")
        _ = try await trim(store, key.meetingID, .before, 100_000)

        let cutoff = now
        try await withTestWatchdog("concurrent createRecording and expiry scheduling") {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for _ in 0..<25 {
                        let recorder = try await store.createRecording()
                        _ = try await recorder.close(endUS: 0)
                    }
                }
                group.addTask {
                    for _ in 0..<25 {
                        try await store.expireCutPieces(now: cutoff)
                    }
                }
                try await group.waitForAll()
            }
        }
        try await store.close()
    }

    @Test func doneSplitCleanupAndPendingExpireStayAlignedWithT11() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let idD = UUID(), idD2 = UUID()
        let splitPrefixes = try [idD, idD2].map { try f.directory.root.appending(path: "Meetings/\($0.uuidString)/prefix") }
        let failExpire = OSAllocatedUnfairLock(initialState: false)
        let failSplitCleanup = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, point in
            if point == .splitFileRemoved, failExpire.withLock({ $0 }),
               !splitPrefixes.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                throw MeetingAudioError.unavailable
            }
            if point == .splitCleanup, failSplitCleanup.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }

        let keyA = try await callWithUniqueTokens(store, prefix: "amber")
        let keyC = try await callWithUniqueTokens(store, prefix: "cedar")
        let idA = keyA.meetingID, idC = keyC.meetingID
        let pieceA = try await trim(store, idA, .before, 100_000)
        let due = now.addingTimeInterval(30 * 86_400)

        // Create a pending 'expire' row for meeting A (T11).
        failExpire.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: due)
        }
        try await clock.waitForArm(.expiryRetry, count: 1)
        #expect(try await store.pendingSplit() == nil)

        // Split unrelated meeting C into D and fail cleanup -> 'done' row coexists with A's 'expire'.
        let splitOp = UUID()
        _ = try await store.splitRecording(idC, at: 300_000, into: idD, operation: splitOp)
        failSplitCleanup.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.finishSplit(splitOp, meetCommitted: true)
        }

        let pending = try #require(try await store.pendingSplit())
        #expect(pending.kind == .split && pending.operation == splitOp && pending.source == idC && pending.meetingID == idD && pending.meetCommitted)

        // While C->D cleanup fails, library-wide and meeting checks see the 'done' conflict.
        await #expect(throws: MeetingAudioError.busy) { try await store.requireNoPendingSplit() }
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(idC, now: due) }
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(idA, now: due) }
        await #expect(throws: MeetingAudioError.busy) { try await store.deleteMeeting(idC) }
        await #expect(throws: MeetingAudioError.busy) { try await store.deleteMeeting(idD) }

        // Clear C->D cleanup fault while A's 'expire' still fails.
        failSplitCleanup.withLock { $0 = false }
        try await store.requireNoPendingSplit()
        #expect(try await store.pendingSplit() == nil)

        // Only A's 'expire' row remains; C and D are immediately usable while A stays blocked.
        let remaining = try await store.disk.db.read { db in
            try Row.fetchAll(db, sql: "SELECT source,target,kind FROM splitJournal").map {
                ($0["source"] as String, $0["target"] as String, $0["kind"] as String)
            }
        }
        #expect(remaining.count == 1)
        #expect(remaining[0].0 == idA.uuidString && remaining[0].1 == pieceA.uuidString && remaining[0].2 == "expire")

        _ = try await store.backupTranscriptEntries(idC, now: due)
        let backupA = try #require(try await store.backupTranscriptEntries(idA, now: due))
        #expect(!backupA.entries.contains { $0.piece == pieceA || $0.turn.text == "amber0" })
        await #expect(throws: MeetingAudioError.busy) { try await store.deleteMeeting(idA) }

        let splitOp2 = UUID()
        _ = try await store.splitRecording(idD, at: 150_000, into: idD2, operation: splitOp2)
        try await store.finishSplit(splitOp2, meetCommitted: true)
        try await store.deleteMeeting(idC)
        try await store.deleteMeeting(idD)
        try await store.deleteMeeting(idD2)

        // Finally clear A's expiry fault and let the timer complete A's expiry too.
        failExpire.withLock { $0 = false }
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("remaining expire finishes after done split cleanup") {
            try await store.disk.db.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") == 0
            }
        }
        try await store.deleteMeeting(idA)
        try await store.close()
    }

    @Test func backupTranscriptEntriesRejectsUnfinishedTrimSplitRestoreAndMerge() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await callWithUniqueTokens(store, prefix: "cedar")
        let id = key.meetingID

        // Unfinished trim (.before) on the same meeting rejects backup reads.
        let trimBeforeOp = UUID()
        let trimBefore = try await store.trimRecording(id, .before, at: 100_000, operation: trimBeforeOp, now: now)
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(id, now: now) }
        try await store.finishSplit(trimBeforeOp, meetCommitted: true)
        let pieceBefore = trimBefore.meetingID

        // Unfinished trim (.after) on the same meeting rejects backup reads.
        let trimAfterOp = UUID()
        _ = try await store.trimRecording(id, .after, at: 400_000, operation: trimAfterOp, now: now)
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(id, now: now) }
        try await store.finishSplit(trimAfterOp, meetCommitted: false)

        // Unfinished restore on the same meeting rejects backup reads.
        let restoreOp = UUID()
        _ = try await store.restorePiece(pieceBefore, to: id, operation: restoreOp, now: now)
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(id, now: now) }
        try await store.finishSplit(restoreOp, meetCommitted: true)

        // Unfinished split on the same meeting rejects backup reads.
        let second = UUID(), splitOp = UUID()
        let splitEdit = try await store.splitRecording(id, at: 300_000, into: second, operation: splitOp)
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(id, now: now) }
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(second, now: now) }
        try await store.finishSplit(splitOp, meetCommitted: true)

        // Unfinished merge on the same meeting rejects backup reads.
        let mergeOp = UUID()
        _ = try await store.mergeRecording(id, second, people: splitEdit.people, operation: mergeOp, now: now)
        await #expect(throws: MeetingAudioError.busy) { _ = try await store.backupTranscriptEntries(id, now: now) }
        try await store.finishSplit(mergeOp, meetCommitted: true)

        let backup = try #require(try await store.backupTranscriptEntries(id, now: now))
        let backupText = backup.entries.map(\.turn.text).joined(separator: " ")
        #expect(backupText.contains("cedar0") && backupText.contains("cedar5"))
        try await store.close()
    }

    @Test func transientDatabaseErrorDuringExpiryJobSelectionRetriesAutomatically() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let clock = TestRecordingClock()
        let failCleanup = OSAllocatedUnfairLock(initialState: false)
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: clock) { _, point in
            if point == .splitFileRemoved, failCleanup.withLock({ $0 }) {
                throw MeetingAudioError.unavailable
            }
        }
        let key = try await callWithUniqueTokens(store, prefix: "linen")
        let id = key.meetingID
        _ = try await backup(store)
        let piece = try await trim(store, id, .before, 100_000)

        // 1. Fail job selection once when splitJournal is empty; expiryRetry must arm on the test clock.
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE cutPieces SET expiresAt=? WHERE id=?",
                           arguments: [Date().timeIntervalSince1970 - 10, piece.uuidString])
            try db.execute(sql: """
                CREATE TRIGGER fail_expire_selection BEFORE INSERT ON splitJournal
                WHEN NEW.kind='expire'
                BEGIN
                    SELECT RAISE(ABORT, 'simulated expiry selection error');
                END
                """)
        }

        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: Date())
        }
        try await clock.waitForArm(.expiryRetry, count: 1)
        #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM splitJournal") } == 0)
        #expect(files.fileExists(atPath: store.disk.pieceFolder(id, piece).path))

        try await store.disk.db.write { db in
            try db.execute(sql: "DROP TRIGGER fail_expire_selection")
        }
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("automatic retry after empty-journal expiry selection error") {
            try await store.disk.db.read { db in
                let pieces = try Int.fetchOne(db, sql: "SELECT count(*) FROM cutPieces") ?? -1
                let journal = try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") ?? -1
                return pieces == 0 && journal == 0
            }
        }
        #expect(!files.fileExists(atPath: store.disk.pieceFolder(id, piece).path))
        try verifyErased(f.root, ["linen0"])

        // 2. Fail job selection of a second due piece while a first expired piece is already journaled;
        //    scheduleExpiry must still back off via expiryRetry instead of spinning on zero delay.
        let piece2 = try await trim(store, id, .before, 100_000)
        let piece3 = try await trim(store, id, .after, 300_000)
        let past = Date().timeIntervalSince1970 - 10
        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE cutPieces SET expiresAt=? WHERE id=?", arguments: [past - 1, piece2.uuidString])
        }
        failCleanup.withLock { $0 = true }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: Date())
        }
        try await clock.waitForArm(.expiryRetry, count: 2)

        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE cutPieces SET expiresAt=? WHERE id=?", arguments: [past, piece3.uuidString])
            try db.execute(sql: """
                CREATE TRIGGER fail_expire_selection BEFORE INSERT ON splitJournal
                WHEN NEW.kind='expire'
                BEGIN
                    SELECT RAISE(ABORT, 'simulated second expiry selection error');
                END
                """)
        }
        await #expect(throws: MeetingAudioError.unavailable) {
            try await store.expireCutPieces(now: Date())
        }
        try await clock.waitForArm(.expiryRetry, count: 3)

        try await store.disk.db.write { db in
            try db.execute(sql: "DROP TRIGGER fail_expire_selection")
        }
        failCleanup.withLock { $0 = false }
        clock.advance(by: RecordingDeadline.expiryRetry.duration)
        try await waitForTestEvent("automatic retry after journaled expiry selection error") {
            try await store.disk.db.read { db in
                let pieces = try Int.fetchOne(db, sql: "SELECT count(*) FROM cutPieces") ?? -1
                let journal = try Int.fetchOne(db, sql: "SELECT count(*) FROM splitJournal") ?? -1
                return pieces == 0 && journal == 0
            }
        }
        try verifyErased(f.root, ["linen0", "linen1", "linen5"])
        #expect(try await store.analysisInputs(key).1.map(\.text) == ["linen2", "linen3", "linen4"])
        try await store.close()
    }

    @Test func backupTranscriptEntriesReturnsNilWhileContinuationRunIsIncomplete() async throws {
        let f = ReviewFixture()
        defer { try? files.removeItem(at: f.root) }
        let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
        let key = try await callWithUniqueTokens(store, prefix: "birch")
        let id = key.meetingID

        _ = try await trim(store, id, .before, 100_000)
        let pieceD = try await trim(store, id, .after, 400_000, offset: 1_000)

        let continuation = try await callWithUniqueTokens(store, prefix: "alder")
        let duration = try await store.recording(id).durationUS
        try await store.appendRecording(continuation.meetingID, to: id, at: duration)

        let nextRun = try await store.analysisRun(for: id)
        #expect(nextRun.status == .queued)
        #expect(try await store.backupTranscriptEntries(id, now: now) == nil)

        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='running' WHERE id=?", arguments: [nextRun.id.uuidString])
        }
        #expect(try await store.backupTranscriptEntries(id, now: now) == nil)

        try await store.disk.db.write { db in
            try db.execute(sql: "UPDATE runs SET status='failed' WHERE id=?", arguments: [nextRun.id.uuidString])
        }
        #expect(try await store.backupTranscriptEntries(id, now: now) == nil)

        try await store.disk.db.write { db in
            let run = nextRun.id.uuidString
            try db.execute(sql: "UPDATE runs SET status='complete',nextStep=5 WHERE id=?", arguments: [run])
            try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
            try db.execute(sql: "INSERT INTO activity VALUES (?,7,0,?)", arguments: [run, duration + 600_000])
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',0,'birch1',0,80000)", arguments: [run])
            try db.execute(sql: "INSERT INTO turns VALUES (?,'remote-0','remote',0,80000,7,'birch1',0,1)", arguments: [run])
        }
        let backup = try #require(try await store.backupTranscriptEntries(id, now: now))
        #expect(backup.entries.contains { $0.piece == pieceD && $0.turn.text == "birch5" })
        #expect(backup.entries.contains { $0.piece == nil && $0.turn.text == "birch1" })

        // A conflicting split journal entry is still a real failure (busy), not a quiet wait.
        let pendingOp = UUID().uuidString
        try await store.disk.db.write { db in
            try db.execute(sql: """
                INSERT INTO splitJournal(id,source,target,cutUS,outcome,files,state,kind)
                VALUES (?,?,?,0,'',?,'pending-meet','split')
                """, arguments: [pendingOp, id.uuidString, UUID().uuidString, Data("[]".utf8)])
        }
        await #expect(throws: MeetingAudioError.busy) {
            _ = try await store.backupTranscriptEntries(id, now: now)
        }
        try await store.disk.db.write { db in
            try db.execute(sql: "DELETE FROM splitJournal WHERE id=?", arguments: [pendingOp])
        }
        try await store.close()
    }
}
