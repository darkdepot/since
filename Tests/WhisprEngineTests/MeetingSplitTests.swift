import Foundation
import GRDB
import Testing
import WhisprCore
@testable import WhisprMeetings

private func monologue(_ store: MeetingStore) async throws -> ReviewKey {
    let key = ReviewKey(meetingID: UUID(), runID: UUID())
    let id = key.meetingID.uuidString, run = key.runID.uuidString
    try await store.disk.db.write { db in
        try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved')", arguments: [id])
        for channel in ["mic", "remote"] {
            try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,51000000,1,1)",
                           arguments: [id, channel])
        }
        try db.execute(sql: """
            INSERT INTO runs(id,meeting,stoppedAt,status,nextStep,publication) VALUES (?,?,0,'complete',5,1)
            """, arguments: [run, id])
        try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,7)", arguments: [run])
        try db.execute(sql: "INSERT INTO activity VALUES (?,7,1000000,50000000)", arguments: [run])
        for n in 0..<49 {
            let start = (n + 1) * 1_000_000
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,?,?,?)",
                           arguments: [run, n, "метка\(n)", start, start + 900_000])
        }
        try db.execute(sql: """
            INSERT INTO turns SELECT ?,'remote-0','remote',min(startUS),max(endUS),7,group_concat(text,' '),0,1
            FROM words WHERE run=?
            """, arguments: [run, run])
    }
    return key
}

@Test func splitMonologueUsesWordStartsAndResetsLineLimit() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    let original = try await store.transcript(key)
    #expect(original.map(\.id) == ["remote-0", "remote-34"])
    let split = try await store.splitAnalysis(key.meetingID, at: 10_500_000)
    let right = try await store.analysisRun(for: split.meetingID).key
    let a = try await store.analysisInputs(key)
    let b = try await store.analysisInputs(right)
    #expect(a.1.map(\.text) == (0..<10).map { "метка\($0)" })
    #expect(b.1.map(\.text) == (10..<49).map { "метка\($0)" })
    #expect(a.1.last?.span == Span(10_000_000, 10_500_000))
    #expect(b.1.first?.span == Span(500_000, 1_400_000))
    #expect(a.2.map(\.span) == [Span(1_000_000, 10_500_000)!])
    #expect(b.2.map(\.span) == [Span(0, 39_500_000)!])
    let lines = try await store.transcript(right)
    #expect(lines.map(\.id) == ["remote-0", "remote-34"])
    #expect(lines.last?.text.hasPrefix("метка44 ") == true)
    #expect(try await store.turnGuessesForScoring(right) == ["remote-0": true])
    #expect(try await store.recording(key.meetingID).durationUS == 10_500_000)
    #expect(try await store.recording(split.meetingID).durationUS == 40_500_000)
    try await store.close()
}

@Test func splitPreservesOverridesAndPersonLinksAcrossRepeatedCuts() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    try await store.assign(.new("Ива"), to: .group(7), in: key, externalID: "tree")
    try await store.assign(.new("Волна"), to: .turn("remote-0"), in: key, externalID: "wave")
    try await store.assign(.new("Маяк"), to: .turn("remote-34"), in: key, externalID: "light")
    let original = try await store.review(key)
    let result = try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    let first = try await store.review(key)
    let secondKey = try await store.analysisRun(for: result.meetingID).key
    let second = try await store.review(secondKey)
    #expect(first.meeting.people == original.meeting.people)
    #expect(first.meeting.turns.map(first.author) == ["Волна"])
    #expect(second.meeting.turns.map(second.author) == ["Волна", "Маяк"])
    #expect(second.groupNames[7]?.externalID == "tree")
    #expect(result.people.count == 3)
    for (before, after) in zip(original.meeting.people, second.meeting.people) {
        #expect(before.id != after.id && result.people[before.id] == after.id)
        #expect(before.name == after.name && before.externalID == after.externalID)
    }
    let third = try await store.splitAnalysis(result.meetingID, at: 24_000_000)
    let thirdKey = try await store.analysisRun(for: third.meetingID).key
    let last = try await store.review(thirdKey)
    #expect(last.meeting.turns.map(last.author) == ["Маяк"])
    #expect(last.meeting.turns.first?.span == Span(0, 14_900_000))
    try await store.undoAssignment(in: thirdKey)
    let undone = try await store.review(thirdKey)
    #expect(undone.meeting.turns.map(undone.author) == ["Ива"])
    #expect(try await store.review(secondKey).meeting.turns.map(\.text) == [(10..<34).map { "метка\($0)" }.joined(separator: " ")])
    try await store.close()
}

