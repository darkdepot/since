import Foundation
import GRDB
import Testing
@testable import WhisprCore
@testable import WhisprMeetings

private let second: Int64 = 1_000_000
private struct Line: Sendable {
    let start, end: Int64
    let voice: Int
    var guessed: Bool? = false
    init(_ start: Int64, _ end: Int64, _ voice: Int, guessed: Bool? = false) {
        self.start = start
        self.end = end
        self.voice = voice
        self.guessed = guessed
    }
}

private func fill(_ db: Database, run: UUID, lines: [Line]) throws {
    for (i, line) in lines.enumerated() {
        try db.execute(sql: "INSERT OR IGNORE INTO voiceGroups VALUES (?,?)", arguments: [run.uuidString, line.voice])
        try db.execute(sql: """
            INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap,guessed)
            VALUES (?,?,'remote',?,?,?,'Вымышленная фраза',0,?)
            """, arguments: [run.uuidString, "remote-\(i)", line.start * second, line.end * second, line.voice, line.guessed])
    }
}

private func closedCall(_ store: MeetingStore, lines: [Line], stopped: Int = 100) async throws -> ReviewKey {
    let key = ReviewKey(meetingID: UUID(), runID: UUID())
    try await store.disk.db.write { db in
        let m = key.meetingID.uuidString
        try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved')", arguments: [m])
        for ch in ["mic", "remote"] {
            try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,3600000000,1,1)",
                           arguments: [m, ch])
        }
        try db.execute(sql: """
            INSERT INTO runs(id,meeting,stoppedAt,publication,status,nextStep)
            VALUES (?,?,?,1,'complete',5)
            """, arguments: [key.runID.uuidString, m, stopped])
        try fill(db, run: key.runID, lines: lines)
    }
    return key
}

private func sample(_ store: MeetingStore, base: ReviewKey, mode: String, lines: [Line], duration: Int) async throws -> UUID {
    let id = UUID()
    try await store.disk.db.write { db in
        try db.execute(sql: """
            INSERT INTO runs(id,meeting,stoppedAt,status,kind,baseRun,nextStep,mode,reprocessingDurationUS)
            VALUES (?,?,0,'complete','trial',?,5,?,?)
            """, arguments: [id.uuidString, base.meetingID.uuidString, base.runID.uuidString, mode, duration])
        try fill(db, run: id, lines: lines)
    }
    return id
}

@Test func publishedReferenceKeepsOnlyTheTransferredSpeakerAfterReassignment() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    let base = try await closedCall(store, lines: [Line(0, 10, 1)])
    try await store.assign(.new("Аня"), to: .group(1), in: base)
    try await store.assign(.new("Борис"), to: .group(1), in: base)
    let next = try await sample(store, base: base, mode: "offline", lines: [Line(0, 10, 2)], duration: 12)
    let published = ReviewKey(meetingID: base.meetingID, runID: next)
    #expect(try await store.publishTrial(published) == 0)
    let review = try await store.review(published)
    let speaker = try #require(review.groupNames[2])
    #expect(speaker.name == "Борис")
    _ = try await store.pinReference(.id(base.meetingID), reviewed: [Span(0, 10 * second)!], replace: false)
    let call = try #require(try await store.referenceCalls().first)
    #expect(call.visibleRun == next)
    #expect(call.reference.people == [speaker.id])
    #expect(call.reference.turns.map(\.person) == [speaker.id])
    try await store.close()
}

@Test func previousV11ReferencesSurviveMarkingASyntheticMeeting() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory)
    var owners: [ReferenceMeeting] = []
    let window = [Span(0, second)!]
    for _ in 0..<3 {
        let key = try await closedCall(store, lines: [Line(0, 1, 1)])
        owners.append(.id(key.meetingID))
        _ = try await store.pinReference(.id(key.meetingID), reviewed: window, replace: false)
    }
    // Reopen a populated v11 catalog in its original, pre-release form.
    try await store.disk.db.write { db in
        try db.removeSchemasAfter14()
        try db.execute(sql: """
            DROP TABLE echoParts;
            ALTER TABLE assignments DROP COLUMN lastWord;
            DROP TABLE meetingDevices;
            DROP TABLE syntheticVoiceMeetings;
            PRAGMA user_version=11;
            """)
    }
    try await store.close()
    let backups = f.root.appending(path: "Backups")
    let existing = Set(try FileManager.default.contentsOfDirectory(atPath: backups.path))
    let reopened = try await MeetingStore.open(in: f.directory)
    let added = Set(try FileManager.default.contentsOfDirectory(atPath: backups.path)).subtracting(existing)
    try #require(added.count == 11)
    let backup = try DatabaseQueue(path: backups.appending(path: #require(added.first { $0.hasPrefix("before-12-") })).path)
    try await backup.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 11)
        #expect(try !db.tableExists("syntheticVoiceMeetings"))
        #expect(try !db.tableExists("meetingDevices"))
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM voiceReferences") == 3)
    }
    try backup.close()
    let calls = try await reopened.referenceCalls(ownerMeetings: owners)
    #expect(calls.count == 3 && calls.allSatisfy { $0.reference.people == ["voice:1"] })
    _ = try await reopened.pinReference(.latest, reviewed: window, replace: true, synthetic: true)
    _ = try await reopened.pinReference(.latest, reviewed: window, replace: true)
    await #expect(throws: MeetingAudioError.invalidRange) {
        try await reopened.referenceCalls(ownerMeetings: owners)
    }
    try await reopened.close()
}
