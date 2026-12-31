import Foundation
import GRDB
import Testing
import WhisprCore
@testable import WhisprMeetings

extension Database {
    func removeTrimSchema() throws {
        try execute(sql: "DROP TABLE IF EXISTS cut_packedAudio")
        try execute(sql: "DROP TABLE IF EXISTS meetingTimeline")
        try execute(sql: "DROP TABLE IF EXISTS packedAudio")
        try execute(sql: "DROP TABLE IF EXISTS voiceRejections")
        try execute(sql: "DROP TABLE IF EXISTS voiceNames")
        try execute(sql: "DROP TABLE IF EXISTS voiceFingerprints")
        for table in MeetingDatabase.cutTables { try execute(sql: "DROP TABLE cut_\(table)") }
        try execute(sql: """
            DROP TABLE clippedWords;
            DROP TABLE recordingRanges;
            DROP TABLE cutPieces;
            ALTER TABLE deletedMeetings DROP COLUMN ranges;
            ALTER TABLE splitJournal DROP COLUMN kind;
            ALTER TABLE splitJournal DROP COLUMN runMap;
            """)
    }

    func removeSchemasAfter14() throws {
        try removeTrimSchema()
        try execute(sql: """
            DROP TABLE splitJournal;
            DROP TABLE recordingJoins;
            DROP TABLE deletedMeetings;
            DROP INDEX assignmentPerson;
            ALTER TABLE assignments DROP COLUMN selectedWords;
            ALTER TABLE people DROP COLUMN linkedAtAssignment;
            ALTER TABLE people DROP COLUMN externalID;
            """)
    }
}

@Test func externalIDsSurviveReopeningAndLineEditsTakePriority() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    try await f.queue(store).process(meeting: key.meetingID)
    let opaque = "  /метка:ABC?'  "
    try await store.assign(.new("Участник"), to: .group(2), in: key, externalID: opaque)
    try await store.assign(.new("Другой"), to: .turn("remote-1"), in: key)
    let local = try #require(try await store.review(key).authors["remote-1"])
    #expect(local.externalID == nil)
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await store.assign(.existing(local.id), to: .group(404), in: key, externalID: "wrong")
    }
    try await store.assign(.existing(local.id), to: .turn("remote-1"), in: key, externalID: "B")
    try await store.assign(.existing(local.id), to: .turn("remote-1"), in: key)
    await #expect(throws: MeetingAudioError.invalidAssignment) {
        try await store.assign(.existing(local.id), to: .group(2), in: key, externalID: "b")
    }
    try await store.close()

    let reopened = try await MeetingStore.open(in: f.directory)
    let review = try await reopened.review(key)
    #expect(review.meeting.turns.map(review.author) == ["Я", "Участник", "Другой"])
    #expect(review.meeting.turns.map { review.participant(for: $0)?.externalID } == [nil, opaque, "B"])
    #expect(review.authors["remote-1"]?.id == local.id)
    try await reopened.undoAssignment(in: key)
    #expect(try await reopened.review(key).authors["remote-1"]?.externalID == "B")
    try await reopened.close()
}

@Test func forgettingRemovesHiddenAndTransferredAssignmentsButKeepsUndoOrder() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let first = try await f.record(store)
    let second = try await f.record(store)
    for key in [first, second] { try await f.queue(store).process(meeting: key.meetingID) }
    try await store.assign(.new("Один"), to: .group(2), in: first, externalID: "a")
    try await store.assign(.new("Два"), to: .group(2), in: first, externalID: "A")
    try await store.assign(.new("Два"), to: .turn("remote-1"), in: first, externalID: "A")
    try await store.assign(.new("Один"), to: .turn("remote-1"), in: first, externalID: "keep")
    try await store.assign(.new("Два"), to: .turn("remote-1"), in: first, externalID: "A")
    try await store.assign(.new("Два"), to: .group(2), in: second, externalID: "A")
    let trial = try await store.createTrial(for: first.meetingID, mode: .offline)
    try await f.queue(store).processTrial(trial)
    #expect(try await store.publishTrial(trial) == 0)
    #expect(try await store.review(trial).authors["remote-1"]?.externalID == "A")
    #expect(try await store.review(first).groupNames[2]?.externalID == "A")

    #expect(try await store.forget(externalID: "A") == [first.meetingID, second.meetingID])
    #expect(try await store.forget(externalID: "A").isEmpty)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.directory)
    let cleared = try await reopened.review(second)
    #expect(!cleared.canUndo && cleared.meeting.people.isEmpty)
    #expect(cleared.meeting.turns.map(cleared.author) == ["Я", "Голос 2", "Голос 2"])
    for key in [first, trial] {
        let review = try await reopened.review(key)
        #expect(review.meeting.people.map(\.externalID) == ["a", "keep"])
        #expect(review.authors["remote-1"]?.externalID == "keep")
        #expect(review.canUndo == (key == first))
        try await reopened.undoAssignment(in: key)
    }
    #expect(try await reopened.review(trial).authors["remote-1"]?.externalID == "keep")
    let remaining = try await reopened.review(first)
    #expect(remaining.authors.isEmpty && remaining.groupNames[2]?.externalID == "a")
    try await reopened.undoAssignment(in: first)
    let original = try await reopened.review(first)
    #expect(!original.canUndo && original.meeting.turns.map(original.author) == ["Я", "Голос 2", "Голос 2"])
    try await reopened.close()
}