@Test func splitReplaysNoncontiguousSelectionsWithoutNamingInterveningWords() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    try await store.assign(.new("Ручей"), to: .turn("remote-0"), in: key)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE assignments SET selectedWords=?", arguments: [try JSONEncoder().encode([0, 9, 11, 13])])
    }
    let result = try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    let secondKey = try await store.analysisRun(for: result.meetingID).key
    for (k, expected) in [(key, [0, 9]), (secondKey, [1, 3])] {
        let actual = try await store.disk.db.read { try MeetingStore.readLines(k, $0).transcript.correctedWordNumbers }
        #expect(actual == [expected])
    }
    try await store.close()
}

@Test func splitRollsBackEvenWhenALaterEditMasksTheDroppedAssignment() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    for name in ["Лист", "Песок"] {
        try await store.assign(.new(name), to: .turn("remote-0"), in: key)
    }
    let target = UUID()
    try await store.disk.db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER dropEdit AFTER INSERT ON assignments
            WHEN (SELECT name FROM people WHERE id=NEW.person)='Лист'
            BEGIN DELETE FROM assignments WHERE id=NEW.id; END
            """)
    }
    func snapshot() async throws -> [String] {
        try await store.disk.db.read { db in
            try ["meetings","meetingNumbers","tracks","runs","words","turns","activity","voiceGroups","assignments","people"]
                .flatMap { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid").map(\.description) }
        }
    }
    let before = try await snapshot()
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await store.splitAnalysis(key.meetingID, at: 11_000_000, into: target)
    }
    #expect(try await snapshot() == before)
    try await store.close()
}

@Test func splitRejectsEitherSilentSideAndPinnedReferences() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    for cut: Int64 in [1_000_000, 49_100_000] {
        await #expect(throws: MeetingAudioError.splitWithoutSpeech) {
            try await store.splitAnalysis(key.meetingID, at: cut)
        }
    }
    _ = try await store.pinReference(.id(key.meetingID), reviewed: [Span(0, 50_000_000)!], replace: false)
    await #expect(throws: MeetingAudioError.invalidRange) {
        try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    }
    #expect(try await store.closedMeetingIDs() == [key.meetingID])
    #expect(try await store.analysisInputs(key).1.count == 49)
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM referenceTurns") } == 1)
    try await store.close()
}

@Test func splitCopiesRunChainAndSlicesBothTracksAndMetadata() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    let id = key.meetingID.uuidString, run = key.runID.uuidString
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET echo='clean',rawMicSaved=1")
        for ch in ["mic", "micClean", "micCopy"] {
            try db.execute(sql: """
                INSERT INTO words VALUES (?, ?, 0, 'один', 4000000, 4500000), (?, ?, 1, 'два', 12000000, 12500000)
                """, arguments: [run, ch, run, ch])
        }
        try db.execute(sql: """
            INSERT INTO turns VALUES (?, 'mic-0','mic',4000000,4500000,0,'один',1,NULL),
                                     (?, 'mic-1','mic',12000000,12500000,0,'два',1,NULL)
            """, arguments: [run, run])
        try db.execute(sql: """
            INSERT INTO meetingDevices VALUES (?, 'microphone',0,'Микрофон','usb',3),
                (?, 'output',0,'А','builtIn',4), (?, 'output',9000000,'Б','usb',5), (?, 'output',11000000,'В','other',6)
            """, arguments: [id, id, id, id])
        try db.execute(sql: "INSERT INTO echoParts VALUES (?,0,20,1),(?,10000000,30,0),(?,12000000,40,1)",
                       arguments: [run, run, run])
        try MeetingDatabase.addGap(db, key.meetingID, .mic, 9_000_000, 11_000_000, kind: .sleep)
        try MeetingDatabase.addGap(db, key.meetingID, .mic, 20_000_000, 22_000_000, reason: .noPackets)
        try MeetingDatabase.addGap(db, key.meetingID, .remote, 50_000_000, 51_000_000, kind: .stopEdge)
        try db.execute(sql: "UPDATE meetings SET outcome='partial'")
    }
    try await store.assign(.new("Лира"), to: .group(7), in: key)
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline)
    await #expect(throws: MeetingAudioError.invalidRange) { try await store.splitAnalysis(key.meetingID, at: 10_000_000) }
    let attempt = try await store.claim(trial)
    let (mic, remote, _) = try await store.analysisInputs(trial)
    let activity = [Activity(group: 7, span: Span(0, 51_000_000)!)]
    try await store.save(.activity(activity), key: trial, attempt: attempt, appRSS: 0, workerRSS: 0)
    try await store.save(.turns(Transcript.attributedTurns(microphone: mic, mac: remote, activity: activity)),
                         key: trial, attempt: attempt, appRSS: 0, workerRSS: 0)
    #expect(try await store.publishTrial(trial) == 0)
    let second = try await store.splitAnalysis(key.meetingID, at: 10_000_000)
    let next = try await store.analysisRun(for: second.meetingID)
    let base = try await store.key(forRunID: #require(next.baseRunID))
    #expect(base.meetingID == second.meetingID && base.runID != key.runID)
    #expect(try await store.analysisRun(trial).baseRunID == key.runID)
    #expect(next.publication == 2)
    for k in [base, next.key] {
        let review = try await store.review(k)
        #expect(review.groupNames[7]?.name == "Лира")
        #expect(review.canUndo == (k == base))
        #expect(try await store.rawMicrophone(k).map(\.text) == ["два"])
        #expect(try await store.microphoneCopy(k).map(\.text) == ["два"])
        #expect(try await store.analysisInputs(k).0.map(\.span) == [Span(2_000_000, 2_500_000)!])
        #expect(try await store.sourceTurns(k).filter { $0.channel == .mic }.map(\.id) == ["mic-0"])
        #expect(try await store.analysisInputs(k).1.first?.span.startUS == 0)
    }
    let left = try await store.recording(key.meetingID), right = try await store.recording(second.meetingID)
    #expect(left.outcome == .saved && right.outcome == .partial)
    #expect(left.tracks[0].audioGaps == [AudioGap(span: Span(9_000_000, 10_000_000)!, kind: .sleep)])
    #expect(right.tracks[0].audioGaps == [AudioGap(span: Span(0, 1_000_000)!, kind: .sleep),
                                       AudioGap(span: Span(10_000_000, 12_000_000)!, kind: .loss, reason: .noPackets)])
    #expect(right.tracks[1].audioGaps == [AudioGap(span: Span(40_000_000, 41_000_000)!, kind: .stopEdge)])
    #expect(right.positions.count == 2 && right.positions.allSatisfy { $0.closed && $0.confirmedUS == 41_000_000 })
    try await store.disk.db.read { db in
        let devices = try String.fetchAll(db, sql: """
            SELECT name||startUS FROM meetingDevices WHERE meeting=? ORDER BY role,startUS
            """, arguments: [second.meetingID.uuidString])
        #expect(devices == ["Микрофон0", "Б0", "В1000000"])
        let echo = try String.fetchAll(db, sql: """
            SELECT startUS||'/'||leadUS||'/'||measured FROM echoParts WHERE run=? ORDER BY startUS
            """, arguments: [next.id.uuidString])
        #expect(echo == ["0/30/0", "2000000/40/1"])
        #expect(try Int.fetchOne(db, sql: "SELECT count(DISTINCT number) FROM meetingNumbers") == 2)
    }
    try await store.close()
}

@Test func splitClipsASelectionWhoseRangeEndsAfterItsLastSelectedWord() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    try await store.assign(.new("Янтарь"), to: .turn("remote-0"), in: key)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE assignments SET selectedWords=?", arguments: [try JSONEncoder().encode([0, 2])])
    }
    let split = try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    #expect(try await store.review(key).canUndo)
    let right = try await store.analysisRun(for: split.meetingID)
    #expect(try await !store.review(right.key).canUndo)
    try await store.close()
}

@Test func splitRejectsCorruptSelectionsAndDoesNotCountRawEchoAsSpeech() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    try await store.assign(.new("Глина"), to: .turn("remote-0"), in: key)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE runs SET echo='clean'")
        try db.execute(sql: "INSERT INTO words VALUES (?,'mic',0,'эхо',0,200000)", arguments: [key.runID.uuidString])
        try db.execute(sql: "UPDATE assignments SET selectedWords=?", arguments: [try JSONEncoder().encode([0, 99])])
    }
    await #expect(throws: MeetingAudioError.splitWithoutSpeech) {
        try await store.splitAnalysis(key.meetingID, at: 1_000_000)
    }
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    }
    #expect(try await store.closedMeetingIDs() == [key.meetingID])
    #expect(try await store.analysisInputs(key).1.count == 49)
    try await store.close()
}

@Test func splitRejectsMissingWordsEvenOnTheMicrophoneTrack() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    let run = key.runID.uuidString
    try await store.disk.db.write { db in
        try db.execute(sql: "INSERT INTO words VALUES (?,'mic',0,'ответ',12000000,12500000)", arguments: [run])
        try db.execute(sql: "INSERT INTO turns VALUES (?,'mic-0','mic',12000000,12500000,0,'ответ',0,NULL)", arguments: [run])
        try db.execute(sql: """
            CREATE TRIGGER dropWord AFTER INSERT ON words WHEN NEW.channel='mic'
            BEGIN DELETE FROM words WHERE run=NEW.run AND channel='mic'; END
            """)
    }
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    }
    #expect(try await store.closedMeetingIDs() == [key.meetingID])
    #expect(try await store.analysisInputs(key).0.map(\.text) == ["ответ"])
    try await store.close()
}

@Test func splitKeepsUnknownTailAndInterruptedStopOnTheAffectedPart() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await monologue(store)
    try await store.disk.db.write { db in
        try db.execute(sql: "UPDATE meetings SET outcome='partial'")
        try db.execute(sql: "UPDATE tracks SET closed=0,unknownTail=1 WHERE channel='mic'")
        try db.execute(sql: """
            UPDATE tracks SET stopConfirmed=47000000,stopped=49000000,notified=50000000 WHERE channel='remote'
            """)
    }
    let result = try await store.splitAnalysis(key.meetingID, at: 11_000_000)
    let left = try await store.recording(key.meetingID), right = try await store.recording(result.meetingID)
    #expect(left.outcome == .saved)
    #expect(left.positions.allSatisfy { $0.closed && !$0.unknownTail && $0.stop == nil })
    #expect(right.outcome == .partial && right.tracks.allSatisfy { $0.gaps.isEmpty })
    #expect(right.positions[0].unknownTail && !right.positions[0].closed)
    #expect(right.positions[1].stop == AdmissionStop(channel: .remote, confirmedUS: 36_000_000,
                                                   stoppedUS: 38_000_000, notifiedUS: 39_000_000))
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory)
    #expect(try await reopened.recording(result.meetingID).outcome == .partial)
    #expect(try await reopened.analysisInputs(key).1.count == 10)
    let suffix = try await reopened.analysisRun(for: result.meetingID)
    #expect(try await reopened.analysisInputs(suffix.key).1.count == 39)
    try await reopened.close()
}
