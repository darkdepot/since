import CryptoKit
import Foundation
import GRDB
import Testing
@testable import SinceAnalysis
import SinceCore
@testable import SinceMeetings

@Test func syncTablesMatchesSplitTablesWithoutCutPiecesOrPackedAudio() {
    #expect(MeetingDatabase.syncTables == MeetingDatabase.splitTables.filter { $0 != "cutPieces" && $0 != "packedAudio" })
    #expect(!MeetingDatabase.syncTables.contains("cutPieces"))
    #expect(!MeetingDatabase.syncTables.contains("packedAudio"))
    #expect(MeetingDatabase.syncTables.contains("parts"))
    #expect(MeetingDatabase.syncTables.contains("gaps"))
    #expect(MeetingDatabase.syncTables.contains("turns"))
    #expect(MeetingDatabase.syncTables.contains("assignments"))
    #expect(MeetingDatabase.syncTables.contains("voiceNames"))
    #expect(MeetingDatabase.syncTables.contains("voiceRejections"))
}

@Test func exportAndImportPreservesPublishedRunTurnsNamesAndExcludesFingerprintsAndCutPieces() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    // Pre-populate target store with an unrelated recording and assignments so target's
    // nextAssignment and meetingNumbers start above 1 (tests U13 ID re-issuance).
    let existingTarget = try await targetFixture.record(targetStore)
    try await targetFixture.queue(targetStore).process(meeting: existingTarget.meetingID)
    try await targetStore.assign(.new("Существующий"), to: .group(2), in: existingTarget, externalID: UUID().uuidString)
    try await targetStore.assign(.new("Другой"), to: .turn("remote-0"), in: existingTarget, externalID: UUID().uuidString)

    // Build source recording with assignments, line override (with selectedWords BLOB),
    // voiceNames, voiceRejections, voiceFingerprints, a published trial run (2 runs total), and a cut piece.
    let key = try await sourceFixture.record(sourceStore)
    try await sourceFixture.queue(sourceStore).process(meeting: key.meetingID)
    let extGroup = UUID().uuidString
    let extLine = UUID().uuidString
    let extVoice = UUID().uuidString
    let extRejected = UUID().uuidString
    try await sourceStore.assign(.new("Анна"), to: .group(2), in: key, externalID: extGroup)
    try await sourceStore.assign(.new("Борис"), to: .turn("remote-1"), in: key, externalID: extLine)
    // Publish a trial run so runs has 2 entries (older run + published trial with baseRun).
    let trial = try await sourceStore.createTrial(for: key.meetingID, mode: .offline)
    try await sourceFixture.queue(sourceStore).processTrial(trial)
    #expect(try await sourceStore.publishTrial(trial) == 0)

    // Add voiceNames, voiceRejections, voiceFingerprints, selectedWords BLOB, and a cutPiece on source.
    let selectedBlob = try JSONEncoder().encode([1])
    try await sourceStore.disk.db.write { db in
        try db.execute(sql: "UPDATE assignments SET selectedWords=? WHERE run=? AND turn='remote-1'",
                       arguments: [selectedBlob, trial.runID.uuidString])
        try db.execute(sql: "INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 3, ?)",
                       arguments: [trial.runID.uuidString, extVoice])
        try db.execute(sql: "INSERT INTO voiceRejections(id, run, voice, externalID, transferred) VALUES (\(MeetingStore.nextAssignment), ?, 3, ?, 0)",
                       arguments: [trial.runID.uuidString, extRejected])
        try db.execute(sql: "INSERT INTO voiceFingerprints(run, voice, modelVersion, inputHash, mixed, vector) VALUES (?, 2, 'v1', 'hash', 0, ?)",
                       arguments: [trial.runID.uuidString, Data([1, 2, 3, 4])])
        try db.execute(sql: "INSERT INTO cutPieces(id, meeting, expiresAt) VALUES (?, ?, 9999999999)",
                       arguments: [UUID().uuidString, key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO recordingRanges(meeting, piece, origin, startUS, endUS, frames) VALUES (?, '', ?, 0, 2000000, 48000)",
                       arguments: [key.meetingID.uuidString, key.meetingID.uuidString])
        try db.execute(sql: "INSERT INTO recordingRanges(meeting, piece, origin, startUS, endUS, frames) VALUES (?, 'hidden-piece', ?, 2000000, 3000000, 24000)",
                       arguments: [key.meetingID.uuidString, key.meetingID.uuidString])
    }

    let snapshot = try await sourceStore.exportSyncRecording(key.meetingID)
    #expect(snapshot.tables["runs"]?.count == 1)
    #expect(snapshot.tables["runs"]?[0]["id"] == .string(trial.runID.uuidString))
    #expect(snapshot.tables["runs"]?[0]["baseRun"] == .null)
    #expect(snapshot.tables["cutPieces"] == nil)
    #expect(snapshot.tables["voiceFingerprints"]?.count == 1)
    #expect(snapshot.tables["recordingRanges"]?.count == 1)
    #expect(snapshot.mentionedExternalPersonIDs == Set([extGroup, extLine, extVoice, extRejected].compactMap(UUID.init(uuidString:))))

    let result = try await targetStore.importSyncRecording(snapshot)
    if case .applied = result {} else { Issue.record("Expected .applied, got \(result)") }

    // Verify imported recording, run, review, names, BLOB, and excluded tables.
    let importedRun = try await targetStore.analysisRun(for: key.meetingID)
    #expect(importedRun.key == trial)
    #expect(importedRun.status == .complete)
    #expect(importedRun.step == nil)

    let sourceReview = try await sourceStore.review(trial)
    let targetReview = try await targetStore.review(trial)
    #expect(targetReview.meeting.turns == sourceReview.meeting.turns)
    #expect(targetReview.meeting.turns.map(targetReview.author) == sourceReview.meeting.turns.map(sourceReview.author))
    #expect(targetReview.authors["remote-1"]?.externalID == extLine)
    #expect(targetReview.groupNames[2]?.externalID == extGroup)

    // Verify re-issued IDs do not collide with existingTarget and linkedAtAssignment matches new IDs.
    try await targetStore.disk.db.read { db in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM runs WHERE meeting=?", arguments: [key.meetingID.uuidString]) == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM voiceFingerprints WHERE run=?", arguments: [trial.runID.uuidString]) == 0)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM cutPieces WHERE meeting=?", arguments: [key.meetingID.uuidString]) == 0)
        let importedSelected = try Data.fetchOne(db, sql: "SELECT selectedWords FROM assignments WHERE run=? AND turn='remote-1'",
                                                 arguments: [trial.runID.uuidString])
        #expect(importedSelected == selectedBlob)
        let existingMax = try Int64.fetchOne(db, sql: "SELECT max(id) FROM assignments WHERE run=?",
                                             arguments: [existingTarget.runID.uuidString]) ?? 0
        let importedMin = try Int64.fetchOne(db, sql: "SELECT min(id) FROM assignments WHERE run=?",
                                             arguments: [trial.runID.uuidString]) ?? 0
        #expect(importedMin > existingMax)
        let linked = try Int64.fetchOne(db, sql: "SELECT linkedAtAssignment FROM people WHERE meeting=? AND externalID=?",
                                        arguments: [key.meetingID.uuidString, extGroup])
        let groupAssignmentID = try Int64.fetchOne(db, sql: "SELECT id FROM assignments WHERE run=? AND voice=2",
                                                   arguments: [trial.runID.uuidString])
        #expect(linked == groupAssignmentID)
    }

    // Repeat import (even with shuffled rows) changes zero rows (AC2).
    var shuffled = snapshot
    shuffled.tables["words"]?.reverse()
    shuffled.tables["turns"]?.reverse()
    let changesBefore = try await targetStore.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    let repeatResult = try await targetStore.importSyncRecording(shuffled)
    let changesAfter = try await targetStore.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    if case .unchanged = repeatResult {} else { Issue.record("Expected .unchanged, got \(repeatResult)") }
    #expect(changesAfter == changesBefore)
}