@Test func failedForgetRollsBackTheEntireHistory() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    try await f.queue(store).process(meeting: key.meetingID)
    try await store.assign(.new("Первый"), to: .group(2), in: key, externalID: "A")
    try await store.disk.db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER failForget BEFORE DELETE ON people BEGIN SELECT RAISE(ABORT, 'interrupted'); END
            """)
    }
    await #expect(throws: MeetingAudioError.unavailable) { try await store.forget(externalID: "A") }
    let review = try await store.review(key)
    #expect(review.canUndo && review.groupNames[2]?.externalID == "A")
    try await store.close()
}

@Test func undoingTheFirstLinkRestoresTheExistingLocalPerson() async throws {
    let f = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let store = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(store)
    try await f.queue(store).process(meeting: key.meetingID)
    try await store.assign(.new("Первый"), to: .group(2), in: key)
    let person = try #require(try await store.review(key).groupNames[2])
    try await store.assign(.existing(person.id), to: .turn("remote-0"), in: key, externalID: "wrong")
    try await store.undoAssignment(in: key)
    #expect(try await store.review(key).groupNames[2] == person)
    #expect(try await store.forget(externalID: "wrong").isEmpty)
    try await store.assign(.existing(person.id), to: .turn("remote-1"), in: key, externalID: "right")
    let trial = try await store.createTrial(for: key.meetingID, mode: .offline)
    try await f.queue(store).processTrial(trial)
    #expect(try await store.publishTrial(trial) == 0)
    try await store.undoAssignment(in: key)
    #expect(try await store.review(trial).authors["remote-1"]?.externalID == "right")
    try await store.close()
}

@Test func restoringBefore15RecoversNamesAndBothTracksAfterAnIncompatibleSchema() async throws {
    let f = ReviewFixture()
    let files = FileManager.default
    defer { try? files.removeItem(at: f.root) }
    let seed = try await MeetingStore.open(in: f.directory, deadlineClock: TestRecordingClock())
    let key = try await f.record(seed)
    try await f.queue(seed).process(meeting: key.meetingID)
    try await seed.assign(.new("Первый"), to: .group(2), in: key)
    try await seed.assign(.new("Второй"), to: .turn("remote-1"), in: key)
    let parts = try await seed.recording(key.meetingID).tracks.flatMap(\.parts)
    try #require(parts.count == 4)
    let bytes = try parts.map { try Data(contentsOf: $0.file) }
    try await seed.disk.db.write { db in
        try db.removeSchemasAfter14()
        try db.execute(sql: "PRAGMA user_version=14")
    }
    try await seed.close()
    let backups = f.root.appending(path: "Backups")
    let previous = Set(try files.contentsOfDirectory(atPath: backups.path))
    let migrated = try await MeetingStore.open(in: f.directory)
    let added = Set(try files.contentsOfDirectory(atPath: backups.path)).subtracting(previous)
    try #require(added.count == 12)
    let backup = backups.appending(path: try #require(added.first { $0.hasPrefix("before-15-") }))
    let review = try await migrated.review(key)
    #expect(review.meeting.turns.map(review.author) == ["Я", "Первый", "Второй"])
    #expect(review.meeting.people.allSatisfy { $0.externalID == nil })
    #expect(try parts.map { try Data(contentsOf: $0.file) } == bytes)

    // Exercise the older reader's version guard without building another executable.
    try await migrated.undoAssignment(in: key)
    try await migrated.disk.db.write { try $0.execute(sql: "PRAGMA user_version=27") }
    try await migrated.close()
    await #expect(throws: MeetingAudioError.incompatibleSchema) { try await MeetingStore.open(in: f.directory) }
    let database = f.root.appending(path: "localcalls.sqlite")
    try files.removeItem(at: database)
    try files.copyItem(at: backup, to: database)
    let restored = try await MeetingStore.open(in: f.directory)
    let after = try await restored.review(key)
    #expect(after.meeting.turns.map(after.author) == ["Я", "Первый", "Второй"])
    let restoredParts = try await restored.recording(key.meetingID).tracks.flatMap(\.parts)
    #expect(try restoredParts.map { try Data(contentsOf: $0.file) } == bytes)
    try await restored.close()
}
