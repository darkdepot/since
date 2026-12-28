import Foundation
import GRDB
import Testing
import WhisprCore
@testable import WhisprMeetings

private func token(_ text: String, _ start: Int64, _ duration: Int64) -> TimedWord {
    TimedWord(text: text, span: Span(start, start + duration)!)
}

private func seedLines(_ store: MeetingStore, mic: [TimedWord] = [], remote: [TimedWord], voices: [Int]) async throws -> ReviewKey {
    let key = ReviewKey(meetingID: UUID(), runID: UUID())
    try await store.disk.db.write { db in
        let run = key.runID.uuidString
        try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved')", arguments: [key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt,status,nextStep,publication) VALUES (?,?,0,'complete',5,1)",
                       arguments: [run, key.meetingID.uuidString])
        for (channel, words) in [("mic", mic), ("remote", remote)] {
            try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,10000000,1,1)",
                           arguments: [key.meetingID.uuidString, channel])
            for (n, word) in words.enumerated() {
                let voice = channel == "mic" ? 0 : voices[n]
                try db.execute(sql: "INSERT INTO words VALUES (?,?,?,?,?,?)",
                               arguments: [run, channel, n, word.text, word.span.startUS, word.span.endUS])
                try db.execute(sql: """
                    INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap) VALUES (?,?,?,?,?,?,?,0)
                    """, arguments: [run, "\(channel)-\(n)", channel, word.span.startUS, word.span.endUS, voice, word.text])
                if channel == "remote" {
                    try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups VALUES (?,?)", arguments: [run, voice])
                }
            }
        }
    }
    return key
}

@Test func storedTranscriptAndReviewAgreeOnAsidesAnswersAndStandaloneFillers() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let phrase = (0..<9).map { token("шаг", Int64($0) * 1_000_000, 1_000_000) }
    let reply = token("угу", 4_100_000, 400_000)
    let three = ["у", "меня", "готово"].enumerated().map { token($0.element, 4_100_000 + Int64($0.offset) * 200_000, 150_000) }
    let cases: [([TimedWord], [TimedWord], [Int], [String])] = [
        ([reply], phrase, Array(repeating: 1, count: 9), [phrase.map(\.text).joined(separator: " ")]),
        ([token("mm", 4_100_000, 200_000), token("hmm", 4_400_000, 200_000), token("hm", 4_700_000, 200_000),
          token("uh", 4_950_000, 200_000)], phrase, Array(repeating: 1, count: 9), [phrase.map(\.text).joined(separator: " ")]),
        (three, phrase, Array(repeating: 1, count: 9), ["шаг шаг шаг шаг шаг", "у меня готово", "шаг шаг шаг шаг"]),
        ([token("ответ", 4_100_000, 1_200_000)], phrase, Array(repeating: 1, count: 9),
         ["шаг шаг шаг шаг шаг", "ответ", "шаг шаг шаг шаг"]),
        ([token("да", 2_000_000, 200_000)], [token("готово?", 0, 1_000_000), token("принято", 3_000_000, 400_000)],
         [1, 2], ["готово?", "да", "принято"]),
        ([], [token("мм", 0, 100_000)], [1], [])
    ]
    for (mic, remote, voices, expected) in cases {
        let key = try await seedLines(store, mic: mic, remote: remote, voices: voices)
        let transcript = try await store.transcript(key)
        let review = try await store.review(key)
        #expect(transcript == review.meeting.turns)
        #expect(transcript.map(\.text) == expected)
        #expect(try await store.analysisInputs(key).0.map(\.text) == mic.map(\.text))
        if expected.count == 1 {
            #expect(transcript.first?.span == Span(0, 9_000_000))
        }
        if let microphone = transcript.first(where: { $0.channel == .mic }) {
            await #expect(throws: MeetingAudioError.invalidAssignment) {
                try await store.assign(.new("Метка"), to: .turn(microphone.id), in: key)
            }
        }
        if expected.isEmpty {
            let choice = try #require(try await store.reviewChoices().first { $0.run.key == key })
            #expect(choice.run.status == .complete && choice.unfinished)
        }
    }
    try await store.close()
}

@Test func transcriptAndScreenKeepSourceWordOrderAtEqualTimestamps() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let voices = Array(0...10)
    let key = try await seedLines(store, remote: voices.map { token("метка\($0)", 100_000, 50_000) }, voices: voices)
    let lines = try await store.transcript(key)
    #expect(lines.map(\.id) == voices.map { "remote-\($0)" })
    #expect(try await store.review(key).meeting.turns == lines)
    try await store.close()
}