@Test func unreadablePartExportsGapWithoutMutatingSourceDatabase() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    // Record a clean gap-free meeting from 0 so outcome is `.saved`.
    let recorder = try await sourceStore.createRecording()
    for channel in [Channel.mic, .remote] {
        try await recorder.requireAccepted(Array(repeating: Int16(400), count: 24_000), channel: channel, startUS: 0)
        try await recorder.requireCheckpoint(channel, atLeast: 1_000_000)
        try await recorder.requireAccepted(Array(repeating: Int16(500), count: 24_000), channel: channel, startUS: 1_000_000)
        try await recorder.requireCheckpoint(channel, atLeast: 2_000_000)
    }
    _ = try await recorder.waitForClose(endUS: 2_000_000)
    let key = try await sourceStore.analysisRun(for: recorder.id).key
    let cleanQueue = ProcessingQueue(store: sourceStore, transcribe: { track, _ in
        let spans = track.channel == .mic ? [Span(0, 500_000)!] : [Span(500_000, 1_500_000)!]
        return (spans.map { TimedWord(text: "Фраза", span: $0) }, 1024)
    }, diarize: { _, _, _ in [Activity(group: 1, span: Span(500_000, 1_500_000)!)] })
    try await cleanQueue.process(meeting: key.meetingID)

    let before = try await sourceStore.recording(key.meetingID)
    #expect(before.outcome == .saved)
    let remoteTrack = try #require(before.tracks.first { $0.channel == .remote })
    let damagedPart = try #require(remoteTrack.parts.first)

    // Corrupt the part WAV on disk without touching recordings.sqlite.
    try Data("corrupted-audio-bytes".utf8).write(to: damagedPart.file)

    let unreadable = try await sourceStore.unreadableParts(for: key.meetingID)
    #expect(unreadable == [SyncUnreadablePart(channel: .remote, number: damagedPart.number)])

    let snapshot = try await sourceStore.exportSyncRecording(key.meetingID, unreadableParts: unreadable)

    // Source database must remain completely untouched (U9).
    let afterSource = try await sourceStore.recording(key.meetingID)
    #expect(afterSource.outcome == .saved)
    #expect(afterSource.tracks.first { $0.channel == .remote }?.parts.count == remoteTrack.parts.count)
    #expect(afterSource.tracks.first { $0.channel == .remote }?.audioGaps.contains(where: { $0.reason == .unreadable }) == false)

    // Target receives the recording with an unreadable gap and partial outcome.
    let importedResult = try await targetStore.importSyncRecording(snapshot)
    if case .applied = importedResult {} else { Issue.record("Expected .applied, got \(importedResult)") }
    let imported = try await targetStore.recording(key.meetingID)
    #expect(imported.outcome == .partial)
    let importedRemote = try #require(imported.tracks.first { $0.channel == .remote })
    #expect(!importedRemote.parts.contains(where: { $0.number == damagedPart.number }))
    #expect(importedRemote.audioGaps.contains { $0.kind == .loss && $0.reason == .unreadable && $0.span.startUS == damagedPart.startUS })
}

@Test func unknownColumnsAreSkippedMissingColumnsUseDefaultsAndDeletedRecordingStaysDeleted() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    let key = try await sourceFixture.record(sourceStore)
    try await sourceFixture.queue(sourceStore).process(meeting: key.meetingID)
    var snapshot = try await sourceStore.exportSyncRecording(key.meetingID)

    // Add unknown table & unknown column, drop defaulted columns (U5).
    snapshot.tables["futureTable"] = [["id": .string("ignored")]]
    snapshot.tables["runs"]?[0]["futureCol"] = .string("v2")
    snapshot.tables["runs"]?[0].removeValue(forKey: "reviewFinished")
    snapshot.tables["runs"]?[0].removeValue(forKey: "untransferred")
    snapshot.tables["turns"]?[0]["extraMeta"] = .int(99)
    snapshot.tables["turns"]?[0].removeValue(forKey: "guessed")

    let compatResult = try await targetStore.importSyncRecording(snapshot)
    if case .applied = compatResult {} else { Issue.record("Expected .applied, got \(compatResult)") }
    let run = try await targetStore.analysisRun(for: key.meetingID)
    #expect(run.status == .complete)

    // Delete locally in targetStore -> re-importing must not resurrect it (U7).
    try await targetStore.deleteMeeting(key.meetingID)
    #expect(try await targetStore.isRecordingLocallyDeleted(key.meetingID))
    #expect(try await targetStore.importSyncRecording(snapshot) == .locallyDeleted)
    await #expect(throws: MeetingAudioError.missingMeeting) {
        _ = try await targetStore.recording(key.meetingID)
    }

    // With allowResetReimport (completed full data reset, pending == 0), the same snapshot is accepted again (AC5).
    let resetReimport = try await targetStore.importSyncRecording(snapshot, allowResetReimport: true)
    if case .applied = resetReimport {} else { Issue.record("Expected .applied after reset reimport, got \(resetReimport)") }
    let restoredRun = try await targetStore.analysisRun(for: key.meetingID)
    #expect(restoredRun.status == .complete)
}

@Test func changedUtteranceDoesNotInheritLocalSpeakerNameOnNewRun() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    let sec: Int64 = 1_000_000
    let recorder = try await sourceStore.createRecording()
    for channel in [Channel.mic, .remote] {
        for s in 0..<12 {
            try await recorder.requireAccepted(Array(repeating: Int16(400), count: 24_000),
                                               channel: channel, startUS: Int64(s) * sec)
            try await recorder.requireCheckpoint(channel, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await recorder.waitForClose(endUS: 12 * sec)

    let queue1 = ProcessingQueue(
        store: sourceStore,
        transcribe: { track, _ in
            if track.channel == .mic {
                return ([TimedWord(text: "Привет", span: Span(0, 1 * sec)!),
                         TimedWord(text: "Понял", span: Span(5 * sec, 6 * sec)!)], 0)
            }
            return ([
                TimedWord(text: "Неизменная", span: Span(2 * sec, 3 * sec)!),
                TimedWord(text: "фраза", span: Span(3 * sec, 4 * sec)!),
                TimedWord(text: "Старое", span: Span(7 * sec, 8 * sec)!),
                TimedWord(text: "слово", span: Span(8 * sec, 9 * sec)!)
            ], 0)
        },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(2 * sec, 4 * sec)!),
             Activity(group: 2, span: Span(7 * sec, 9 * sec)!)]
        }
    )
    try await queue1.process(meeting: recorder.id)
    let run1 = try await sourceStore.analysisRun(for: recorder.id)

    let snap1 = try await sourceStore.exportSyncRecording(recorder.id)
    let res1 = try await targetStore.importSyncRecording(snap1)
    guard case .applied(let fp1, _, _) = res1 else {
        Issue.record("Expected initial .applied")
        return
    }

    // On target, user locally assigns names to BOTH remote turns.
    let targetReview1 = try await targetStore.review(run1.key)
    let remoteTurns = targetReview1.meeting.turns.filter { $0.channel == .remote }
    #expect(remoteTurns.count == 2)
    let keptExt = UUID().uuidString
    let droppedExt = UUID().uuidString
    try await targetStore.assign(.new("Анна Сохранённая"), to: .turn(remoteTurns[0].id), in: run1.key, externalID: keptExt)
    try await targetStore.assign(.new("Борис Изменённый"), to: .turn(remoteTurns[1].id), in: run1.key, externalID: droppedExt)

    // Source produces a new published run where turn 0 is identical, while turn 1's words changed.
    let trial = try await sourceStore.createTrial(for: recorder.id, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: sourceStore,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(2 * sec, 4 * sec)!),
             Activity(group: 2, span: Span(7 * sec, 9 * sec)!)]
        }
    )
    try await trialQueue.processTrial(trial)
    try await sourceStore.disk.db.write { db in
        try db.execute(sql: "UPDATE words SET text='Новое' WHERE run=? AND channel='remote' AND ordinal=2",
                       arguments: [trial.runID.uuidString])
        try db.execute(sql: "UPDATE turns SET text='Новое слово' WHERE run=? AND channel='remote' AND startUS=?",
                       arguments: [trial.runID.uuidString, 7 * sec])
    }
    _ = try await sourceStore.publishTrial(trial)

    let snap2 = try await sourceStore.exportSyncRecording(recorder.id)
    let res2 = try await targetStore.importSyncRecording(snap2, lastAccepted: fp1)
    guard case .applied(_, let hadLocalEdits, _) = res2 else {
        Issue.record("Expected .applied on run 2")
        return
    }
    #expect(hadLocalEdits)

    let targetReview2 = try await targetStore.review(trial)
    let updatedTurns = targetReview2.meeting.turns.filter { $0.channel == .remote }
    #expect(updatedTurns.count == 2)
    // Unchanged utterance keeps its local name; modified utterance does NOT inherit a stale name (AC1).
    #expect(targetReview2.authors[updatedTurns[0].id]?.externalID == keptExt)
    #expect(targetReview2.authors[updatedTurns[1].id]?.externalID == nil)
}

@Test func groupEditDoesNotLeakToChangedUtteranceAndHistoryUsesLatestAuthor() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    let sec: Int64 = 1_000_000
    let recorder = try await sourceStore.createRecording()
    for channel in [Channel.mic, .remote] {
        for s in 0..<12 {
            try await recorder.requireAccepted(Array(repeating: Int16(400), count: 24_000),
                                               channel: channel, startUS: Int64(s) * sec)
            try await recorder.requireCheckpoint(channel, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await recorder.waitForClose(endUS: 12 * sec)

    let queue1 = ProcessingQueue(
        store: sourceStore,
        transcribe: { track, _ in
            if track.channel == .mic {
                return ([TimedWord(text: "Пауза", span: Span(4 * sec, 5 * sec)!)], 0)
            }
            return ([
                TimedWord(text: "Стабильная", span: Span(1 * sec, 3 * sec)!),
                TimedWord(text: "Меняемая", span: Span(6 * sec, 8 * sec)!),
                TimedWord(text: "Последняя", span: Span(9 * sec, 11 * sec)!)
            ], 0)
        },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(1 * sec, 8 * sec)!),
             Activity(group: 2, span: Span(9 * sec, 11 * sec)!)]
        }
    )
    try await queue1.process(meeting: recorder.id)
    let run1 = try await sourceStore.analysisRun(for: recorder.id)

    // Source pre-assigns line 2 to Anna before export (Finding 4).
    let annaExt = UUID().uuidString
    let borisExt = UUID().uuidString
    let groupExt = UUID().uuidString
    let srcReview1 = try await sourceStore.review(run1.key)
    let srcTurns1 = srcReview1.meeting.turns.filter { $0.channel == .remote }
    try await sourceStore.assign(.new("Анна"), to: .turn(srcTurns1[2].id), in: run1.key, externalID: annaExt)

    let snap1 = try await sourceStore.exportSyncRecording(recorder.id)
    let res1 = try await targetStore.importSyncRecording(snap1)
    guard case .applied(let fp1, _, _) = res1 else {
        Issue.record("Expected initial .applied")
        return
    }

    // On target: assign group 1 locally, and toggle line 2 Anna -> Boris -> Anna (Finding 2 & Finding 4).
    try await targetStore.assign(.new("Группа Локальная"), to: .group(1), in: run1.key, externalID: groupExt)
    let tgtReview1 = try await targetStore.review(run1.key)
    let tgtTurns1 = tgtReview1.meeting.turns.filter { $0.channel == .remote }
    try await targetStore.assign(.new("Борис"), to: .turn(tgtTurns1[2].id), in: run1.key, externalID: borisExt)
    try await targetStore.assign(.new("Анна"), to: .turn(tgtTurns1[2].id), in: run1.key, externalID: annaExt)

    // Source produces run 2: turn 0 unchanged, turn 1 words CHANGED (same span & voice 1!), turn 2 unchanged (Anna).
    let trial = try await sourceStore.createTrial(for: recorder.id, mode: .offline)
    let trialQueue = ProcessingQueue(
        store: sourceStore,
        transcribe: { _, _ in ([], 0) },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(1 * sec, 8 * sec)!),
             Activity(group: 2, span: Span(9 * sec, 11 * sec)!)]
        }
    )
    try await trialQueue.processTrial(trial)
    try await sourceStore.disk.db.write { db in
        try db.execute(sql: "UPDATE words SET text='Изменённая' WHERE run=? AND channel='remote' AND ordinal=1",
                       arguments: [trial.runID.uuidString])
        try db.execute(sql: "UPDATE turns SET text='Изменённая' WHERE run=? AND channel='remote' AND startUS=?",
                       arguments: [trial.runID.uuidString, 6 * sec])
    }
    _ = try await sourceStore.publishTrial(trial)
    try await sourceStore.assign(.new("Анна"), to: .turn(srcTurns1[2].id), in: trial, externalID: annaExt)

    let snap2 = try await sourceStore.exportSyncRecording(recorder.id)
    let res2 = try await targetStore.importSyncRecording(snap2, lastAccepted: fp1)
    guard case .applied = res2 else {
        Issue.record("Expected .applied on run 2")
        return
    }

    let tgtReview2 = try await targetStore.review(trial)
    let tgtTurns2 = tgtReview2.meeting.turns.filter { $0.channel == .remote }
    #expect(tgtTurns2.count == 3)
    // Turn 0 (unchanged utterance in group 1) keeps local group name.
    #expect(tgtReview2.authors[tgtTurns2[0].id]?.externalID == groupExt)
    // Turn 1 (changed utterance in group 1) MUST NOT inherit local group name!
    #expect(tgtReview2.authors[tgtTurns2[1].id]?.externalID == nil)
    #expect(tgtReview2.groupNames[1] == nil)
    // Turn 2 (Anna -> Boris -> Anna) stays Anna, NOT overwritten by stale Boris!
    #expect(tgtReview2.authors[tgtTurns2[2].id]?.externalID == annaExt)

    // Verify incoming manual line override beats fallback local group name (line > group invariant).
    let trial2 = try await sourceStore.createTrial(for: recorder.id, mode: .offline)
    try await trialQueue.processTrial(trial2)
    try await sourceStore.disk.db.write { db in
        try db.execute(sql: "UPDATE words SET text='Другая' WHERE run=? AND channel='remote' AND ordinal=1",
                       arguments: [trial2.runID.uuidString])
        try db.execute(sql: "UPDATE turns SET text='Другая' WHERE run=? AND channel='remote' AND startUS=?",
                       arguments: [trial2.runID.uuidString, 6 * sec])
    }
    _ = try await sourceStore.publishTrial(trial2)
    try await sourceStore.assign(.new("Анна"), to: .turn(srcTurns1[0].id), in: trial2, externalID: annaExt)
    let snap3 = try await sourceStore.exportSyncRecording(recorder.id)
    let freshTargetFixture = ReviewFixture()
    defer { try? FileManager.default.removeItem(at: freshTargetFixture.root) }
    let freshTarget = try await MeetingStore.open(in: freshTargetFixture.directory, deadlineClock: TestRecordingClock())
    defer { Task { try? await freshTarget.close() } }
    guard case .applied(let freshFP1, _, _) = try await freshTarget.importSyncRecording(snap1) else {
        Issue.record("Expected .applied")
        return
    }
    try await freshTarget.assign(.new("Группа Локальная"), to: .group(1), in: run1.key, externalID: groupExt)
    _ = try await freshTarget.importSyncRecording(snap3, lastAccepted: freshFP1)
    let freshRev = try await freshTarget.review(trial2)
    let freshTurns = freshRev.meeting.turns.filter { $0.channel == .remote }
    #expect(freshRev.authors[freshTurns[0].id]?.externalID == annaExt)
    #expect(freshRev.authors[freshTurns[1].id]?.externalID == nil)
}