@Test func migratedMiddleChunkKeepsItsWordsBackupAndReferenceAcrossTrialPublication() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let seed = try await MeetingStore.open(in: f.directory)
    let words = (0..<3).map { token("часть\($0)", Int64($0) * 500_000, 400_000) }
    let key = try await seedLines(seed, remote: words, voices: [1, 1, 1])
    try await seed.disk.db.write { db in
        try db.removeSchemasAfter14()
        try db.execute(sql: "DROP TABLE echoParts")
        try db.execute(sql: "ALTER TABLE assignments DROP COLUMN lastWord")
        try db.execute(sql: "PRAGMA user_version=12")
        try db.execute(sql: "INSERT INTO people VALUES ('actor',?,'Участник')", arguments: [key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO assignments(id,run,turn,person) VALUES (87,?,'remote-1','actor')",
                       arguments: [key.runID.uuidString])
    }
    try await seed.close()
    let dir = f.root.appending(path: "Backups")
    let before = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    let store = try await MeetingStore.open(in: f.directory)
    let added = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)).subtracting(before)
    try #require(added.count == 10)
    let copy = try DatabaseQueue(path: dir.appending(path: #require(added.first { $0.hasPrefix("before-13-") })).path)
    let v13 = try DatabaseQueue(path: dir.appending(path: #require(added.first { $0.hasPrefix("before-14-") })).path)
    let v14 = try DatabaseQueue(path: dir.appending(path: #require(added.first { $0.hasPrefix("before-15-") })).path)
    let v15 = try DatabaseQueue(path: dir.appending(path: #require(added.first { $0.hasPrefix("before-16-") })).path)
    let v16 = try DatabaseQueue(path: dir.appending(path: #require(added.first { $0.hasPrefix("before-17-") })).path)
    for (queue, version) in [(copy, 12), (v13, 13), (v14, 14), (v15, 15), (v16, 16), (store.disk.db, 22)] {
        try await queue.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == version)
            #expect(try db.columns(in: "assignments").contains { $0.name == "lastWord" } == (version >= 13))
            #expect(try db.tableExists("echoParts") == (version >= 14))
            #expect(try String.fetchOne(db, sql: "SELECT name FROM people WHERE id='actor'") == "Участник")
            #expect(try Int.fetchOne(db, sql: "SELECT id FROM assignments WHERE turn='remote-1' AND person='actor'") == 87)
        }
    }
    try copy.close()
    try v13.close()
    try v14.close()
    try v15.close()
    try v16.close()
    let legacy = try await store.review(key)
    #expect(legacy.meeting.people == [Participant(id: "actor", name: "Участник")])
    #expect(legacy.meeting.turns.map(legacy.author) == ["Голос 1", "Участник", "Голос 1"])
    #expect(try await store.transcript(key) == legacy.meeting.turns)
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline, cleanEcho: false)
    let attempt = try await store.claim(trial)
    let activity = [Activity(group: 2, span: Span(0, 2_000_000)!)]
    for step in [StepOutput.activity(activity), .turns(Transcript.attributedTurns(microphone: [], mac: words, activity: activity))] {
        try await store.save(step, key: trial, attempt: attempt, appRSS: 0, workerRSS: 0)
    }
    #expect(try await store.sourceTurns(trial).count == 1)
    #expect(try await store.publishTrial(trial) == 0)
    let published = try await store.review(trial)
    #expect(published.meeting.turns.map(published.author) == ["Голос 2", "Участник", "Голос 2"])
    _ = try await store.pinReference(.latest, reviewed: [Span(0, 2_000_000)!], replace: false)
    let reference = try #require(try await store.referenceCalls().first?.reference)
    #expect(reference.turns.map(\.span) == words.map(\.span))
    #expect(reference.turns.map(\.person) == ["voice:2", "actor", "voice:2"])
    try await store.close()
}

@Test(arguments: [true, false])
func publicationReplaysEditsInOrderWithoutNamingHiddenWords(changedWords: Bool) async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let words = ["раз", "два", "угу", "три", "четыре"].enumerated().map { token($0.element, Int64($0.offset) * 300_000, 200_000) }
    let voices = [1, 1, 2, 1, 1]
    let key = try await seedLines(store, remote: words, voices: voices)
    for name in ["Автор А", "Автор Б"] {
        try await store.assign(.new(name), to: .turn("remote-0"), in: key)
    }
    let number = try #require(try await store.reviewChoices().first?.number)
    let original = try await store.linesSummary(meetingNumber: number).0
    #expect(original.correctedWordNumbers == [[0, 1, 3, 4], [0, 1, 3, 4]])
    #expect(original.hidden.map(\.firstWord) == [2])
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline, cleanEcho: false)
    let attempt = try await store.claim(trial)
    let activity = zip(words, voices).map { Activity(group: $1 + 2, span: $0.span) }
    for step in [StepOutput.activity(activity), .turns(Transcript.attributedTurns(microphone: [], mac: words, activity: activity))] {
        try await store.save(step, key: trial, attempt: attempt, appRSS: 0, workerRSS: 0)
    }
    if changedWords {
        try await store.disk.db.write {
            try $0.execute(sql: "UPDATE words SET text='замена' WHERE run=? AND channel='remote' AND ordinal=2",
                           arguments: [trial.runID.uuidString])
        }
    }
    #expect(try await store.publishTrial(trial) == (changedWords ? 2 : 0))
    let after = try await store.linesSummary(meetingNumber: number).0
    #expect(after.correctedWordNumbers == (changedWords ? [] : original.correctedWordNumbers))
    #expect(after.hidden.map(\.firstWord) == [2])
    let published = try await store.review(trial)
    #expect(published.meeting.turns.map(published.author) == [changedWords ? "Голос 3" : "Автор Б"])
    try await store.close()
}

@Test func forgettingAnEarlierMergeKeepsEveryWordOfTheSurvivingEdit() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let words = [token("один", 0, 400_000), token("два", 500_000, 400_000)]
    let key = try await seedLines(store, remote: words, voices: [4, 7])
    try await store.assign(.new("Первый"), to: .turn("remote-0"), in: key, externalID: "A")
    let author = try #require(try await store.review(key).authors["remote-0"])
    try await store.assign(.existing(author.id), to: .turn("remote-1"), in: key)
    try await store.assign(.new("Второй"), to: .turn("remote-0"), in: key, externalID: "B")
    let merged = try await store.review(key)
    #expect(merged.meeting.turns.map(\.text) == ["один два"])
    try await store.forget(externalID: "A")
    let remaining = try await store.review(key)
    #expect(remaining.meeting.turns == merged.meeting.turns)
    #expect(remaining.authors["remote-0"]?.externalID == "B")
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline)
    let attempt = try await store.claim(trial)
    let activity = [Activity(group: 4, span: words[0].span), Activity(group: 7, span: words[1].span)]
    for step in [StepOutput.activity(activity), .turns(Transcript.attributedTurns(microphone: [], mac: words, activity: activity))] {
        try await store.save(step, key: trial, attempt: attempt, appRSS: 0, workerRSS: 0)
    }
    #expect(try await store.publishTrial(trial) == 0)
    #expect(try await store.review(trial).meeting.turns.map(\.text) == ["один два"])
    try await store.undoAssignment(in: key)
    let restored = try await store.review(key)
    #expect(!restored.canUndo && restored.meeting.turns.map(restored.author) == ["Голос 4", "Голос 7"])
    try await store.forget(externalID: "B")
    #expect(try await store.review(trial).authors.isEmpty)
    try await store.close()
}

@Test func mergedEditsKeepBothSourceVoicesAvailableToName() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let key = try await seedLines(store, remote: [token("один", 0, 400_000), token("два", 500_000, 400_000)], voices: [4, 7])
    let initial = try await store.review(key)
    #expect(initial.meeting.groups == [4, 7])
    try await store.assign(.new("Автор"), to: .turn("remote-0"), in: key)
    let person = try #require(try await store.review(key).authors["remote-0"])
    try await store.assign(.existing(person.id), to: .turn("remote-1"), in: key)
    let merged = try await store.review(key)
    #expect(merged.meeting.turns.map(\.text) == ["один два"])
    #expect(merged.meeting.groups == [4, 7])
    try await store.assign(.new("Имя голоса"), to: .group(7), in: key)
    let named = try await store.review(key)
    #expect(named.groupNames[7]?.name == "Имя голоса")
    #expect(named.meeting.turns.map(named.author) == ["Автор"])
    try await store.close()
}