@Test func lastUtteranceBeforeContinuationWithoutLongPauseKeepsLocalName() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    let sec: Int64 = 1_000_000
    let rec1 = try await sourceStore.createRecording()
    for ch in [Channel.mic, .remote] {
        for s in 0..<10 {
            try await rec1.requireAccepted(Array(repeating: Int16(400), count: 24_000), channel: ch, startUS: Int64(s) * sec)
            try await rec1.requireCheckpoint(ch, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await rec1.waitForClose(endUS: 10 * sec)

    let q1 = ProcessingQueue(
        store: sourceStore,
        transcribe: { track, _ in
            track.channel == .remote
                ? ([TimedWord(text: "Крайняя", span: Span(8 * sec, 9_900_000)!)], 0)
                : ([], 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(8 * sec, 9_900_000)!)] }
    )
    try await q1.process(meeting: rec1.id)
    let run1 = try await sourceStore.analysisRun(for: rec1.id)

    let snap1 = try await sourceStore.exportSyncRecording(rec1.id)
    let r1 = try await targetStore.importSyncRecording(snap1)
    guard case .applied(let fp1, _, _) = r1 else { Issue.record("Expected .applied"); return }

    let keptExt = UUID().uuidString
    let rev1 = try await targetStore.review(run1.key)
    let lastTurn = try #require(rev1.meeting.turns.first { $0.channel == .remote })
    try await targetStore.assign(.new("Светлана"), to: .turn(lastTurn.id), in: run1.key, externalID: keptExt)

    // Continue at 10.0s with next word of SAME voice starting at 10.1s (only 0.2s after 9.9s!).
    let part2 = try await sourceStore.createRecording()
    for ch in [Channel.mic, .remote] {
        for s in 0..<4 {
            try await part2.requireAccepted(Array(repeating: Int16(400), count: 24_000), channel: ch, startUS: Int64(s) * sec)
            try await part2.requireCheckpoint(ch, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await part2.waitForClose(endUS: 4 * sec)
    try await sourceStore.appendRecording(part2.id, to: rec1.id, at: 10 * sec)

    let q2 = ProcessingQueue(
        store: sourceStore,
        transcribe: { track, _ in
            track.channel == .remote
                ? ([TimedWord(text: "Крайняя", span: Span(8 * sec, 9_900_000)!),
                    TimedWord(text: "Продолжение", span: Span(10_100_000, 12 * sec)!)], 0)
                : ([], 0)
        },
        diarize: { _, _, _ in [Activity(group: 1, span: Span(8 * sec, 12 * sec)!)] }
    )
    try await q2.process(meeting: rec1.id)

    let snap2 = try await sourceStore.exportSyncRecording(rec1.id)
    let r2 = try await targetStore.importSyncRecording(snap2, lastAccepted: fp1)
    guard case .applied = r2 else { Issue.record("Expected .applied on run 2"); return }

    let run2 = try await targetStore.analysisRun(for: rec1.id)
    let rev2 = try await targetStore.review(run2.key)
    let turns2 = rev2.meeting.turns.filter { $0.channel == .remote }
    #expect(turns2.map(\.text) == ["Крайняя", "Продолжение"])
    #expect(rev2.authors[turns2[0].id]?.externalID == keptExt)
}

@Test func packedMeetingWithoutWAVsExportsReadablePartsAndHandlesCorruptRemoteOrUpdatedImport() async throws {
    let sourceFixture = ReviewFixture()
    let targetFixture = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: sourceFixture.root)
        try? FileManager.default.removeItem(at: targetFixture.root)
    }

    let sourceStore = try await MeetingStore.open(in: sourceFixture.directory, deadlineClock: TestRecordingClock())
    let targetStore = try await MeetingStore.open(in: targetFixture.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await sourceStore.close()
            try? await targetStore.close()
        }
    }

    // Record a clean 3-second meeting with real waveform content so AAC verification passes.
    let recorder = try await sourceStore.createRecording()
    for sec in 0..<3 {
        let start = Int64(sec) * 1_000_000
        let mic = (0..<PCMClock.rate).map { i -> Int16 in
            let t = Double(sec * PCMClock.rate + i) / Double(PCMClock.rate)
            return Int16(sin(2.0 * .pi * 310.0 * t) * 7_500.0)
        }
        let remote = (0..<PCMClock.rate).map { i -> Int16 in
            let t = Double(sec * PCMClock.rate + i) / Double(PCMClock.rate)
            return Int16(sin(2.0 * .pi * 490.0 * t) * 9_000.0)
        }
        try await recorder.requireAccepted(mic, channel: .mic, startUS: start)
        try await recorder.requireCheckpoint(.mic, atLeast: start + 1_000_000)
        try await recorder.requireAccepted(remote, channel: .remote, startUS: start)
        try await recorder.requireCheckpoint(.remote, atLeast: start + 1_000_000)
    }
    _ = try await recorder.waitForClose(endUS: 3_000_000)
    let key = try await sourceStore.analysisRun(for: recorder.id).key
    let queue = ProcessingQueue(store: sourceStore, transcribe: { track, _ in
        let spans = track.channel == .mic ? [Span(0, 1_000_000)!] : [Span(1_000_000, 2_500_000)!]
        return (spans.map { TimedWord(text: "Фраза", span: $0) }, 1024)
    }, diarize: { _, _, _ in [Activity(group: 1, span: Span(1_000_000, 2_500_000)!)] })
    try await queue.process(meeting: key.meetingID)

    // Pack both tracks and delete all WAV files on source.
    let packed = try await sourceStore.packMeeting(key.meetingID)
    let remotePacked = try #require(packed[.remote]?.audio)
    let micPacked = try #require(packed[.mic]?.audio)
    let recordingBefore = try await sourceStore.recording(key.meetingID)
    for part in recordingBefore.tracks.flatMap(\.parts) {
        try FileManager.default.removeItem(at: part.file)
    }

    // With WAVs gone and intact packed copies on disk, unreadableParts must be empty.
    let unreadableWithoutWAV = try await sourceStore.unreadableParts(for: key.meetingID)
    #expect(unreadableWithoutWAV.isEmpty)

    let snapshot = try await sourceStore.exportSyncRecording(key.meetingID, unreadableParts: unreadableWithoutWAV)
    #expect(snapshot.tables["packedAudio"] == nil)
    let firstImport = try await targetStore.importSyncRecording(snapshot)
    guard case .applied(let firstFP, _, _) = firstImport else {
        Issue.record("Expected .applied, got \(firstImport)")
        return
    }
    let imported = try await targetStore.recording(key.meetingID)
    #expect(imported.outcome == .saved)
    #expect(imported.tracks.allSatisfy { $0.parts.count == 3 && $0.audioGaps.isEmpty })

    // Re-importing an updated meeting on target when target already has a packedAudio row must not
    // fail with FK constraint and must preserve packedAudio when parts are unchanged.
    let registeredOnTarget = try await targetStore.registerRemotePackedAudio(
        key.meetingID, channel: .remote, sha256: remotePacked.sha256, frames: remotePacked.frames
    )
    try await sourceStore.assign(.new("Ольга"), to: .group(1), in: key, externalID: UUID().uuidString)
    let updatedSnapshot = try await sourceStore.exportSyncRecording(key.meetingID)
    let secondImport = try await targetStore.importSyncRecording(updatedSnapshot, lastAccepted: firstFP)
    guard case .applied = secondImport else {
        Issue.record("Expected .applied on speaker update, got \(secondImport)")
        return
    }
    #expect(try await targetStore.packedAudio(for: key.meetingID, channel: .remote) == registeredOnTarget)

    // When parts change in an incoming update, stale packedAudio for that channel is dropped cleanly.
    var partsChanged = updatedSnapshot
    partsChanged.tables["parts"] = (updatedSnapshot.tables["parts"] ?? []).filter {
        !($0["channel"] == .string("remote") && $0["number"] == .int(2))
    }
    let thirdImport = try await targetStore.importSyncRecording(partsChanged)
    guard case .applied = thirdImport else {
        Issue.record("Expected .applied on parts change, got \(thirdImport)")
        return
    }
    #expect(try await targetStore.packedAudio(for: key.meetingID, channel: .remote) == nil)

    // Corrupt 1 bit in source's remote m4a -> remote parts become unreadable, mic stays readable, DB untouched.
    var corruptBytes = try Data(contentsOf: remotePacked.file)
    corruptBytes[corruptBytes.count / 2] ^= 0x01
    try corruptBytes.write(to: remotePacked.file)
    let unreadableAfterCorrupt = try await sourceStore.unreadableParts(for: key.meetingID)
    #expect(unreadableAfterCorrupt == Set((0..<3).map { SyncUnreadablePart(channel: .remote, number: $0) }))

    // Mark source's mic packedAudio as undownloaded (.remote) -> mic parts are NOT marked damaged,
    // while the genuinely corrupted remote parts stay unreadable; DB & Quarantine stay untouched.
    _ = try await sourceStore.registerRemotePackedAudio(
        key.meetingID, channel: .mic, sha256: micPacked.sha256, frames: micPacked.frames
    )
    let unreadableWithRemoteMic = try await sourceStore.unreadableParts(for: key.meetingID)
    #expect(unreadableWithRemoteMic == unreadableAfterCorrupt)
    let afterSource = try await sourceStore.recording(key.meetingID)
    #expect(afterSource.outcome == .saved)
    #expect(afterSource.tracks.allSatisfy { $0.audioGaps.isEmpty })
    #expect(!FileManager.default.fileExists(atPath: sourceStore.disk.folder(key.meetingID).appending(path: "Quarantine").path))
}

@Test func ownOlderCopyPreservesPostExportAssignmentsWhileForeignUpdateApplies() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let key = try await fixtureA.record(storeA)
    try await fixtureA.queue(storeA).process(meeting: key.meetingID)
    let exportedV1 = try await storeA.exportSyncRecording(key.meetingID)

    // Mac A names a speaker locally AFTER export, then re-imports its own older snapshot with preserveOwnLocal.
    let localExt = UUID().uuidString
    try await storeA.assign(.new("Олег Местный"), to: .group(2), in: key, externalID: localExt)
    let ownResult = try await storeA.importSyncRecording(exportedV1, preserveOwnLocal: true)
    if case .unchanged = ownResult {} else { Issue.record("Expected .unchanged for own older copy, got \(ownResult)") }
    #expect(try await storeA.review(key).groupNames[2]?.externalID == localExt)

    // Meanwhile Mac B imports v1, assigns a newer speaker name, and exports v2;
    // importing that foreign v2 on Mac A without preserveOwnLocal applies Mac B's newer assignment.
    _ = try await storeB.importSyncRecording(exportedV1)
    let remoteExt = UUID().uuidString
    try await storeB.assign(.new("Нина Удалённая"), to: .group(2), in: key, externalID: remoteExt)
    let exportedV2 = try await storeB.exportSyncRecording(key.meetingID)
    let foreignResult = try await storeA.importSyncRecording(exportedV2, preserveOwnLocal: false)
    if case .applied = foreignResult {} else { Issue.record("Expected .applied for foreign update, got \(foreignResult)") }
    #expect(try await storeA.review(key).groupNames[2]?.externalID == remoteExt)
}

@Test func firstReverseImportMergesDifferentVoicesKeepsIncomingOnConflictAndRespectsRejections() async throws {
    let fixtureA = ReviewFixture()
    let fixtureB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureA.root)
        try? FileManager.default.removeItem(at: fixtureB.root)
    }
    let storeA = try await MeetingStore.open(in: fixtureA.directory, deadlineClock: TestRecordingClock())
    let storeB = try await MeetingStore.open(in: fixtureB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeA.close()
            try? await storeB.close()
        }
    }

    let sec: Int64 = 1_000_000
    let recorder = try await storeA.createRecording()
    for ch in [Channel.mic, .remote] {
        for s in 0..<10 {
            try await recorder.requireAccepted(Array(repeating: Int16(400), count: 24_000),
                                               channel: ch, startUS: Int64(s) * sec)
            try await recorder.requireCheckpoint(ch, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await recorder.waitForClose(endUS: 10 * sec)
    let queue = ProcessingQueue(
        store: storeA,
        transcribe: { track, _ in
            if track.channel == .mic {
                return ([TimedWord(text: "Начало", span: Span(0, 1 * sec)!),
                         TimedWord(text: "Понял", span: Span(4 * sec, 5 * sec)!)], 0)
            }
            return ([
                TimedWord(text: "Первая", span: Span(1 * sec, 3 * sec)!),
                TimedWord(text: "Вторая", span: Span(6 * sec, 8 * sec)!)
            ], 0)
        },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(1 * sec, 3 * sec)!),
             Activity(group: 2, span: Span(6 * sec, 8 * sec)!)]
        }
    )
    try await queue.process(meeting: recorder.id)
    let key = try await storeA.analysisRun(for: recorder.id).key

    let exportedV1 = try await storeA.exportSyncRecording(recorder.id)
    _ = try await storeB.importSyncRecording(exportedV1)

    // 1. Disjoint voices on the same run: Mac A names voice 1, Mac B names voice 2.
    let extAnna = UUID().uuidString
    let extBoris = UUID().uuidString
    try await storeA.assign(.new("Анна"), to: .group(1), in: key, externalID: extAnna)
    try await storeB.assign(.new("Борис"), to: .group(2), in: key, externalID: extBoris)
    let exportedV2 = try await storeB.exportSyncRecording(recorder.id)

    let mergedResult = try await storeA.importSyncRecording(
        exportedV2,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    guard case .applied(_, let hadLocal, _) = mergedResult else {
        Issue.record("Expected .applied, got \(mergedResult)")
        return
    }
    #expect(hadLocal)
    let reviewAfterMerge = try await storeA.review(key)
    #expect(reviewAfterMerge.groupNames[1]?.externalID == extAnna)
    #expect(reviewAfterMerge.groupNames[2]?.externalID == extBoris)

    // Retry of the same first reverse import (simulating crash before syncMeetings was saved)
    // leaves both names intact and writes zero rows.
    let changesBeforeRetry = try await storeA.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    let retryResult = try await storeA.importSyncRecording(
        exportedV2,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let changesAfterRetry = try await storeA.disk.db.writeWithoutTransaction { $0.totalChangesCount }
    guard case .unchanged(_, let retryHasLocal, _) = retryResult else {
        Issue.record("Expected .unchanged on retry, got \(retryResult)")
        return
    }
    #expect(retryHasLocal)
    #expect(changesAfterRetry == changesBeforeRetry)

    // 2. Same voice signed differently: incoming wins (existing behavior).
    let extViktor = UUID().uuidString
    try await storeB.assign(.new("Виктор"), to: .group(1), in: key, externalID: extViktor)
    let exportedV3Conflict = try await storeB.exportSyncRecording(recorder.id)
    let conflictResult = try await storeA.importSyncRecording(
        exportedV3Conflict,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    guard case .applied(_, let conflictHadLocal, _) = conflictResult else {
        Issue.record("Expected .applied on conflict, got \(conflictResult)")
        return
    }
    #expect(!conflictHadLocal)
    let reviewAfterConflict = try await storeA.review(key)
    #expect(reviewAfterConflict.groupNames[1]?.externalID == extViktor)
    #expect(reviewAfterConflict.groupNames[2]?.externalID == extBoris)

    // 3. Incoming explicit voiceRejection on voice 1 must NOT be resurrected by local assignment for that same person.
    let fixtureR1 = ReviewFixture()
    let fixtureR2 = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureR1.root)
        try? FileManager.default.removeItem(at: fixtureR2.root)
    }
    let storeR1 = try await MeetingStore.open(in: fixtureR1.directory, deadlineClock: TestRecordingClock())
    let storeR2 = try await MeetingStore.open(in: fixtureR2.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeR1.close()
            try? await storeR2.close()
        }
    }
    _ = try await storeR1.importSyncRecording(exportedV1)
    let autoExt = UUID().uuidString
    try await storeR1.disk.db.write { db in
        try db.execute(sql: "INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 1, ?)",
                       arguments: [key.runID.uuidString, autoExt])
    }
    let snapWithVoiceName = try await storeR1.exportSyncRecording(recorder.id)
    _ = try await storeR2.importSyncRecording(snapWithVoiceName)
    // Mac A confirms auto-matched person on voice 1; Mac B rejects that person on voice 1 and names voice 2.
    try await storeR1.assign(.new("АвтоИмя"), to: .group(1), in: key, externalID: autoExt)
    try await storeR2.rejectVoiceName(autoExt, for: 1, in: key)
    try await storeR2.assign(.new("Борис"), to: .group(2), in: key, externalID: extBoris)
    let rejectedSnap = try await storeR2.exportSyncRecording(recorder.id)
    _ = try await storeR1.importSyncRecording(
        rejectedSnap,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewAfterReject = try await storeR1.review(key)
    #expect(reviewAfterReject.groupNames[1] == nil)
    #expect(reviewAfterReject.voiceNames[1] == nil)
    #expect(reviewAfterReject.groupNames[2]?.externalID == extBoris)

    // 4. Different run does NOT merge local assignments under preserveLocalSpeakerSuperset.
    let fixtureDiffA = ReviewFixture()
    let fixtureDiffB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureDiffA.root)
        try? FileManager.default.removeItem(at: fixtureDiffB.root)
    }
    let storeDiffA = try await MeetingStore.open(in: fixtureDiffA.directory, deadlineClock: TestRecordingClock())
    let storeDiffB = try await MeetingStore.open(in: fixtureDiffB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeDiffA.close()
            try? await storeDiffB.close()
        }
    }
    _ = try await storeDiffA.importSyncRecording(exportedV1)
    _ = try await storeDiffB.importSyncRecording(exportedV1)
    try await storeDiffA.assign(.new("Анна"), to: .group(1), in: key, externalID: extAnna)
    var newRunSnap = exportedV1
    let newRunID = UUID().uuidString
    newRunSnap.tables["runs"]?[0]["id"] = .string(newRunID)
    for table in ["words", "activity", "echoParts", "turns", "voiceGroups", "voiceNames", "clippedWords", "recordingJoins", "assignments", "voiceRejections"] {
        if var rows = newRunSnap.tables[table] {
            for i in rows.indices { rows[i]["run"] = .string(newRunID) }
            newRunSnap.tables[table] = rows
        }
    }
    _ = try await storeDiffB.importSyncRecording(newRunSnap)
    let newRunKey = ReviewKey(meetingID: recorder.id, runID: UUID(uuidString: newRunID)!)
    try await storeDiffB.assign(.new("Борис"), to: .group(2), in: newRunKey, externalID: extBoris)
    let exportedNewRun = try await storeDiffB.exportSyncRecording(recorder.id)
    _ = try await storeDiffA.importSyncRecording(
        exportedNewRun,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewAfterNewRun = try await storeDiffA.review(newRunKey)
    #expect(reviewAfterNewRun.groupNames[1] == nil)
    #expect(reviewAfterNewRun.groupNames[2]?.externalID == extBoris)

    // 5. Disjoint line override (voice 1 turn on A + voice 2 group on B) merges cleanly,
    // while local line override on voice 1 does NOT clobber incoming group assignment on voice 1.
    let fixtureLineA = ReviewFixture()
    let fixtureLineB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureLineA.root)
        try? FileManager.default.removeItem(at: fixtureLineB.root)
    }
    let storeLineA = try await MeetingStore.open(in: fixtureLineA.directory, deadlineClock: TestRecordingClock())
    let storeLineB = try await MeetingStore.open(in: fixtureLineB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeLineA.close()
            try? await storeLineB.close()
        }
    }
    _ = try await storeLineA.importSyncRecording(exportedV1)
    _ = try await storeLineB.importSyncRecording(exportedV1)
    let lineTurns = try await storeLineA.review(key).meeting.turns.filter { $0.channel == .remote }
    #expect(lineTurns.count == 2)
    try await storeLineA.assign(.new("Анна Строка"), to: .turn(lineTurns[0].id), in: key, externalID: extAnna)
    try await storeLineB.assign(.new("Борис Группа"), to: .group(2), in: key, externalID: extBoris)
    let snapLineDisjoint = try await storeLineB.exportSyncRecording(recorder.id)
    _ = try await storeLineA.importSyncRecording(
        snapLineDisjoint,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewLineDisjoint = try await storeLineA.review(key)
    #expect(reviewLineDisjoint.authors[lineTurns[0].id]?.externalID == extAnna)
    #expect(reviewLineDisjoint.groupNames[2]?.externalID == extBoris)

    // Now Mac B assigns group 1 -> incoming group 1 replaces local line override on voice 1.
    try await storeLineB.assign(.new("Виктор Группа1"), to: .group(1), in: key, externalID: extViktor)
    let snapLineConflict = try await storeLineB.exportSyncRecording(recorder.id)
    _ = try await storeLineA.importSyncRecording(
        snapLineConflict,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewLineConflict = try await storeLineA.review(key)
    #expect(reviewLineConflict.authors[lineTurns[0].id] == nil)
    #expect(reviewLineConflict.groupNames[1]?.externalID == extViktor)
    #expect(reviewLineConflict.groupNames[2]?.externalID == extBoris)

    // 6. Person forgotten on Mac B (removed from voiceNames) is NOT resurrected on Mac A.
    let fixtureForgetA = ReviewFixture()
    let fixtureForgetB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureForgetA.root)
        try? FileManager.default.removeItem(at: fixtureForgetB.root)
    }
    let storeForgetA = try await MeetingStore.open(in: fixtureForgetA.directory, deadlineClock: TestRecordingClock())
    let storeForgetB = try await MeetingStore.open(in: fixtureForgetB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeForgetA.close()
            try? await storeForgetB.close()
        }
    }
    _ = try await storeForgetA.importSyncRecording(snapWithVoiceName)
    _ = try await storeForgetB.importSyncRecording(snapWithVoiceName)
    try await storeForgetA.assign(.new("АвтоИмя"), to: .group(1), in: key, externalID: autoExt)
    _ = try await storeForgetB.forget(externalID: autoExt)
    try await storeForgetB.assign(.new("Борис"), to: .group(2), in: key, externalID: extBoris)
    let snapAfterForget = try await storeForgetB.exportSyncRecording(recorder.id)
    _ = try await storeForgetA.importSyncRecording(
        snapAfterForget,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewAfterForget = try await storeForgetA.review(key)
    #expect(reviewAfterForget.groupNames[1] == nil)
    #expect(reviewAfterForget.voiceNames[1] == nil)
    #expect(reviewAfterForget.groupNames[2]?.externalID == extBoris)

    // 7. Review Finding 1 (P1): Manually assigned name BEFORE export, then forgotten on Mac B
    // (without voiceNames) is NOT resurrected when exportedBaseline is supplied.
    let fixtureManA = ReviewFixture()
    let fixtureManB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureManA.root)
        try? FileManager.default.removeItem(at: fixtureManB.root)
    }
    let storeManA = try await MeetingStore.open(in: fixtureManA.directory, deadlineClock: TestRecordingClock())
    let storeManB = try await MeetingStore.open(in: fixtureManB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeManA.close()
            try? await storeManB.close()
        }
    }
    _ = try await storeManA.importSyncRecording(exportedV1)
    try await storeManA.assign(.new("Удалённый"), to: .group(1), in: key, externalID: extAnna)
    let exportedWithManual = try await storeManA.exportSyncRecording(recorder.id)
    let exportedBaseline = try await storeManA.recordingFingerprints(for: exportedWithManual)
    _ = try await storeManB.importSyncRecording(exportedWithManual)
    _ = try await storeManB.forget(externalID: extAnna)
    try await storeManB.assign(.new("Борис"), to: .group(2), in: key, externalID: extBoris)
    let snapManB = try await storeManB.exportSyncRecording(recorder.id)
    _ = try await storeManA.importSyncRecording(
        snapManB,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true,
        exportedBaseline: exportedBaseline
    )
    let reviewManAfter = try await storeManA.review(key)
    #expect(reviewManAfter.groupNames[1] == nil)
    #expect(reviewManAfter.groupNames[2]?.externalID == extBoris)

    // 8. Review Finding 2 (P2): Incoming line override ("Only this line") on voice 1 prevents merging
    // local group assignment for the SAME voice 1 (second turn of voice 1 stays unnamed).
    let fixtureSameA = ReviewFixture()
    let fixtureSameB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureSameA.root)
        try? FileManager.default.removeItem(at: fixtureSameB.root)
    }
    let storeSameA = try await MeetingStore.open(in: fixtureSameA.directory, deadlineClock: TestRecordingClock())
    let storeSameB = try await MeetingStore.open(in: fixtureSameB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeSameA.close()
            try? await storeSameB.close()
        }
    }
    let recSame = try await storeSameA.createRecording()
    for ch in [Channel.mic, .remote] {
        for s in 0..<10 {
            try await recSame.requireAccepted(Array(repeating: Int16(400), count: 24_000),
                                              channel: ch, startUS: Int64(s) * sec)
            try await recSame.requireCheckpoint(ch, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await recSame.waitForClose(endUS: 10 * sec)
    let qSame = ProcessingQueue(
        store: storeSameA,
        transcribe: { track, _ in
            if track.channel == .mic {
                return ([TimedWord(text: "Пауза", span: Span(4 * sec, 5 * sec)!)], 0)
            }
            return ([
                TimedWord(text: "Первая", span: Span(1 * sec, 3 * sec)!),
                TimedWord(text: "Вторая", span: Span(6 * sec, 8 * sec)!)
            ], 0)
        },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(1 * sec, 3 * sec)!),
             Activity(group: 1, span: Span(6 * sec, 8 * sec)!)]
        }
    )
    try await qSame.process(meeting: recSame.id)
    let keySame = try await storeSameA.analysisRun(for: recSame.id).key
    let snapSameV1 = try await storeSameA.exportSyncRecording(recSame.id)
    _ = try await storeSameB.importSyncRecording(snapSameV1)
    let sameTurns = try await storeSameB.review(keySame).meeting.turns.filter { $0.channel == .remote }
    #expect(sameTurns.count == 2)
    try await storeSameA.assign(.new("Анна Группа1"), to: .group(1), in: keySame, externalID: extAnna)
    try await storeSameB.assign(.new("Борис Строка1"), to: .turn(sameTurns[0].id), in: keySame, externalID: extBoris)
    let snapSameV2 = try await storeSameB.exportSyncRecording(recSame.id)
    _ = try await storeSameA.importSyncRecording(
        snapSameV2,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    let reviewSameAfter = try await storeSameA.review(keySame)
    #expect(reviewSameAfter.groupNames[1] == nil)
    #expect(reviewSameAfter.authors[sameTurns[0].id]?.externalID == extBoris)
    #expect(reviewSameAfter.authors[sameTurns[1].id] == nil)

    // 9. Review Finding 3 (P2): Chronological undo order and group history are preserved across merge.
    let fixtureUndoA = ReviewFixture()
    let fixtureUndoB = ReviewFixture()
    defer {
        try? FileManager.default.removeItem(at: fixtureUndoA.root)
        try? FileManager.default.removeItem(at: fixtureUndoB.root)
    }
    let storeUndoA = try await MeetingStore.open(in: fixtureUndoA.directory, deadlineClock: TestRecordingClock())
    let storeUndoB = try await MeetingStore.open(in: fixtureUndoB.directory, deadlineClock: TestRecordingClock())
    defer {
        Task {
            try? await storeUndoA.close()
            try? await storeUndoB.close()
        }
    }
    let recUndo = try await storeUndoA.createRecording()
    for ch in [Channel.mic, .remote] {
        for s in 0..<12 {
            try await recUndo.requireAccepted(Array(repeating: Int16(400), count: 24_000),
                                              channel: ch, startUS: Int64(s) * sec)
            try await recUndo.requireCheckpoint(ch, atLeast: Int64(s + 1) * sec)
        }
    }
    _ = try await recUndo.waitForClose(endUS: 12 * sec)
    let qUndo = ProcessingQueue(
        store: storeUndoA,
        transcribe: { track, _ in
            if track.channel == .mic { return ([], 0) }
            return ([
                TimedWord(text: "Раз", span: Span(1 * sec, 2 * sec)!),
                TimedWord(text: "Два", span: Span(4 * sec, 5 * sec)!),
                TimedWord(text: "Три", span: Span(8 * sec, 9 * sec)!)
            ], 0)
        },
        diarize: { _, _, _ in
            [Activity(group: 1, span: Span(1 * sec, 2 * sec)!),
             Activity(group: 2, span: Span(4 * sec, 5 * sec)!),
             Activity(group: 3, span: Span(8 * sec, 9 * sec)!)]
        }
    )
    try await qUndo.process(meeting: recUndo.id)
    let keyUndo = try await storeUndoA.analysisRun(for: recUndo.id).key
    let snapUndoV1 = try await storeUndoA.exportSyncRecording(recUndo.id)
    _ = try await storeUndoB.importSyncRecording(snapUndoV1)
    let extFirst = UUID().uuidString
    // Mac A signs voice 2 first, then voice 1 (old), then voice 1 (final); Mac B signs voice 3.
    try await storeUndoA.assign(.new("Второй"), to: .group(2), in: keyUndo, externalID: extBoris)
    try await storeUndoA.assign(.new("ПервыйСтарый"), to: .group(1), in: keyUndo, externalID: extFirst)
    try await storeUndoA.assign(.new("ПервыйНовый"), to: .group(1), in: keyUndo, externalID: extAnna)
    try await storeUndoB.assign(.new("Третий"), to: .group(3), in: keyUndo, externalID: extViktor)
    let snapUndoV2 = try await storeUndoB.exportSyncRecording(recUndo.id)
    _ = try await storeUndoA.importSyncRecording(
        snapUndoV2,
        lastAccepted: nil,
        preserveOwnLocal: false,
        preserveLocalSpeakerSuperset: true
    )
    try await storeUndoA.undoAssignment(in: keyUndo)
    let afterUndo1 = try await storeUndoA.review(keyUndo)
    #expect(afterUndo1.groupNames[1]?.externalID == extFirst)
    #expect(afterUndo1.groupNames[2]?.externalID == extBoris)
    #expect(afterUndo1.groupNames[3]?.externalID == extViktor)
    try await storeUndoA.undoAssignment(in: keyUndo)
    let afterUndo2 = try await storeUndoA.review(keyUndo)
    #expect(afterUndo2.groupNames[1] == nil)
    #expect(afterUndo2.groupNames[2]?.externalID == extBoris)
    #expect(afterUndo2.groupNames[3]?.externalID == extViktor)
}

@Test func deletedRecordingLeavesZeroTextInEngineDatabaseTablesAndRawBytes() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "since-delete-bytes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await MeetingStore.open(in: EngineDirectory(root: dir), deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    let recorder = try await store.createRecording()
    for sec in 0..<2 {
        let start = Int64(sec) * 1_000_000
        let samples = [Int16](repeating: 500, count: PCMClock.rate)
        try await recorder.requireAccepted(samples, channel: .mic, startUS: start)
        try await recorder.requireCheckpoint(.mic, atLeast: start + 1_000_000)
        try await recorder.requireAccepted(samples, channel: .remote, startUS: start)
        try await recorder.requireCheckpoint(.remote, atLeast: start + 1_000_000)
    }
    _ = try await recorder.waitForClose(endUS: 2_000_000)

    let queue = ProcessingQueue(store: store, transcribe: { track, _ in
        if track.channel == .mic {
            return ([TimedWord(text: "EngineSecretMicToken", span: Span(0, 1_000_000)!)], 128)
        }
        return ([TimedWord(text: "EngineSecretRemoteToken", span: Span(1_000_000, 1_900_000)!)], 128)
    }, diarize: { _, _, _ in [Activity(group: 1, span: Span(1_000_000, 1_900_000)!)] })
    try await queue.process(meeting: recorder.id)
    let key = try await store.analysisRun(for: recorder.id).key
    try await store.assign(.new("EngineSecretSpeakerName"), to: .group(1), in: key, externalID: UUID().uuidString)

    try await store.deleteMeeting(recorder.id)

    let secrets = ["EngineSecretMicToken", "EngineSecretRemoteToken", "EngineSecretSpeakerName"]
    let tableHits: [String] = try await store.disk.db.read { db in
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        var hits: [String] = []
        for table in tables {
            for row in try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"") {
                for (col, val) in row {
                    switch val.storage {
                    case .string(let s):
                        for needle in secrets where s.lowercased().contains(needle.lowercased()) {
                            hits.append("\(table).\(col):\(needle)")
                        }
                    case .blob(let data):
                        for needle in secrets where data.range(of: Data(needle.utf8)) != nil || data.range(of: Data(needle.lowercased().utf8)) != nil {
                            hits.append("\(table).\(col):blob:\(needle)")
                        }
                    default:
                        break
                    }
                }
            }
        }
        return hits
    }
    #expect(tableHits.isEmpty)

    let dbFile = store.disk.root.appending(path: "recordings.sqlite")
    for path in [dbFile.path, dbFile.path + "-wal"] where FileManager.default.fileExists(atPath: path) {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        for needle in secrets {
            #expect(data.range(of: Data(needle.utf8)) == nil)
            #expect(data.range(of: Data(needle.lowercased().utf8)) == nil)
        }
    }
}

@Test func batchedSyncSnapshotsMatchSingleQueriesAndSweepPreservesPackedOnlyArchive() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sync-batch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = try await MeetingStore.open(in: EngineDirectory(root: dir), deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }

    func makeProcessedMeeting() async throws -> UUID {
        let recorder = try await store.createRecording()
        let samples = (0..<PCMClock.rate).map { i in
            Int16(max(-32_767, min(32_767, Int((sin(2.0 * .pi * 440.0 * Double(i) / Double(PCMClock.rate)) * 8_000).rounded()))))
        }
        try await recorder.requireAccepted(samples, channel: .mic, startUS: 0)
        try await recorder.requireCheckpoint(.mic, atLeast: 1_000_000)
        try await recorder.requireAccepted(samples, channel: .remote, startUS: 0)
        try await recorder.requireCheckpoint(.remote, atLeast: 1_000_000)
        _ = try await recorder.waitForClose(endUS: 1_000_000)
        let queue = ProcessingQueue(store: store, transcribe: { track, _ in
            ([TimedWord(text: track.channel == .mic ? "hello" : "world", span: Span(0, 500_000)!)], 0)
        }, diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 500_000)!)] })
        try await queue.process(meeting: recorder.id)
        _ = try await store.packMeeting(recorder.id)
        return recorder.id
    }

    let idWithWAV = try await makeProcessedMeeting()
    let idPackedOnly = try await makeProcessedMeeting()
    for ch in [Channel.mic, .remote] {
        try FileManager.default.removeItem(at: store.storageRoot.appending(path: "Meetings/\(idPackedOnly.uuidString)/\(ch.rawValue)"))
    }

    for id in [idWithWAV, idPackedOnly] {
        let snap = try await store.recordingReadySnapshot(for: id, includeAudioSnapshot: true)
        #expect(snap.partsSignature == (try await store.partsSignature(for: id)))
        #expect(snap.recordingStateSignature == (try await store.recordingStateSignature(for: id)))
        #expect(snap.audio?.tracks[.mic]?.expectedFrames == (try await store.trackFrameCount(for: id, channel: .mic)))
        #expect(snap.audio?.tracks[.remote]?.expectedFrames == (try await store.trackFrameCount(for: id, channel: .remote)))
        #expect(snap.audio?.tracks[.mic]?.packed?.sha256 == (try await store.packedAudio(for: id, channel: .mic))?.sha256)
    }

    let packedMap = try await store.packedAudioMap(for: [idWithWAV, idPackedOnly])
    #expect(packedMap[idWithWAV]?.count == 2)
    #expect(packedMap[idPackedOnly]?.count == 2)

    let wavChannels = try await store.localPartChannels(for: [idWithWAV, idPackedOnly])
    #expect(wavChannels[idWithWAV] == Set([.mic, .remote]))
    #expect(wavChannels[idPackedOnly] == nil)

    // Write a stale tmp file next to idPackedOnly's valid m4a and verify sweep cleans tmp,
    // preserves idPackedOnly's m4a (no WAVs), and evicts idWithWAV's m4a (WAVs present).
    let staleTmp = store.storageRoot.appending(path: "Meetings/\(idPackedOnly.uuidString)/.mic-\(UUID().uuidString).tmp.m4a")
    try Data("stale".utf8).write(to: staleTmp)
    try await store.sweepStaleArchivePackedAudio(for: [idWithWAV, idPackedOnly], includeDirectoryScan: true)

    #expect((try await store.packedAudio(for: idWithWAV, channel: .mic))?.state == .remote)
    #expect(!FileManager.default.fileExists(atPath: store.storageRoot.appending(path: "Meetings/\(idWithWAV.uuidString)/mic.m4a").path))
    #expect((try await store.packedAudio(for: idPackedOnly, channel: .mic))?.state == .ready)
    #expect(FileManager.default.fileExists(atPath: store.storageRoot.appending(path: "Meetings/\(idPackedOnly.uuidString)/mic.m4a").path))
    #expect(!FileManager.default.fileExists(atPath: staleTmp.path))
}

@Test func legacyV24AssignmentsProjectionMatchesRealV24DatabaseAndDetectsRealEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "v24-projection-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let meetingID = UUID()
    let runID = UUID()
    let noraID = UUID().uuidString
    let omarID = UUID().uuidString
    let dbPath = root.appending(path: "recordings.sqlite").path

    // Create a genuine schema v24 recordings.sqlite (before v25 editedAt/writer and v26 meetingTimeline).
    let realV24AssignmentsSHA: String
    do {
        let v24DB = try DatabaseQueue(path: dbPath)
        realV24AssignmentsSHA = try await v24DB.write { db in
            let steps: [String] = [
                MeetingDatabase.recordingSchema,
                MeetingDatabase.analysisSchema,
                """
                ALTER TABLE gaps ADD COLUMN kind TEXT NOT NULL DEFAULT 'loss'
                    CHECK(kind IN ('loss','macAccessDenied','macNoData','stopEdge'));
                """,
                MeetingDatabase.reviewSchema,
                """
                CREATE TABLE gaps_v5(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
                  kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge')),
                  PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
                  FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
                INSERT INTO gaps_v5(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
                DROP TABLE gaps;
                ALTER TABLE gaps_v5 RENAME TO gaps;
                """,
                """
                CREATE TABLE gaps_v6(meeting TEXT NOT NULL, channel TEXT NOT NULL, startUS INTEGER NOT NULL, endUS INTEGER NOT NULL,
                  kind TEXT NOT NULL DEFAULT 'loss' CHECK(kind IN ('loss','macAccessDenied','macNoData','startEdge','stopEdge','sleep','wakeEdge')),
                  reason TEXT CHECK(reason IN ('overflow','diskDelay','databaseBusy','noPackets','unreadable')),
                  unreadablePart INTEGER,
                  PRIMARY KEY(meeting,channel,startUS), CHECK(endUS > startUS),
                  FOREIGN KEY(meeting,channel) REFERENCES tracks(meeting,channel));
                INSERT INTO gaps_v6(meeting,channel,startUS,endUS,kind) SELECT meeting,channel,startUS,endUS,kind FROM gaps;
                DROP TABLE gaps;
                ALTER TABLE gaps_v6 RENAME TO gaps;
                CREATE INDEX unreadable_parts ON gaps(meeting,channel,unreadablePart) WHERE unreadablePart IS NOT NULL;
                """,
                MeetingDatabase.versionedRunsSchema,
                """
                ALTER TABLE assignments ADD COLUMN transferred INTEGER NOT NULL DEFAULT 0 CHECK(transferred IN (0,1));
                ALTER TABLE runs ADD COLUMN untransferred INTEGER NOT NULL DEFAULT 0 CHECK(untransferred >= 0);
                """,
                """
                ALTER TABLE turns ADD COLUMN guessed INTEGER
                    CHECK(guessed IS NULL OR (channel='remote' AND guessed IN (0,1)));
                """,
                """
                ALTER TABLE runs ADD COLUMN echo TEXT;
                ALTER TABLE runs ADD COLUMN rawMicSaved INTEGER NOT NULL DEFAULT 0 CHECK(rawMicSaved IN (0,1));
                """,
                MeetingDatabase.referenceSchema,
                """
                CREATE TABLE meetingDevices(
                  meeting TEXT NOT NULL REFERENCES meetings(id), role TEXT NOT NULL CHECK(role IN ('microphone','output')),
                  startUS INTEGER NOT NULL CHECK(startUS >= 0 AND (role='output' OR startUS=0)),
                  name TEXT NOT NULL, connection TEXT NOT NULL CHECK(connection IN ('builtIn','usb','bluetooth','monitor','other')),
                  latencyUS INTEGER NOT NULL CHECK(latencyUS >= 0));
                CREATE INDEX meetingDeviceTimeline ON meetingDevices(meeting,role,startUS);
                CREATE UNIQUE INDEX meetingMicrophone ON meetingDevices(meeting) WHERE role='microphone';
                """,
                "ALTER TABLE assignments ADD COLUMN lastWord INTEGER",
                """
                CREATE TABLE echoParts(
                  run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
                  startUS INTEGER NOT NULL CHECK(startUS >= 0),
                  leadUS INTEGER NOT NULL CHECK(leadUS BETWEEN -1000000 AND 1000000),
                  measured INTEGER NOT NULL CHECK(measured IN (0,1)),
                  PRIMARY KEY(run,startUS));
                """,
                """
                ALTER TABLE people ADD COLUMN externalID TEXT;
                ALTER TABLE people ADD COLUMN linkedAtAssignment INTEGER;
                ALTER TABLE assignments ADD COLUMN selectedWords BLOB;
                CREATE INDEX assignmentPerson ON assignments(person);
                """,
                """
                CREATE TABLE deletedMeetings(id TEXT PRIMARY KEY NOT NULL,
                  pending INTEGER NOT NULL DEFAULT 1 CHECK(pending IN (0,1)));
                """,
                """
                CREATE TABLE recordingJoins(
                  part TEXT PRIMARY KEY NOT NULL,
                  run TEXT NOT NULL UNIQUE REFERENCES runs(id) ON DELETE CASCADE,
                  offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
                """,
                """
                CREATE TABLE splitJournal(
                  id TEXT PRIMARY KEY NOT NULL, source TEXT NOT NULL, target TEXT NOT NULL,
                  cutUS INTEGER NOT NULL, outcome TEXT NOT NULL, files BLOB NOT NULL, people BLOB, unreadable BLOB,
                  state TEXT NOT NULL CHECK(state IN ('prepared','pending-app','done')));
                """,
                MeetingDatabase.cutSchema,
                MeetingDatabase.voiceMemorySchema,
                MeetingDatabase.voiceNamesSchema,
                MeetingDatabase.voiceRejectionsSchema,
                """
                CREATE TABLE recordingJoins_v23(
                  part TEXT PRIMARY KEY NOT NULL,
                  run TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
                  offsetUS INTEGER NOT NULL CHECK(offsetUS >= 0));
                INSERT INTO recordingJoins_v23(part, run, offsetUS) SELECT part, run, offsetUS FROM recordingJoins;
                DROP TABLE recordingJoins;
                ALTER TABLE recordingJoins_v23 RENAME TO recordingJoins;
                CREATE INDEX recordingJoinsRun ON recordingJoins(run);
                """,
                MeetingDatabase.packedAudioSchema
            ]
            for (idx, sql) in steps.enumerated() {
                if idx == 11, try !db.tableExists("syntheticVoiceMeetings") {
                    try db.execute(sql: MeetingDatabase.syntheticMeetingSchema)
                }
                try db.execute(sql: sql)
            }
            try db.execute(sql: "PRAGMA user_version = 24")

            try db.execute(sql: """
                INSERT INTO meetings(id, outcome) VALUES (?, 'saved');
                INSERT INTO tracks(meeting, channel, closed, finished) VALUES (?, 'remote', 1, 1);
                INSERT INTO runs(id, meeting, publication, status, nextStep, stoppedAt) VALUES (?, ?, 1, 'complete', 5, 1798538406);
                INSERT INTO voiceGroups(run, speaker) VALUES (?, 1), (?, 2);
                INSERT INTO people(id, meeting, name, externalID, linkedAtAssignment) VALUES ('p1', ?, 'Nora Lin', ?, 1);
                INSERT INTO assignments(id, run, voice, turn, person, transferred) VALUES (1, ?, 1, NULL, 'p1', 0);
                INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?);
                INSERT INTO voiceRejections(id, run, voice, externalID, transferred) VALUES (2, ?, 2, ?, 0);
                """, arguments: [
                    meetingID.uuidString,
                    meetingID.uuidString,
                    runID.uuidString, meetingID.uuidString,
                    runID.uuidString, runID.uuidString,
                    meetingID.uuidString, noraID,
                    runID.uuidString,
                    runID.uuidString, omarID,
                    runID.uuidString, omarID
                ])

            #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 24)
            #expect(!Set(try db.columns(in: "assignments").map(\.name)).contains("editedAt"))
            #expect(!Set(try db.columns(in: "voiceRejections").map(\.name)).contains("writer"))

            func readTable(_ table: String, orderBy: String) throws -> [SyncRow] {
                let cols = try db.columns(in: table).map(\.name)
                return try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(orderBy)").map { row in
                    var out: SyncRow = [:]
                    for col in cols { out[col] = SyncValue(row[col]) }
                    return out
                }
            }
            let payload: [String: [SyncRow]] = [
                "people": try readTable("people", orderBy: "id ASC"),
                "assignments": try readTable("assignments", orderBy: "id ASC"),
                "voiceRejections": try readTable("voiceRejections", orderBy: "id ASC")
            ]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(payload)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        try v24DB.close()
    }

    // Upgrade via MeetingStore.open (v24 -> v25 -> v26).
    let store = try await MeetingStore.open(in: EngineDirectory(root: root), deadlineClock: TestRecordingClock())
    defer { Task { try? await store.close() } }
    #expect(try await store.disk.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") } == 26)

    let snapshot = try await store.exportSyncRecording(meetingID)
    let fp = try await store.recordingFingerprints(for: snapshot)
    #expect(fp.assignmentsSHA256 != realV24AssignmentsSHA)
    #expect(fp.legacyAssignmentsSHA256 == realV24AssignmentsSHA)

    // Real local edit changes both the modern and legacy assignments digests.
    try await store.assign(.new("Elena Reed"), to: .group(2), in: ReviewKey(meetingID: meetingID, runID: runID),
                           externalID: UUID().uuidString, editedAt: 500, writer: "mac-b")
    let editedSnap = try await store.exportSyncRecording(meetingID)
    let editedFP = try await store.recordingFingerprints(for: editedSnap)
    #expect(editedFP.assignmentsSHA256 != realV24AssignmentsSHA)
    #expect(editedFP.legacyAssignmentsSHA256 != realV24AssignmentsSHA)
}
