import CryptoKit
import Foundation
import GRDB
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

@MainActor final class SyncMeetingTransferTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "sync-transfer-\(UUID().uuidString)")
    private let sec: Int64 = 1_000_000

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private struct FolderRig {
        let root: URL
        let db: AppDatabase
        let store: MeetingStore
        let transfer: SyncMeetingTransfer

        func close() async throws {
            try await store.close()
        }
    }

    private func makeFolder(_ name: String) async throws -> FolderRig {
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "since.sqlite"))
        let store = try await MeetingStore.open(in: EngineDirectory(root: dir.appending(path: "Recordings")))
        return FolderRig(root: dir, db: db, store: store, transfer: SyncMeetingTransfer(database: db, store: store))
    }

    private func recordAndProcess(in rig: FolderRig,
                                  recordingID: UUID = UUID(),
                                  calendarMeeting: CalendarMeeting? = nil,
                                  startedAt: Date = Date(timeIntervalSince1970: 1_798_538_400),
                                  callApp: String? = "Zoom",
                                  lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)]) async throws -> (recordingID: UUID, noteID: UUID, key: ReviewKey) {
        let durationSec = (lines.map(\.endSec).max() ?? 10) + 2
        let durationUS = durationSec * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let samples = [Int16](repeating: 400, count: totalFrames)
        let writer = try await rig.store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(samples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let micWords = lines.filter { $0.voice == nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let remoteWords = lines.filter { $0.voice != nil }.map {
            TimedWord(text: $0.text, span: Span($0.startSec * sec, $0.endSec * sec)!)
        }
        let activities = lines.compactMap { line -> Activity? in
            guard let voice = line.voice else { return nil }
            return Activity(group: voice, span: Span(line.startSec * sec, line.endSec * sec)!)
        }
        let queue = ProcessingQueue(
            store: rig.store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await rig.store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(recordingID, for: calendarMeeting, at: startedAt, callApp: callApp)
        try await rig.db.attachRecording(recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: Int(durationSec), text: transcript)
        return (recordingID, RecordingNote.id(recordingID), run.key)
    }

    private func refreshTranscript(in rig: FolderRig, recordingID: UUID) async throws {
        let run = try await rig.store.analysisRun(for: recordingID)
        let review = try await rig.store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let transcript = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        let seconds = Int(try await rig.store.recording(recordingID).durationUS / sec)
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: seconds, text: transcript)
    }

    private func makeCalendarMeeting(externalID: String = "cal-sync-001",
                                     title: String = "Product Architecture Review",
                                     start: Date = Date(timeIntervalSince1970: 1_798_538_400),
                                     participants: [CalendarParticipant] = [
                                         CalendarParticipant(email: "elena@example.test", name: "Elena Orlova", declined: false, organizer: true),
                                         CalendarParticipant(email: "viktor@example.test", name: "Viktor Petrov", declined: false, organizer: false)
                                     ]) -> CalendarMeeting {
        let event = CalendarEvent(
            calendarItemExternalID: externalID,
            occurrenceStart: start,
            calendarID: "cal-work",
            calendarTitle: "Work",
            title: title,
            start: start,
            end: start.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: participants.map(\.name),
            participants: participants,
            ownerEmails: ["owner@example.test"]
        )
        return CalendarMeeting(event: event)
    }

    // MARK: - AC1: Full meeting transfer between two folders (words, names, participants, time, summary)

    func testAC1FullMeetingTransfersBetweenTwoDataFolders() async throws {
        let folderA = try await makeFolder("folder-a")
        let folderB = try await makeFolder("folder-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let calendarMeeting = makeCalendarMeeting()
        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: calendarMeeting,
            lines: [
                (nil, 0, 3, "Доброе утро всем"),
                (1, 4, 8, "Давайте обсудим релиз"),
                (nil, 9, 11, "Да, конечно"),
                (1, 15, 19, "Уточнение от гостя")
            ]
        )

        // Assign calendar attendee to voice 1 and a separate speaker without email to the second remote turn.
        let elena = try XCTUnwrap(try folderA.db.person(email: "elena@example.test"))
        let guest = try folderA.db.createSpeaker(named: "Кирилл Гость")
        let initialReviewA = try await folderA.store.review(key)
        let secondRemoteTurn = try XCTUnwrap(initialReviewA.meeting.turns.filter { $0.channel == .remote }.last)
        try await folderA.store.assign(.new(elena.displayName), to: .group(1), in: key, externalID: elena.id.uuidString)
        try await folderA.store.assign(.new(guest.displayName), to: .turn(secondRemoteTurn.id), in: key, externalID: guest.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        // Manual title & summary.
        try folderA.db.rename(noteID, to: "Архитектура синхронизации")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "## Итоги\n- Утвердили формат 1")

        // Excluded data that must NOT transfer (U5): noteBodies, promises, spaces, voiceFingerprints.
        try await folderA.db.writer.write { db in
            try db.execute(sql: "INSERT INTO noteBodies(id, body, updatedAt) VALUES (?, 'Личные заметки', '2026-12-29T10:00:00Z')",
                           arguments: [noteID.uuidString])
            try db.execute(sql: """
                INSERT INTO promises(id, title, direction, cardID, createdAt, updatedAt)
                VALUES (?, 'Не передавать обещание', 'mine', ?, '2026-12-29T10:00:00Z', '2026-12-29T10:00:00Z')
                """, arguments: [UUID().uuidString, noteID.uuidString])
        }
        try await folderA.store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO voiceFingerprints(run, voice, modelVersion, inputHash, mixed, vector) VALUES (?, 1, 'v1', 'h', 0, ?)",
                           arguments: [key.runID.uuidString, Data([9, 8, 7, 6])])
        }

        // Export to a single file and import into folder B.
        let file = root.appending(path: "transfer.sncm")
        let exported = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a", revision: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(exported.metadata.contentSHA256.isEmpty)

        let result = try await folderB.transfer.importFromFile(at: file, accountHash: "acct-hash-1")
        XCTAssertEqual(result, .applied(noteID: noteID))

        // Verify note, manual title, time, transcript, summary, participants, search, and review match.
        let noteA = try XCTUnwrap(try folderA.db.note(noteID))
        let noteB = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertEqual(noteB.title, noteA.title)
        XCTAssertEqual(noteB.title, "Архитектура синхронизации")
        XCTAssertEqual(noteB.start, noteA.start)
        XCTAssertEqual(noteB.durationSeconds, noteA.durationSeconds)
        XCTAssertEqual(noteB.transcript, noteA.transcript)
        XCTAssertEqual(noteB.transcriptSHA256, noteA.transcriptSHA256)
        XCTAssertEqual(noteB.transcriptStatus, .ready)

        let summaryA = try XCTUnwrap(try folderA.db.summary(noteID))
        let summaryB = try XCTUnwrap(try folderB.db.summary(noteID))
        XCTAssertEqual(summaryB, summaryA)

        let participantsA = try folderA.db.meetingParticipants(forCard: noteID)
        let participantsB = try folderB.db.meetingParticipants(forCard: noteID)
        XCTAssertEqual(participantsB.map { "\($0.email)|\($0.name)|\($0.organizer)|\($0.declined)" },
                       participantsA.map { "\($0.email)|\($0.name)|\($0.organizer)|\($0.declined)" })

        // Verify words and speaker names in recordings.sqlite + RecordingTranscript match.
        let runB = try await folderB.store.analysisRun(for: recID)
        XCTAssertEqual(runB.status, .complete)
        XCTAssertNil(runB.step)
        let reviewA = try await folderA.store.review(key)
        let reviewB = try await folderB.store.review(runB.key)
        let namesA = try await folderA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let namesB = try await folderB.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let transcriptA = try await RecordingTranscript(review: reviewA, names: namesA, showVoiceNames: true).text()
        let transcriptB = try await RecordingTranscript(review: reviewB, names: namesB, showVoiceNames: true).text()
        XCTAssertEqual(transcriptB, transcriptA)
        XCTAssertTrue(transcriptB.contains("Elena Orlova"))
        XCTAssertTrue(transcriptB.contains("Кирилл Гость"))

        // FTS5 search finds the transferred meeting in Folder B.
        let foundByTranscript = try await folderB.db.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM notes_fts WHERE notes_fts MATCH 'релиз'")
        }
        XCTAssertEqual(foundByTranscript, 1)

        // Excluded data did not leak to Folder B (U5).
        try await folderB.db.writer.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteBodies WHERE id = ?", arguments: [noteID.uuidString]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM promises WHERE cardID = ?", arguments: [noteID.uuidString]), 0)
        }
        try await folderB.store.disk.db.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM voiceFingerprints"), 0)
        }

        // syncMeetings row recorded as received and trim/split hidden (U8, U13).
        let syncRow = try XCTUnwrap(try folderB.db.syncMeeting(noteID))
        XCTAssertEqual(syncRow.origin, .received)
        XCTAssertEqual(syncRow.stage, .synced)
        XCTAssertEqual(syncRow.revision, 1)
        XCTAssertEqual(syncRow.writer, "mac-a")
        XCTAssertEqual(syncRow.accountHash, "acct-hash-1")
        let isReceived: Bool = try await folderB.db.isReceivedSyncMeeting(noteID)
        XCTAssertTrue(isReceived)

        let noteSummaryB = try XCTUnwrap(try folderB.db.noteSummaries().first { $0.id == noteID })
        XCTAssertEqual(
            TrimRules.availability(recording: noteSummaryB, recordingID: recID, source: .received,
                                   continuing: nil, libraryReady: true, editing: false),
            .hidden
        )

        // Also verify MeetingRecording.editRecording refuses trim/split on a received recording (U13).
        let settingsB = RecordingSettings(
            root: folderB.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerB = MeetingRecording(database: folderB.db, settings: settingsB)
        let runTaskB = Task { await controllerB.run(store: folderB.store) }
        defer { runTaskB.cancel() }
        for _ in 0..<200 where controllerB.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        do {
            _ = try await controllerB.editRecording(recID, .split(at: 5 * sec))
            XCTFail("Expected received recording edit to be rejected")
        } catch let error as CardReadError {
            if case .invalid(let reason) = error {
                XCTAssertEqual(reason, TrimRules.foreignReason)
            } else {
                XCTFail("Unexpected CardReadError: \(error)")
            }
        }
    }

    private struct DatabaseContentSnapshot: Equatable {
        let appTables: [String: [[String]]]
        let recTables: [String: [[String]]]
        let appChanges: Int
        let recChanges: Int
    }

    private nonisolated static func dumpAllTables(in db: Database) throws -> [String: [[String]]] {
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
              AND name NOT LIKE '%_data' AND name NOT LIKE '%_idx'
              AND name NOT LIKE '%_docsize' AND name NOT LIKE '%_config'
              AND name NOT LIKE '%_content'
            ORDER BY name
            """)
        var dump: [String: [[String]]] = [:]
        for table in tables {
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"")
            let formatted = rows.map { row -> [String] in
                row.map { col, val in "\(col)=\(val.description)" }.sorted()
            }.sorted { $0.joined(separator: "\u{1f}") < $1.joined(separator: "\u{1f}") }
            dump[table] = formatted
        }
        return dump
    }

    private func captureDatabaseSnapshot(of rig: FolderRig) async throws -> DatabaseContentSnapshot {
        let (appTables, appChanges) = try await rig.db.writer.writeWithoutTransaction { db in
            (try Self.dumpAllTables(in: db), db.totalChangesCount)
        }
        let (recTables, recChanges) = try await rig.store.disk.db.writeWithoutTransaction { db in
            (try Self.dumpAllTables(in: db), db.totalChangesCount)
        }
        return DatabaseContentSnapshot(
            appTables: appTables,
            recTables: recTables,
            appChanges: appChanges,
            recChanges: recChanges
        )
    }

    private func detectDatabaseWrite(before: DatabaseContentSnapshot, after: DatabaseContentSnapshot) -> String? {
        if before.appTables != after.appTables { return "since.sqlite table contents changed" }
        if before.recTables != after.recTables { return "recordings.sqlite table contents changed" }
        if before.appChanges != after.appChanges { return "since.sqlite writer totalChangesCount changed (\(before.appChanges) -> \(after.appChanges))" }
        if before.recChanges != after.recChanges { return "recordings.sqlite writer totalChangesCount changed (\(before.recChanges) -> \(after.recChanges))" }
        return nil
    }

    private nonisolated static func findForbiddenText(_ substrings: [String], in db: Database) throws -> [String] {
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            ORDER BY name
            """)
        let needles = substrings.map { ($0, $0.lowercased(), Data($0.utf8), Data($0.lowercased().utf8)) }
        var hits: [String] = []
        for table in tables {
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"")
            for row in rows {
                for (col, val) in row {
                    switch val.storage {
                    case .string(let text):
                        let lower = text.lowercased()
                        for (needle, lowerNeedle, _, _) in needles where text.contains(needle) || lower.contains(lowerNeedle) {
                            hits.append("\(table).\(col) contains '\(needle)'")
                        }
                    case .blob(let data):
                        for (needle, _, raw, lowerRaw) in needles where data.range(of: raw) != nil || data.range(of: lowerRaw) != nil {
                            hits.append("\(table).\(col) blob contains '\(needle)'")
                        }
                    default:
                        let text = val.description
                        for (needle, _, _, _) in needles where text.contains(needle) {
                            hits.append("\(table).\(col) contains '\(needle)'")
                        }
                    }
                }
            }
        }
        return hits
    }

    private nonisolated static func findForbiddenBytes(_ substrings: [String], in url: URL) throws -> [String] {
        var hits: [String] = []
        let candidates = [url, URL(fileURLWithPath: url.path + "-wal")]
        for file in candidates where FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            for needle in substrings {
                if data.range(of: Data(needle.utf8)) != nil {
                    hits.append("\(file.lastPathComponent) contains '\(needle)'")
                } else if data.range(of: Data(needle.lowercased().utf8)) != nil {
                    hits.append("\(file.lastPathComponent) contains lowercased '\(needle)'")
                }
            }
        }
        return hits
    }

    // MARK: - AC2: Repeat import modifies zero rows

    func testAC2RepeatImportChangesZeroRows() async throws {
        let folderA = try await makeFolder("ac2-a")
        let folderB = try await makeFolder("ac2-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: makeCalendarMeeting(),
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        try folderA.db.rename(noteID, to: "Планерка")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Короткий итог")

        let file = root.appending(path: "ac2.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a", revision: 1)
        let firstImport = try await folderB.transfer.importFromFile(at: file)
        XCTAssertEqual(firstImport, .applied(noteID: noteID))

        // AC9: Compare full table contents AND writer totalChangesCount of BOTH databases.
        let before = try await captureDatabaseSnapshot(of: folderB)
        let repeatResult = try await folderB.transfer.importFromFile(at: file)
        XCTAssertEqual(repeatResult, .unchanged(noteID: noteID))
        let after = try await captureDatabaseSnapshot(of: folderB)
        XCTAssertNil(detectDatabaseWrite(before: before, after: after))

        // Prove the check fails if an extra write occurs (both content mutation and no-op UPDATE).
        try await folderB.db.writer.write { db in
            try db.execute(sql: "UPDATE notes SET title = title WHERE id = ?", arguments: [noteID.uuidString])
        }
        let afterNoOpWrite = try await captureDatabaseSnapshot(of: folderB)
        XCTAssertNotNil(detectDatabaseWrite(before: before, after: afterNoOpWrite))

        try folderB.db.rename(noteID, to: "Лишняя правка")
        let afterContentWrite = try await captureDatabaseSnapshot(of: folderB)
        XCTAssertNotNil(detectDatabaseWrite(before: before, after: afterContentWrite))
    }

    // MARK: - AC3: Crash after every import step and retry produces identical result

    func testAC3CrashAfterEachImportStepAndRetryProducesIdenticalResult() async throws {
        struct SimulatedCrash: Error {}

        let folderA = try await makeFolder("ac3-a")
        let folderClean = try await makeFolder("ac3-clean")
        let folderCrash1 = try await makeFolder("ac3-crash1")
        let folderCrash2 = try await makeFolder("ac3-crash2")
        defer {
            Task {
                try? await folderA.close()
                try? await folderClean.close()
                try? await folderCrash1.close()
                try? await folderCrash2.close()
            }
        }

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: makeCalendarMeeting(),
            lines: [(nil, 0, 2, "Начало"), (1, 3, 7, "Основная часть")]
        )
        let elena = try XCTUnwrap(try folderA.db.person(email: "elena@example.test"))
        try await folderA.store.assign(.new(elena.displayName), to: .group(1), in: key, externalID: elena.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)
        try folderA.db.rename(noteID, to: "Синхронизация после сбоя")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог встречи")

        let package = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let fixedNow = Date(timeIntervalSince1970: 1_798_540_000)

        // Clean reference import.
        let cleanImport = try await folderClean.transfer.importPackage(package, now: fixedNow)
        XCTAssertEqual(cleanImport, .applied(noteID: noteID))

        // Crash right after Step 1 (recording DB committed, app DB not written yet), then retry.
        do {
            _ = try await folderCrash1.transfer.importPackage(package, now: fixedNow) { step in
                if step == .afterRecordingDB { throw SimulatedCrash() }
            }
            XCTFail("Expected simulated crash after recording DB")
        } catch is SimulatedCrash {}
        XCTAssertNil(try folderCrash1.db.note(noteID))
        XCTAssertNil(try folderCrash1.db.syncMeeting(noteID))
        let retry1 = try await folderCrash1.transfer.importPackage(package, now: fixedNow)
        XCTAssertEqual(retry1, .applied(noteID: noteID))

        // Crash right after Step 2 (recording DB + app DB committed, syncMeetings not written yet), then retry.
        do {
            _ = try await folderCrash2.transfer.importPackage(package, now: fixedNow) { step in
                if step == .afterAppDB { throw SimulatedCrash() }
            }
            XCTFail("Expected simulated crash after app DB")
        } catch is SimulatedCrash {}
        XCTAssertNotNil(try folderCrash2.db.note(noteID))
        XCTAssertNil(try folderCrash2.db.syncMeeting(noteID))
        let retry2 = try await folderCrash2.transfer.importPackage(package, now: fixedNow)
        XCTAssertEqual(retry2, .applied(noteID: noteID))

        // Both crash-recovered folders match the clean import identically.
        let cleanNote = try XCTUnwrap(try folderClean.db.note(noteID))
        let cleanSummary = try XCTUnwrap(try folderClean.db.summary(noteID))
        let cleanSync = try XCTUnwrap(try folderClean.db.syncMeeting(noteID))
        let cleanReview = try await folderClean.store.review(key)

        for rig in [folderCrash1, folderCrash2] {
            XCTAssertEqual(try rig.db.note(noteID), cleanNote)
            XCTAssertEqual(try rig.db.summary(noteID), cleanSummary)
            XCTAssertEqual(try rig.db.syncMeeting(noteID), cleanSync)
            let review = try await rig.store.review(key)
            XCTAssertEqual(review.meeting.turns, cleanReview.meeting.turns)
            XCTAssertEqual(review.meeting.turns.map(review.author), cleanReview.meeting.turns.map(cleanReview.author))
        }
    }

    // MARK: - AC4: Local rename and local person name are never overwritten on updates

    func testAC4LocalTitleAndPersonNameNotOverwrittenOnUpdate() async throws {
        let folderA = try await makeFolder("ac4-a")
        let folderB = try await makeFolder("ac4-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        // Pre-create Elena on Folder B with a local custom name (U13).
        _ = try folderB.db.savePerson(email: "elena@example.test", PersonChanges(name: "Елена Локальная"))

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: makeCalendarMeeting(),
            lines: [(nil, 0, 2, "Старт"), (1, 3, 6, "Текст")]
        )
        try folderA.db.rename(noteID, to: "Исходное название")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v1")

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))
        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Исходное название")
        XCTAssertEqual(try folderB.db.person(email: "elena@example.test")?.name, "Елена Локальная")

        // User edits title locally on Folder B, leaves summary untouched.
        try folderB.db.rename(noteID, to: "Локальное название на Mac B")

        // Folder A changes title and summary, then sends rev 2.
        try folderA.db.rename(noteID, to: "Новое название с Mac A")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v2")
        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        // Local manual title is preserved, while untouched summary updates cleanly.
        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Локальное название на Mac B")
        XCTAssertEqual(try folderB.db.summary(noteID)?.body, "Итог v2")
        XCTAssertEqual(try folderB.db.person(email: "elena@example.test")?.name, "Елена Локальная")
        XCTAssertEqual(try folderB.db.syncMeeting(noteID)?.revision, 2)
    }

    // MARK: - AC5: Newer minReader is refused and existing copy stays intact

    func testAC5NewerMinReaderRefusedAndExistingCopyPreserved() async throws {
        let folderA = try await makeFolder("ac5-a")
        let folderB = try await makeFolder("ac5-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Версия 1"), (1, 3, 6, "Реплика")]
        )
        try folderA.db.rename(noteID, to: "Рабочая копия")

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let initialImport = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(initialImport, .applied(noteID: noteID))

        // Prepare rev 2 with changed title and future minReader in metadata.
        let futureVersion = SyncMeetingFormat.current + 1
        try folderA.db.rename(noteID, to: "Версия будущего формата")
        var futureEnvelope = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2)
        futureEnvelope.metadata.format = futureVersion
        futureEnvelope.metadata.minReader = futureVersion

        let file = root.appending(path: "future.sncm")
        try futureEnvelope.writeAtomically(to: file)
        let refused1 = try await folderB.transfer.importFromFile(at: file)
        XCTAssertEqual(refused1, .requiresUpdate(noteID: noteID, minReader: futureVersion))

        // Also test minReader = 1 in envelope but future minReader inside compressed content.
        var content = try SyncMeetingContent.decompress(try XCTUnwrap(futureEnvelope.compressedContent))
        content.format = futureVersion
        content.minReader = futureVersion
        let (recompressed, digest) = try content.compressed()
        let futureInner = SyncMeetingPackage(
            metadata: SyncMeetingMetadata(noteID: noteID, format: futureVersion, minReader: 1, revision: 2, writer: "mac-a", contentSHA256: digest),
            compressedContent: recompressed
        )
        let refused2 = try await folderB.transfer.importPackage(futureInner)
        XCTAssertEqual(refused2, .requiresUpdate(noteID: noteID, minReader: futureVersion))

        // Existing copy in Folder B is completely intact.
        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Рабочая копия")
        XCTAssertEqual(try folderB.db.syncMeeting(noteID)?.revision, 1)

        // Forward-compatible future format with minReader = 1 + unknown columns is accepted (U5, U6).
        content.format = futureVersion
        content.minReader = 1
        content.app["notes"]?[0]["futureColumn"] = .string("ignored")
        content.app["futureTable"] = [["id": .string("ignored")]]
        let (compatData, compatDigest) = try content.compressed()
        let compatPackage = SyncMeetingPackage(
            metadata: SyncMeetingMetadata(noteID: noteID, format: futureVersion, minReader: 1, revision: 2, writer: "mac-a", contentSHA256: compatDigest),
            compressedContent: compatData
        )
        let compatImport = try await folderB.transfer.importPackage(compatPackage)
        XCTAssertEqual(compatImport, .applied(noteID: noteID))
        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Версия будущего формата")
    }

    // MARK: - AC6: PLAUD card without audio recording is accepted

    func testAC6PlaudCardWithoutAudioRecordingAccepted() async throws {
        let dirA = root.appending(path: "plaud-a")
        let dirB = root.appending(path: "plaud-b")
        let dbA = try AppDatabase(url: dirA.appending(path: "since.sqlite"))
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))
        let transferA = SyncMeetingTransfer(database: dbA, store: nil)
        let transferB = SyncMeetingTransfer(database: dbB, store: nil)

        let plaud = try PlaudRecording(
            id: "plaud-file-42",
            name: "Дизайн-ревью PLAUD",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 900
        )
        let saved = try XCTUnwrap(try dbA.save(recording: plaud, transcript: "00:00 Ольга: Привет\n00:10 Иван: Обсудим экран"))
        try dbA.rename(saved.id, to: "Ревью главного экрана")
        _ = try await dbA.setSummary(id: saved.id, markdown: "Решили упростить шапку")

        let file = root.appending(path: "plaud.sncm")
        let exported = try await transferA.exportToFile(noteID: saved.id, to: file, writer: "mac-a", revision: 1)
        XCTAssertTrue(exported.metadata.audio.isEmpty)

        let result = try await transferB.importFromFile(at: file)
        XCTAssertEqual(result, .applied(noteID: saved.id))

        let received = try XCTUnwrap(try dbB.note(saved.id))
        XCTAssertEqual(received.id, AppDatabase.noteID(for: "plaud-file-42"))
        XCTAssertEqual(received.plaudID, "plaud-file-42")
        XCTAssertEqual(received.title, "Ревью главного экрана")
        XCTAssertEqual(received.transcript, saved.transcript)
        XCTAssertEqual(try dbB.summary(saved.id)?.body, "Решили упростить шапку")

        // Repeat import is zero-row no-op on the writer connection.
        let before = try await dbB.writer.writeWithoutTransaction { $0.totalChangesCount }
        let repeatPlaud = try await transferB.importFromFile(at: file)
        XCTAssertEqual(repeatPlaud, .unchanged(noteID: saved.id))
        let after = try await dbB.writer.writeWithoutTransaction { $0.totalChangesCount }
        XCTAssertEqual(after, before)
    }

    // MARK: - AC7: One call recorded on two Macs with two recording IDs produces two records

    func testAC7SameCalendarCallWithTwoRecordingIDsYieldsTwoRecords() async throws {
        let folderA = try await makeFolder("ac7-a")
        let folderB = try await makeFolder("ac7-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let sharedCalendarMeeting = makeCalendarMeeting(externalID: "cal-shared-call", title: "Общий звонок")
        let (recA, noteA, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: sharedCalendarMeeting,
            lines: [(nil, 0, 3, "Запись с первого Mac"), (1, 4, 8, "Ответ на первом Mac")]
        )
        let (recB, noteB, _) = try await recordAndProcess(
            in: folderB,
            calendarMeeting: sharedCalendarMeeting,
            lines: [(nil, 0, 3, "Запись со второго Mac"), (1, 4, 8, "Ответ на втором Mac")]
        )
        XCTAssertNotEqual(recA, recB)
        XCTAssertNotEqual(noteA, noteB)

        let file = root.appending(path: "shared-call.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteA, to: file, writer: "mac-a", revision: 1)
        let sharedImport = try await folderB.transfer.importFromFile(at: file)
        XCTAssertEqual(sharedImport, .applied(noteID: noteA))

        // Both notes exist independently on Folder B and both appear as non-secondary cards.
        let notesOnB = try folderB.db.notes()
        XCTAssertEqual(Set(notesOnB.map(\.id)), Set([noteA, noteB]))

        let resolved = ResolvedMeetings(snapshot: try folderB.db.meetingSnapshot())
        let cards = resolved.cards.filter { !$0.isSecondaryRecording }
        XCTAssertEqual(Set(cards.map(\.id)), Set([noteA, noteB]))

        // Both recordings exist independently in Folder B's recordings.sqlite.
        let closedIDs = try await folderB.store.closedMeetingIDs()
        XCTAssertEqual(Set(closedIDs), Set([recA, recB]))
    }

    // MARK: - U7 & U9 & U8: Tombstones, local deletion, unreadable parts, queue ordering

    func testDeletionTombstoneAndLocalDeletionProtection() async throws {
        let folderA = try await makeFolder("u7-a")
        let folderB = try await makeFolder("u7-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 5, "Пока")]
        )

        // Tombstone for an absent meeting keeps it hidden (never creates a note) and preserves audio list (U7).
        let audioRef = SyncAudioRef(
            channel: "mic",
            recordName: SyncAudioRef.recordName(noteID: noteID, channel: "mic", sha256: "0123456789abcdef9999"),
            sha256: "0123456789abcdef9999",
            bytes: 12345,
            frames: 48000
        )
        XCTAssertEqual(audioRef.recordName, "\(noteID.uuidString)-mic-0123456789abcdef")

        let tombstone = SyncMeetingPackage.tombstone(
            noteID: noteID, revision: 2, writer: "mac-a",
            baseRevision: 1, baseWriter: "mac-a", audio: [audioRef]
        )
        XCTAssertNil(tombstone.compressedContent)
        let tombstoneFile = root.appending(path: "tombstone.sncm")
        try tombstone.writeAtomically(to: tombstoneFile)
        let decodedTombstone = try SyncMeetingPackage.read(from: tombstoneFile)
        XCTAssertNil(decodedTombstone.compressedContent)
        XCTAssertEqual(decodedTombstone.metadata.audio, [audioRef])
        XCTAssertNotNil(decodedTombstone.metadata.deletedAt)

        let tomb1 = try await folderB.transfer.importFromFile(at: tombstoneFile)
        XCTAssertEqual(tomb1, .deletedNotShown(noteID: noteID))
        XCTAssertNil(try folderB.db.note(noteID))
        let tomb2 = try await folderB.transfer.importFromFile(at: tombstoneFile)
        XCTAssertEqual(tomb2, .unchanged(noteID: noteID))

        // Importing a meeting that was locally deleted on Folder B does not resurrect it (U7).
        let folderC = try await makeFolder("u7-c")
        defer { Task { try? await folderC.close() } }
        let package = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let importedC = try await folderC.transfer.importPackage(package)
        XCTAssertEqual(importedC, .applied(noteID: noteID))
        let noteOnC = try XCTUnwrap(try folderC.db.note(noteID))
        try await folderC.db.commitNoteDeletion(noteOnC, at: Date())
        let blockedC = try await folderC.transfer.importPackage(package)
        XCTAssertEqual(blockedC, .locallyDeleted(noteID: noteID))
        XCTAssertNil(try folderC.db.note(noteID))
    }

    func testUnreadablePartExportsGapAcrossFoldersWithoutTouchingSource() async throws {
        let folderA = try await makeFolder("u9-a")
        let folderB = try await makeFolder("u9-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Начало"), (1, 3, 6, "Конец")]
        )
        let recordingA = try await folderA.store.recording(recID)
        let part = try XCTUnwrap(recordingA.tracks.first { $0.channel == .mic }?.parts.first)
        try Data("broken".utf8).write(to: part.file)

        let bad = try await folderA.store.unreadableParts(for: recID)
        XCTAssertEqual(bad, [SyncUnreadablePart(channel: .mic, number: part.number)])

        let file = root.appending(path: "u9.sncm")
        // Default exportToFile automatically detects corrupted WAV parts without mutating source DB (Finding 8).
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a")
        let u9Import = try await folderB.transfer.importFromFile(at: file)
        XCTAssertEqual(u9Import, .applied(noteID: noteID))

        // Source DB stays saved and untouched; target shows the unreadable gap.
        let sourceOutcome = try await folderA.store.recording(recID).outcome
        XCTAssertEqual(sourceOutcome, .saved)
        let importedRec = try await folderB.store.recording(recID)
        XCTAssertEqual(importedRec.outcome, .partial)
        let micTrack = try XCTUnwrap(importedRec.tracks.first { $0.channel == .mic })
        XCTAssertTrue(micTrack.audioGaps.contains { $0.kind == .loss && $0.reason == .unreadable })
    }

    func testPendingSyncQueueOrdersNewestFirst() throws {
        let db = try AppDatabase(url: nil)
        let older = UUID(), newer = UUID()
        try db.writer.write { db in
            try AppDatabase.saveSyncMeeting(SyncMeetingRecord(
                noteID: older, accountHash: "h", origin: .own, revision: 1, writer: "w",
                baseRevision: nil, baseWriter: nil, contentSHA256: "a", format: 1, minReader: 1,
                stage: .pending, deletedAt: nil, lastAccepted: nil,
                sortTime: "2026-12-20T10:00:00.000Z", updatedAt: "2026-12-20T10:00:00.000Z"
            ), in: db)
            try AppDatabase.saveSyncMeeting(SyncMeetingRecord(
                noteID: newer, accountHash: "h", origin: .own, revision: 1, writer: "w",
                baseRevision: nil, baseWriter: nil, contentSHA256: "b", format: 1, minReader: 1,
                stage: .pending, deletedAt: nil, lastAccepted: nil,
                sortTime: "2026-12-29T10:00:00.000Z", updatedAt: "2026-12-29T10:00:00.000Z"
            ), in: db)
        }
        let queue = try db.pendingSyncMeetings()
        XCTAssertEqual(queue.map(\.noteID), [newer, older])
    }

    // MARK: - Review Round 1 Regression Tests (Findings 1–9)

    func testUpdateDoesNotEraseLocalSpeakerAssignmentOnReceiver() async throws {
        let folderA = try await makeFolder("r1-f1-a")
        let folderB = try await makeFolder("r1-f1-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Привет"),
                (1, 3, 6, "Первая фраза"),
                (nil, 7, 9, "Понял"),
                (1, 14, 18, "Вторая фраза")
            ]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v1")
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        // On Mac B, user assigns a local speaker name to the second remote turn.
        let localGuest = try folderB.db.createSpeaker(named: "Местный Спикер")
        let reviewBefore = try await folderB.store.review(key)
        let targetTurn = try XCTUnwrap(reviewBefore.meeting.turns.filter { $0.channel == .remote }.last)
        try await folderB.store.assign(.new(localGuest.displayName), to: .turn(targetTurn.id), in: key, externalID: localGuest.id.uuidString)

        // Mac A updates only the summary and sends rev 2.
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v2")
        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        // Summary updated, AND Mac B's local speaker assignment survived intact.
        XCTAssertEqual(try folderB.db.summary(noteID)?.body, "Итог v2")
        let reviewAfter = try await folderB.store.review(key)
        XCTAssertEqual(reviewAfter.authors[targetTurn.id]?.externalID, localGuest.id.uuidString)
        _ = recID
    }

    func testNewRecordingForSameCalendarEventDoesNotJoinReceivedRecording() async throws {
        let folderA = try await makeFolder("r1-f2-a")
        let folderB = try await makeFolder("r1-f2-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let calendarMeeting = makeCalendarMeeting(externalID: "cal-join-guard", title: "Общая встреча")
        let (recA, noteA, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: calendarMeeting,
            lines: [(nil, 0, 2, "С первого Mac"), (1, 3, 6, "Ответ")]
        )
        let pkg = try await folderA.transfer.exportPackage(noteID: noteA, writer: "mac-a", revision: 1)
        let imported = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(imported, .applied(noteID: noteA))

        let receivedIDs = try await folderB.db.receivedSyncRecordingIDs()
        XCTAssertEqual(receivedIDs, [recA])

        // Start a brand-new recording of the same calendar meeting on Mac B via MeetingRecording.
        struct DummyCapture: MeetingCapture {
            func meter() async -> RecordingMeter { RecordingMeter() }
            func pause() async throws {}
            func resume() async throws {}
            func stop() async throws -> StoredRecording { throw MeetingAudioError.unavailable }
        }
        let settingsB = RecordingSettings(
            root: folderB.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerB = MeetingRecording(
            database: folderB.db,
            settings: settingsB,
            request: {
                RecordingDevices(
                    microphones: [RecordingDevices.Device(id: 1, uid: "mic-1", name: "Built-in Mic")],
                    outputs: [],
                    microphoneAccess: .allowed,
                    macAccess: 0
                )
            },
            capture: { _, _, _ in DummyCapture() }
        )
        let runTask = Task { await controllerB.run(store: folderB.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where !controllerB.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }
        let startedID = await controllerB.start(calendarMeeting)
        XCTAssertNotNil(startedID)
        XCTAssertNotEqual(startedID, recA)
        // Must NOT have created a continuation linking to received recording `recA`.
        let pendingContinuations = try await folderB.db.recordingContinuations()
        XCTAssertTrue(pendingContinuations.isEmpty)
    }

    func testCrashAfterStep1FollowedByReconcileAndRetryRestoresTitleTimeAndCallApp() async throws {
        struct CrashAfterRec: Error {}
        let folderA = try await makeFolder("r1-f3-a")
        let folderB = try await makeFolder("r1-f3-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let trueStart = Date(timeIntervalSince1970: 1_798_500_000)
        let (recID, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: trueStart,
            callApp: "Zoom",
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)

        // Crash right after Step 1 (recording DB written, app DB not written yet).
        do {
            _ = try await folderB.transfer.importPackage(pkg) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash")
        } catch is CrashAfterRec {}

        // Before import retries, Since restarts and normal reconcile attaches a fallback "Recording" note.
        let settingsB = RecordingSettings(
            root: folderB.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerB = MeetingRecording(database: folderB.db, settings: settingsB)
        try await controllerB.reconcile(recID, in: folderB.store)
        let fallbackNote = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertEqual(fallbackNote.title, "Recording")
        XCTAssertNil(fallbackNote.callApp)

        // Retry import -> must restore exact "Zoom call", true start timestamp, and callApp.
        let retry = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(retry, .applied(noteID: noteID))
        let restored = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertEqual(restored.title, "Zoom call")
        XCTAssertEqual(restored.start, AppDatabase.timestamp(trueStart))
        XCTAssertEqual(restored.callApp, "Zoom")
    }

    func testStaleVersionCannotRollBackOrResurrectTombstone() async throws {
        let folderA = try await makeFolder("r1-f4-a")
        let folderB = try await makeFolder("r1-f4-b")
        let folderC = try await makeFolder("r1-f4-c")
        defer { Task { try? await folderA.close(); try? await folderB.close(); try? await folderC.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Раз"), (1, 3, 6, "Два")]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v1")
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)

        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог v2")
        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")

        // Apply rev 2 first, then open stale rev 1 -> must NOT roll back!
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))
        let stale = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(stale, .unchanged(noteID: noteID))
        XCTAssertEqual(try folderB.db.summary(noteID)?.body, "Итог v2")
        XCTAssertEqual(try folderB.db.syncMeeting(noteID)?.revision, 2)

        // Apply rev 2 tombstone to Folder C (where meeting is absent), then open stale rev 1 -> must NOT resurrect!
        let tombstone = SyncMeetingPackage.tombstone(noteID: noteID, revision: 2, writer: "mac-a",
                                                     baseRevision: 1, baseWriter: "mac-a")
        let tombResult = try await folderC.transfer.importPackage(tombstone)
        XCTAssertEqual(tombResult, .deletedNotShown(noteID: noteID))
        let resurrectAttempt = try await folderC.transfer.importPackage(rev1)
        XCTAssertEqual(resurrectAttempt, .unchanged(noteID: noteID))
        XCTAssertNil(try folderC.db.note(noteID))
    }

    func testDeletionAndPlaudClearEraseSyncMeetingsAndNeverStorePlaintextCopies() async throws {
        let folderA = try await makeFolder("r1-f5-a")
        let folderB = try await makeFolder("r1-f5-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Секретная фраза"), (1, 3, 6, "Ответ")]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Секретный итог встречи")
        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let imported = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(imported, .applied(noteID: noteID))

        // Even while present, syncMeetings.lastAccepted stores hashes, not plaintext transcript/summary.
        let rawAccepted = try await folderB.db.writer.read { db in
            try String.fetchOne(db, sql: "SELECT lastAccepted FROM syncMeetings WHERE noteID = ?", arguments: [noteID.uuidString]) ?? ""
        }
        XCTAssertFalse(rawAccepted.contains("Секретная фраза"))
        XCTAssertFalse(rawAccepted.contains("Секретный итог встречи"))

        // Deleting the note removes its syncMeetings row completely.
        let noteB = try XCTUnwrap(try folderB.db.note(noteID))
        try await folderB.db.commitNoteDeletion(noteB, at: Date())
        XCTAssertNil(try folderB.db.syncMeeting(noteID))

        // PLAUD deleteLocalData clears PLAUD syncMeetings rows too.
        let plaud = try PlaudRecording(id: "plaud-wipe-1", name: "PLAUD", start: Date(timeIntervalSince1970: 1_798_538_400), duration: 60)
        let savedPlaud = try XCTUnwrap(try folderA.db.save(recording: plaud, transcript: "00:00 A: Текст PLAUD"))
        let plaudPkg = try await folderA.transfer.exportPackage(noteID: savedPlaud.id, writer: "mac-a", revision: 1)
        let importedPlaud = try await folderB.transfer.importPackage(plaudPkg)
        XCTAssertEqual(importedPlaud, .applied(noteID: savedPlaud.id))
        XCTAssertNotNil(try folderB.db.syncMeeting(savedPlaud.id))
        try await folderB.db.deleteLocalData()
        XCTAssertNil(try folderB.db.syncMeeting(savedPlaud.id))
    }

    func testCalendarCardLocalTitleAndSummaryPreservedWhenFirstSyncedRecordingLinks() async throws {
        let folderA = try await makeFolder("r1-f6-a")
        let folderB = try await makeFolder("r1-f6-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let calendarMeeting = makeCalendarMeeting(externalID: "cal-local-meta", title: "Календарь")
        // On Mac B, user opens the calendar card, sets a manual title and summary (Notes stays empty).
        _ = try folderB.db.openMeeting(calendarMeeting)
        try folderB.db.rename(calendarMeeting.id, to: "Моё название карточки")
        _ = try await folderB.db.setSummary(id: calendarMeeting.id, markdown: "Мой локальный итог")

        // Mac A records the same calendar meeting with its own title and summary.
        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: calendarMeeting,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        try folderA.db.rename(noteID, to: "Название с Mac A")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог с Mac A")

        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let imported = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(imported, .applied(noteID: noteID))

        // Mac B's local calendar title and summary survive on the linked card!
        let card = try XCTUnwrap(ResolvedMeetings(snapshot: try folderB.db.meetingSnapshot()).cardsByID[noteID])
        XCTAssertEqual(card.title, "Моё название карточки")
        XCTAssertEqual(try folderB.db.summary(noteID)?.body, "Мой локальный итог")
    }

    func testContinuedRecordingPreservesJoinBoundariesAndContinuationDividers() async throws {
        let folderA = try await makeFolder("r1-f7-a")
        let folderB = try await makeFolder("r1-f7-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (1, 0, 3, "До паузы"),
                (1, 3, 6, "После паузы")
            ]
        )
        let contRecID = UUID()
        // Record a join boundary at 3s in recordings.sqlite and a completed 5-min gap divider in since.sqlite.
        try await folderA.store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO recordingJoins(part, run, offsetUS) VALUES (?, ?, ?)",
                           arguments: [contRecID.uuidString, key.runID.uuidString, 3 * sec])
        }
        try await folderA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO recordingContinuations(recordingID, noteID, offsetUS, gapUS, completed)
                VALUES (?, ?, ?, ?, 1)
                """, arguments: [contRecID.uuidString, noteID.uuidString, 3 * sec, 300 * sec])
        }

        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let imported = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(imported, .applied(noteID: noteID))

        // Verify both recordingJoins in recordings.sqlite and recordingContinuations in since.sqlite transferred.
        let joinCount = try await folderB.store.disk.db.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM recordingJoins WHERE run = ? AND offsetUS = ?",
                             arguments: [key.runID.uuidString, 3 * sec])
        }
        XCTAssertEqual(joinCount, 1)
        let conts = try await folderB.db.recordingContinuations(completedFor: recID)
        XCTAssertEqual(conts.count, 1)
        XCTAssertEqual(conts[0].offsetUS, 3 * sec)
        XCTAssertEqual(conts[0].gapUS, 300 * sec)
    }

    func testReimportingOwnFilePreservesOwnOriginAndEditAvailability() async throws {
        let folderA = try await makeFolder("r1-f9-a")
        defer { Task { try? await folderA.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Своя запись"), (1, 3, 6, "Ответ")]
        )
        XCTAssertNil(try folderA.db.syncMeeting(noteID))

        let file = root.appending(path: "own.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a", revision: 1)
        _ = try await folderA.transfer.importFromFile(at: file)

        let syncRow = try XCTUnwrap(try folderA.db.syncMeeting(noteID))
        XCTAssertEqual(syncRow.origin, .own)
        let isReceived: Bool = try await folderA.db.isReceivedSyncMeeting(noteID)
        XCTAssertFalse(isReceived)
    }

    // MARK: - Review Round 2 Regression Tests (R2-1 through R2-6)

    func testNewPublishedRunPreservesLocalSpeakerLineAssignmentOnReceiver() async throws {
        let folderA = try await makeFolder("r2-1-a")
        let folderB = try await makeFolder("r2-1-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, run1Key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Начало"),
                (1, 3, 6, "Первая реплика"),
                (nil, 7, 9, "Угу"),
                (1, 14, 18, "Сохранённая реплика")
            ]
        )
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        // On Mac B, user assigns a local speaker to the second remote turn on run 1.
        let localSpeaker = try folderB.db.createSpeaker(named: "Местный Автор")
        let review1B = try await folderB.store.review(run1Key)
        let editedTurn = try XCTUnwrap(review1B.meeting.turns.filter { $0.channel == .remote }.last)
        try await folderB.store.assign(.new(localSpeaker.displayName), to: .turn(editedTurn.id),
                                       in: run1Key, externalID: localSpeaker.id.uuidString)

        // On Mac A, a new published run (trial / continuation reprocessing) replaces run 1 with a new run ID.
        let trialKey = try await folderA.store.createTrial(for: recID, mode: .offline)
        let trialQueue = ProcessingQueue(
            store: folderA.store,
            transcribe: { _, _ in ([], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(3 * self.sec, 18 * self.sec)!)] },
            voiceNamingEnabled: false
        )
        try await trialQueue.processTrial(trialKey)
        _ = try await folderA.store.publishTrial(trialKey)
        XCTAssertNotEqual(trialKey.runID, run1Key.runID)

        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        // Mac B now has the new run ID AND preserved the local speaker line assignment!
        let runB = try await folderB.store.analysisRun(for: recID)
        XCTAssertEqual(runB.key.runID, trialKey.runID)
        let review2B = try await folderB.store.review(runB.key)
        XCTAssertTrue(review2B.authors.values.contains { $0.externalID == localSpeaker.id.uuidString })
    }

    func testCrashAfterStep2DoesNotAllowContinuationJoinOntoImportedRecording() async throws {
        struct CrashAfterApp: Error {}
        let folderA = try await makeFolder("r2-2-a")
        let folderB = try await makeFolder("r2-2-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let calendarMeeting = makeCalendarMeeting(externalID: "cal-r2-crash-join", title: "Звонок")
        let (recA, noteA, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: calendarMeeting,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        let pkg = try await folderA.transfer.exportPackage(noteID: noteA, writer: "mac-a", revision: 1)

        // Crash right after Step 2 so notes + recordings exist, but syncMeetings is still absent.
        do {
            _ = try await folderB.transfer.importPackage(pkg) { step in
                if step == .afterAppDB { throw CrashAfterApp() }
            }
            XCTFail("Expected simulated crash after Step 2")
        } catch is CrashAfterApp {}
        XCTAssertNil(try folderB.db.syncMeeting(noteA))
        let hasFolder = try await folderB.store.hasLocalMeetingFolder(recA)
        XCTAssertFalse(hasFolder)

        // Starting a recording of the same calendar meeting on Mac B must NOT join onto recA.
        struct DummyCapture: MeetingCapture {
            func meter() async -> RecordingMeter { RecordingMeter() }
            func pause() async throws {}
            func resume() async throws {}
            func stop() async throws -> StoredRecording { throw MeetingAudioError.unavailable }
        }
        let settingsB = RecordingSettings(
            root: folderB.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerB = MeetingRecording(
            database: folderB.db,
            settings: settingsB,
            request: {
                RecordingDevices(
                    microphones: [RecordingDevices.Device(id: 1, uid: "mic-1", name: "Built-in Mic")],
                    outputs: [],
                    microphoneAccess: .allowed,
                    macAccess: 0
                )
            },
            capture: { _, _, _ in DummyCapture() }
        )
        let runTask = Task { await controllerB.run(store: folderB.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where !controllerB.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }
        let startedID = await controllerB.start(calendarMeeting)
        XCTAssertNotNil(startedID)
        XCTAssertNotEqual(startedID, recA)
        let pendingContinuations = try await folderB.db.recordingContinuations()
        XCTAssertTrue(pendingContinuations.isEmpty)
    }

    func testPlaudFirstImportWithStatusNoneDoesNotOverwriteExistingLocalTranscript() async throws {
        let dirA = root.appending(path: "r2-3-a")
        let dirB = root.appending(path: "r2-3-b")
        let dbA = try AppDatabase(url: dirA.appending(path: "since.sqlite"))
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))
        let transferA = SyncMeetingTransfer(database: dbA, store: nil)
        let transferB = SyncMeetingTransfer(database: dbB, store: nil)

        let plaud = try PlaudRecording(
            id: "plaud-shared-99",
            name: "Встреча PLAUD",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 600
        )
        // Mac A has status .none and no transcript; Mac B already has full .ready transcript.
        let noteA = try XCTUnwrap(try dbA.save(recording: plaud, transcript: nil, empty: .notTranscribed))
        XCTAssertEqual(noteA.transcriptStatus, .none)
        let noteB = try XCTUnwrap(try dbB.save(recording: plaud, transcript: "00:00 Анна: Полная расшифровка на Mac B"))
        XCTAssertEqual(noteB.transcriptStatus, .ready)

        let pkgA = try await transferA.exportPackage(noteID: noteA.id, writer: "mac-a", revision: 1)
        _ = try await transferB.importPackage(pkgA)

        let afterB = try XCTUnwrap(try dbB.note(noteB.id))
        XCTAssertEqual(afterB.transcriptStatus, .ready)
        XCTAssertEqual(afterB.transcript, "00:00 Анна: Полная расшифровка на Mac B")
    }

    func testStaleVersionFromEarlierWriterCannotRollBackSummaryAfterWriterHandoff() async throws {
        let dirA = root.appending(path: "r2-4-a")
        let dirB = root.appending(path: "r2-4-b")
        let dirRecv = root.appending(path: "r2-4-recv")
        let dbA = try AppDatabase(url: dirA.appending(path: "since.sqlite"))
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))
        let dbRecv = try AppDatabase(url: dirRecv.appending(path: "since.sqlite"))
        let transferA = SyncMeetingTransfer(database: dbA, store: nil)
        let transferB = SyncMeetingTransfer(database: dbB, store: nil)
        let transferRecv = SyncMeetingTransfer(database: dbRecv, store: nil)

        let plaud = try PlaudRecording(
            id: "plaud-chain-1",
            name: "Цепочка версий",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 300
        )
        let noteA = try XCTUnwrap(try dbA.save(recording: plaud, transcript: "00:00 А: Текст"))
        _ = try await dbA.setSummary(id: noteA.id, markdown: "Итог A1")
        let pkgA1 = try await transferA.exportPackage(noteID: noteA.id, writer: "writer-A", revision: 1)

        _ = try await dbA.setSummary(id: noteA.id, markdown: "Итог A2")
        let pkgA2 = try await transferA.exportPackage(noteID: noteA.id, writer: "writer-A", revision: 2,
                                                      baseRevision: 1, baseWriter: "writer-A")

        // Writer B adopts A2 and produces B3 (base = A2).
        _ = try await transferB.importPackage(pkgA2)
        _ = try await dbB.setSummary(id: noteA.id, markdown: "Итог B3")
        let pkgB3 = try await transferB.exportPackage(noteID: noteA.id, writer: "writer-B", revision: 3,
                                                      baseRevision: 2, baseWriter: "writer-A")

        // Receiver accepts B3, then receives stale A1 -> must NOT roll back to A1!
        let rB3 = try await transferRecv.importPackage(pkgB3)
        XCTAssertEqual(rB3, .applied(noteID: noteA.id))
        let rA1 = try await transferRecv.importPackage(pkgA1)
        XCTAssertEqual(rA1, .unchanged(noteID: noteA.id))
        XCTAssertEqual(try dbRecv.summary(noteA.id)?.body, "Итог B3")
        XCTAssertEqual(try dbRecv.syncMeeting(noteA.id)?.revision, 3)
    }

    func testLateCalendarLinkOnAlreadySyncedRecordingPreservesCalendarSummary() async throws {
        let folderA = try await makeFolder("r2-5-a")
        let folderB = try await makeFolder("r2-5-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        // Rev 1: recording WITHOUT calendar link, WITH a summary.
        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог записи с Mac A")
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        // On Mac B, user opens calendar event and writes a separate summary (Notes left empty).
        let calEvent = CalendarEvent(
            calendarItemExternalID: "cal-late-link",
            occurrenceStart: Date(timeIntervalSince1970: 1_798_538_400),
            calendarID: "cal-work",
            calendarTitle: "Work",
            title: "Поздняя привязка",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            end: Date(timeIntervalSince1970: 1_798_540_200),
            attendees: ["Elena Orlova"],
            participants: [CalendarParticipant(email: "elena@example.test", name: "Elena Orlova", declined: false, organizer: true)]
        )
        let calMeeting = CalendarMeeting(event: calEvent)
        _ = try folderB.db.openMeeting(calMeeting)
        _ = try await folderB.db.setSummary(id: calMeeting.id, markdown: "Локальный итог календаря на Mac B")

        // On Mac A, user links the recording to that calendar event and sends rev 2.
        try await folderA.db.link(noteID: noteID, to: calEvent)
        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        // Both the recording's summary and Mac B's calendar summary are preserved on the linked card!
        let combined = try XCTUnwrap(try folderB.db.summary(noteID)?.body)
        XCTAssertTrue(combined.contains("Локальный итог календаря на Mac B"))
        XCTAssertTrue(combined.contains("Итог записи с Mac A"))
        XCTAssertNil(try folderB.db.summary(calMeeting.id))
    }

    func testTwoContinuationsPreserveBothJoinBoundariesAcrossFolders() async throws {
        let folderA = try await makeFolder("r2-6-a")
        let folderB = try await makeFolder("r2-6-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, run1Key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (1, 0, 3, "Часть один"),
                (1, 3, 6, "Часть два"),
                (1, 6, 9, "Часть три")
            ]
        )
        let part1 = UUID(), part2 = UUID()
        // Simulate 2 continuations: first join on run 1 (publication 1) at 3s, second join on published run 2 (publication 2) at 6s.
        let run2Key = try await folderA.store.createTrial(for: recID, mode: .offline)
        let trialQueue = ProcessingQueue(
            store: folderA.store,
            transcribe: { _, _ in ([], 0) },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 9 * self.sec)!)] },
            voiceNamingEnabled: false
        )
        try await trialQueue.processTrial(run2Key)
        _ = try await folderA.store.publishTrial(run2Key)

        try await folderA.store.disk.db.write { db in
            try db.execute(sql: "INSERT INTO recordingJoins(part, run, offsetUS) VALUES (?, ?, ?)",
                           arguments: [part1.uuidString, run1Key.runID.uuidString, 3 * sec])
            try db.execute(sql: "INSERT INTO recordingJoins(part, run, offsetUS) VALUES (?, ?, ?)",
                           arguments: [part2.uuidString, run2Key.runID.uuidString, 6 * sec])
        }

        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let imported = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(imported, .applied(noteID: noteID))

        let importedOffsets = try await folderB.store.disk.db.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT j.offsetUS FROM recordingJoins j JOIN runs r ON r.id = j.run
                WHERE r.meeting = ? ORDER BY j.offsetUS
                """, arguments: [recID.uuidString])
        }
        XCTAssertEqual(importedOffsets, [3 * sec, 6 * sec])
    }

    // MARK: - Transfer Hardening Regression Tests (Local Edits, Crashes, Resets, Temp Sweep)

    func testContinuedRecordingReprocessingPreservesLocalNamesAndUpdatesTranscript() async throws {
        let folderA = try await makeFolder("s430-ac1-a")
        let folderB = try await makeFolder("s430-ac1-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        // Original 10s recording with two remote speakers.
        let (recID, noteID, run1Key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Начало звонка"),
                (1, 2, 5, "Первая фраза группы"),
                (nil, 5, 6, "Хорошо"),
                (2, 7, 9, "Личная реплика")
            ]
        )
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        // On Mac B, assign local group name to voice 1 and local line name to turn 2, then update transcript.
        let localGroupPerson = try folderB.db.createSpeaker(named: "Ольга Группа")
        let localLinePerson = try folderB.db.createSpeaker(named: "Тимур Реплика")
        let review1B = try await folderB.store.review(run1Key)
        let remoteTurns1 = review1B.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurns1.count, 2)
        try await folderB.store.assign(.new(localGroupPerson.displayName), to: .group(1),
                                       in: run1Key, externalID: localGroupPerson.id.uuidString)
        try await folderB.store.assign(.new(localLinePerson.displayName), to: .turn(remoteTurns1[1].id),
                                       in: run1Key, externalID: localLinePerson.id.uuidString)
        try await refreshTranscript(in: folderB, recordingID: recID)

        // On Mac A, continue the recording with a LONGER 24s segment via real appendRecording and reprocess!
        let part2ID = UUID()
        let part2DurationSec: Int64 = 24
        let part2Frames = Int(part2DurationSec * sec * 3 / 125)
        let part2Writer = try await folderA.store.createRecording(id: part2ID)
        var frame = 0
        while frame < part2Frames {
            let count = min(24_000, part2Frames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await part2Writer.accept([Int16](repeating: 400, count: count), channel: .mic, startUS: startUS)
            _ = try await part2Writer.accept([Int16](repeating: 400, count: count), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await part2Writer.close(endUS: part2DurationSec * sec)
        let originalDuration = try await folderA.store.recording(recID).durationUS
        try await folderA.store.appendRecording(part2ID, to: recID, at: originalDuration)
        try await folderA.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO recordingContinuations(recordingID, noteID, offsetUS, gapUS, completed)
                VALUES (?, ?, ?, ?, 1)
                """, arguments: [part2ID.uuidString, noteID.uuidString, originalDuration, 120 * sec])
        }

        let contQueue = ProcessingQueue(
            store: folderA.store,
            transcribe: { track, _ in
                if track.channel == .mic {
                    return ([
                        TimedWord(text: "Начало звонка", span: Span(0, 2 * self.sec)!),
                        TimedWord(text: "Хорошо", span: Span(5 * self.sec, 6 * self.sec)!)
                    ], 0)
                }
                return ([
                    TimedWord(text: "Первая фраза группы", span: Span(2 * self.sec, 5 * self.sec)!),
                    TimedWord(text: "Личная реплика", span: Span(7 * self.sec, 9 * self.sec)!),
                    TimedWord(text: "Продолжение разговора", span: Span(originalDuration + 2 * self.sec, originalDuration + 20 * self.sec)!)
                ], 0)
            },
            diarize: { _, _, _ in
                [
                    Activity(group: 1, span: Span(2 * self.sec, 5 * self.sec)!),
                    Activity(group: 2, span: Span(7 * self.sec, 9 * self.sec)!),
                    Activity(group: 1, span: Span(originalDuration + 2 * self.sec, originalDuration + 20 * self.sec)!)
                ]
            },
            voiceNamingEnabled: false
        )
        try await contQueue.process(meeting: recID)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        let run2B = try await folderB.store.analysisRun(for: recID)
        XCTAssertNotEqual(run2B.key.runID, run1Key.runID)
        let review2B = try await folderB.store.review(run2B.key)
        let remoteTurns2 = review2B.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurns2.count, 3)
        // Both local group name (even with longer continuation!) and local line name survive!
        XCTAssertEqual(review2B.groupNames[1]?.externalID, localGroupPerson.id.uuidString)
        XCTAssertEqual(review2B.authors[remoteTurns2[1].id]?.externalID, localLinePerson.id.uuidString)
        // Since transcript also has both preserved local speaker names and new continuation words.
        let noteB = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertTrue(noteB.transcript.contains("Ольга Группа"))
        XCTAssertTrue(noteB.transcript.contains("Тимур Реплика"))
        XCTAssertTrue(noteB.transcript.contains("Продолжение разговора"))
    }

    func testCrashAfterAnyStepGivesNewRecordingItsOwnCard() async throws {
        struct CrashAtStep: Error {}
        struct DummyCapture: MeetingCapture {
            func meter() async -> RecordingMeter { RecordingMeter() }
            func pause() async throws {}
            func resume() async throws {}
            func stop() async throws -> StoredRecording { throw MeetingAudioError.unavailable }
        }

        for step in [SyncImportStep.afterRecordingDB, .afterAppDB] {
            let folderA = try await makeFolder("s430-ac2-a-\(step)")
            let folderB = try await makeFolder("s430-ac2-b-\(step)")
            defer { Task { try? await folderA.close(); try? await folderB.close() } }

            let calendarMeeting = makeCalendarMeeting(externalID: "cal-ac2-\(step)", title: "Событие \(step)")
            let (recA, noteA, _) = try await recordAndProcess(
                in: folderA,
                calendarMeeting: calendarMeeting,
                lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
            )
            let pkg = try await folderA.transfer.exportPackage(noteID: noteA, writer: "mac-a", revision: 1)

            do {
                _ = try await folderB.transfer.importPackage(pkg) { current in
                    if current == step { throw CrashAtStep() }
                }
                XCTFail("Expected simulated crash at \(step)")
            } catch is CrashAtStep {}

            let settingsB = RecordingSettings(
                root: folderB.root,
                preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                models: SpeechModels(inspect: { [] }, prepare: { _ in }),
                voiceNamingEnabled: false
            )
            let controllerB = MeetingRecording(
                database: folderB.db,
                settings: settingsB,
                request: {
                    RecordingDevices(
                        microphones: [RecordingDevices.Device(id: 1, uid: "mic-1", name: "Built-in Mic")],
                        outputs: [],
                        microphoneAccess: .allowed,
                        macAccess: 0
                    )
                },
                capture: { _, _, _ in DummyCapture() }
            )
            let runTask = Task { await controllerB.run(store: folderB.store) }
            defer { runTask.cancel() }
            for _ in 0..<200 where !controllerB.canStart {
                try await Task.sleep(for: .milliseconds(10))
            }

            let startedID = await controllerB.start(calendarMeeting)
            let newRecID = try XCTUnwrap(startedID)
            XCTAssertNotEqual(newRecID, recA)
            let pendingContinuations = try await folderB.db.recordingContinuations()
            XCTAssertTrue(pendingContinuations.isEmpty)
            // The new recording got its own card in since.sqlite immediately.
            let newCard = try XCTUnwrap(try folderB.db.note(RecordingNote.id(newRecID)))
            XCTAssertEqual(newCard.plaudID, RecordingNote.source(newRecID))
        }
    }

    func testPlaudEmptyRev2AndLateCalendarLinkPreserveLocalData() async throws {
        // Part A: PLAUD rev 2 with empty transcript must NOT overwrite existing ready transcript.
        let dirA = root.appending(path: "s430-ac3-plaud-a")
        let dirB = root.appending(path: "s430-ac3-plaud-b")
        let dbA = try AppDatabase(url: dirA.appending(path: "since.sqlite"))
        let dbB = try AppDatabase(url: dirB.appending(path: "since.sqlite"))
        let transferA = SyncMeetingTransfer(database: dbA, store: nil)
        let transferB = SyncMeetingTransfer(database: dbB, store: nil)

        let plaud = try PlaudRecording(
            id: "plaud-ac3-keep",
            name: "PLAUD встреча",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 420
        )
        let noteA1 = try XCTUnwrap(try dbA.save(recording: plaud, transcript: "00:00 Ольга: Готовый текст"))
        let pkg1 = try await transferA.exportPackage(noteID: noteA1.id, writer: "mac-a", revision: 1)
        let plaudR1 = try await transferB.importPackage(pkg1)
        XCTAssertEqual(plaudR1, .applied(noteID: noteA1.id))

        // Another Mac sends rev 2 with empty transcript / status .none.
        let dirC = root.appending(path: "s430-ac3-plaud-c")
        let dbC = try AppDatabase(url: dirC.appending(path: "since.sqlite"))
        let transferC = SyncMeetingTransfer(database: dbC, store: nil)
        _ = try XCTUnwrap(try dbC.save(recording: plaud, transcript: nil, empty: .notTranscribed))
        let pkg2 = try await transferC.exportPackage(noteID: noteA1.id, writer: "mac-c", revision: 2,
                                                     baseRevision: 1, baseWriter: "mac-a")
        _ = try await transferB.importPackage(pkg2)
        let plaudAfter = try XCTUnwrap(try dbB.note(noteA1.id))
        XCTAssertEqual(plaudAfter.transcriptStatus, .ready)
        XCTAssertEqual(plaudAfter.transcript, "00:00 Ольга: Готовый текст")

        // Part B: Late calendar link preserves BOTH local calendar title and local calendar summary.
        let folderA = try await makeFolder("s430-ac3-cal-a")
        let folderB = try await makeFolder("s430-ac3-cal-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        let calEvent = CalendarEvent(
            calendarItemExternalID: "cal-ac3-both",
            occurrenceStart: Date(timeIntervalSince1970: 1_798_538_400),
            calendarID: "cal-work",
            calendarTitle: "Work",
            title: "Календарное событие",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            end: Date(timeIntervalSince1970: 1_798_540_200),
            attendees: ["Elena Orlova"],
            participants: [CalendarParticipant(email: "elena@example.test", name: "Elena Orlova", declined: false, organizer: true)]
        )
        let calMeeting = CalendarMeeting(event: calEvent)
        _ = try folderB.db.openMeeting(calMeeting)
        try folderB.db.rename(calMeeting.id, to: "Местное название события B")
        _ = try await folderB.db.setSummary(id: calMeeting.id, markdown: "Местный итог события B")

        try await folderA.db.link(noteID: noteID, to: calEvent)
        try folderA.db.rename(noteID, to: "Название с Mac A")
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог с Mac A")
        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let r2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(r2, .applied(noteID: noteID))

        let cardB = try XCTUnwrap(ResolvedMeetings(snapshot: try folderB.db.meetingSnapshot()).cardsByID[noteID])
        XCTAssertEqual(cardB.title, "Местное название события B")
        XCTAssertEqual(try folderB.db.summary(noteID)?.body, "Местный итог события B")
    }

    func testStaleFileAfterWriterHandoffChangesZeroRowsInBothDatabases() async throws {
        let folderA = try await makeFolder("s430-ac4-a")
        let folderB = try await makeFolder("s430-ac4-b")
        let folderRecv = try await makeFolder("s430-ac4-recv")
        defer { Task { try? await folderA.close(); try? await folderB.close(); try? await folderRecv.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог A1")
        let pkgA1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "writer-A", revision: 1)

        _ = try await folderA.db.setSummary(id: noteID, markdown: "Итог A2")
        let pkgA2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "writer-A", revision: 2,
                                                             baseRevision: 1, baseWriter: "writer-A")

        let pkgB3Import = try await folderB.transfer.importPackage(pkgA2)
        XCTAssertEqual(pkgB3Import, .applied(noteID: noteID))
        _ = try await folderB.db.setSummary(id: noteID, markdown: "Итог B3")
        // Default exportPackage on a received card without local WAVs must NOT mark parts unreadable (Finding 7).
        let pkgB3 = try await folderB.transfer.exportPackage(noteID: noteID, writer: "writer-B", revision: 3,
                                                             baseRevision: 2, baseWriter: "writer-A")

        // Receiver applies A1 -> A2 -> B3.
        let recvA1 = try await folderRecv.transfer.importPackage(pkgA1)
        XCTAssertEqual(recvA1, .applied(noteID: noteID))
        let recvA2 = try await folderRecv.transfer.importPackage(pkgA2)
        XCTAssertEqual(recvA2, .applied(noteID: noteID))
        let recvB3 = try await folderRecv.transfer.importPackage(pkgB3)
        XCTAssertEqual(recvB3, .applied(noteID: noteID))
        let recvRec = try await folderRecv.store.recording(try XCTUnwrap(RecordingNote.recordingID(try XCTUnwrap(folderRecv.db.note(noteID)).plaudID)))
        XCTAssertEqual(recvRec.outcome, .saved)

        let before = try await captureDatabaseSnapshot(of: folderRecv)
        let staleA1 = try await folderRecv.transfer.importPackage(pkgA1)
        XCTAssertEqual(staleA1, .unchanged(noteID: noteID))
        let staleA2 = try await folderRecv.transfer.importPackage(pkgA2)
        XCTAssertEqual(staleA2, .unchanged(noteID: noteID))
        let after = try await captureDatabaseSnapshot(of: folderRecv)
        XCTAssertNil(detectDatabaseWrite(before: before, after: after))
        XCTAssertEqual(try folderRecv.db.summary(noteID)?.body, "Итог B3")
    }

    func testDeletionBlocksReimportAndResetAllowsReimportWithZeroTextLeftBehind() async throws {
        let folderA = try await makeFolder("s430-ac5-a")
        let folderB = try await makeFolder("s430-ac5-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        // Prepare both a Since recording and a PLAUD note with unique secret text.
        let (recID, recNoteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "УникальныйТокенЗаписи"), (1, 3, 6, "СекретныйОтветЗаписи")]
        )
        try folderA.db.rename(recNoteID, to: "СекретноеНазваниеЗаписи")
        _ = try await folderA.db.setSummary(id: recNoteID, markdown: "СекретныйИтогЗаписи")
        let recFile = root.appending(path: "s430-ac5-rec.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: recNoteID, to: recFile, writer: "mac-a", revision: 1)

        let plaud = try PlaudRecording(
            id: "plaud-ac5-secret",
            name: "СекретныйPlaud",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 180
        )
        let savedPlaud = try XCTUnwrap(try folderA.db.save(recording: plaud, transcript: "00:00 A: УникальныйТекстПлауд"))
        try folderA.db.rename(savedPlaud.id, to: "РучноеНазваниеПлауд")
        _ = try await folderA.db.setSummary(id: savedPlaud.id, markdown: "СекретныйИтогПлауд")
        let plaudFile = root.appending(path: "s430-ac5-plaud.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: savedPlaud.id, to: plaudFile, writer: "mac-a", revision: 1)

        let recSecrets = ["УникальныйТокенЗаписи", "СекретныйОтветЗаписи", "СекретноеНазваниеЗаписи", "СекретныйИтогЗаписи"]
        let plaudSecrets = ["УникальныйТекстПлауд", "РучноеНазваниеПлауд", "СекретныйИтогПлауд", "СекретныйPlaud"]

        let settingsB = RecordingSettings(
            root: folderB.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerB = MeetingRecording(database: folderB.db, settings: settingsB)
        let runTask = Task { await controllerB.run(store: folderB.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where !controllerB.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }

        // 1. Import both -> add local card description & note text on receiver -> delete individually ->
        // zero text anywhere (including *_data and raw SQLite/WAL bytes) -> re-import blocked!
        let recFirst = try await folderB.transfer.importFromFile(at: recFile)
        XCTAssertEqual(recFirst, .applied(noteID: recNoteID))
        let plaudFirst = try await folderB.transfer.importFromFile(at: plaudFile)
        XCTAssertEqual(plaudFirst, .applied(noteID: savedPlaud.id))

        try folderB.db.updateCard(recNoteID, description: "ОписаниеКарточкиЗаписи")
        try folderB.db.notesModel.setBody("ЗаметкаКЗаписиУникальная", for: recNoteID)
        try folderB.db.updateCard(savedPlaud.id, description: "ОписаниеКарточкиПлауд")
        try folderB.db.notesModel.setBody("ЗаметкаКПлаудУникальная", for: savedPlaud.id)
        let localCardSecrets = [
            "ОписаниеКарточкиЗаписи", "ЗаметкаКЗаписиУникальная",
            "ОписаниеКарточкиПлауд", "ЗаметкаКПлаудУникальная"
        ]
        let allSecrets = recSecrets + plaudSecrets + localCardSecrets

        try await controllerB.delete(recID)
        let plaudNoteB = try XCTUnwrap(try folderB.db.note(savedPlaud.id))
        try await folderB.db.delete(plaudNoteB)

        let appURLB = try XCTUnwrap(folderB.db.fileURL)
        let recURLB = folderB.store.disk.root.appending(path: "recordings.sqlite")
        let appHitsAfterDelete = try await folderB.db.writer.read { try Self.findForbiddenText(allSecrets, in: $0) }
        let recHitsAfterDelete = try await folderB.store.disk.db.read { try Self.findForbiddenText(recSecrets, in: $0) }
        XCTAssertEqual(appHitsAfterDelete, [])
        XCTAssertEqual(recHitsAfterDelete, [])
        XCTAssertEqual(try Self.findForbiddenBytes(allSecrets, in: appURLB), [])
        XCTAssertEqual(try Self.findForbiddenBytes(recSecrets, in: recURLB), [])

        let recBlocked = try await folderB.transfer.importFromFile(at: recFile)
        XCTAssertEqual(recBlocked, .locallyDeleted(noteID: recNoteID))
        let plaudBlocked = try await folderB.transfer.importFromFile(at: plaudFile)
        XCTAssertEqual(plaudBlocked, .locallyDeleted(noteID: savedPlaud.id))
        XCTAssertNil(try folderB.db.note(recNoteID))
        XCTAssertNil(try folderB.db.note(savedPlaud.id))

        // 2. Full data reset -> zero text anywhere -> BOTH files are accepted again!
        try await controllerB.resetMeetingData()
        let appHitsAfterReset = try await folderB.db.writer.read { try Self.findForbiddenText(allSecrets, in: $0) }
        let recHitsAfterReset = try await folderB.store.disk.db.read { try Self.findForbiddenText(recSecrets, in: $0) }
        XCTAssertEqual(appHitsAfterReset, [])
        XCTAssertEqual(recHitsAfterReset, [])
        XCTAssertEqual(try Self.findForbiddenBytes(allSecrets, in: appURLB), [])
        XCTAssertEqual(try Self.findForbiddenBytes(recSecrets, in: recURLB), [])

        let recReimported = try await folderB.transfer.importFromFile(at: recFile)
        XCTAssertEqual(recReimported, .applied(noteID: recNoteID))
        let plaudReimported = try await folderB.transfer.importFromFile(at: plaudFile)
        XCTAssertEqual(plaudReimported, .applied(noteID: savedPlaud.id))
        XCTAssertEqual(try folderB.db.note(recNoteID)?.title, "СекретноеНазваниеЗаписи")
        XCTAssertEqual(try folderB.db.note(savedPlaud.id)?.title, "РучноеНазваниеПлауд")

        // 3. PLAUD clear (deleteLocalData) -> zero PLAUD text (including *_data & raw bytes) -> PLAUD file accepted again!
        try await folderB.db.deleteLocalData()
        let plaudHitsAfterClear = try await folderB.db.writer.read { try Self.findForbiddenText(plaudSecrets, in: $0) }
        XCTAssertEqual(plaudHitsAfterClear, [])
        XCTAssertEqual(try Self.findForbiddenBytes(plaudSecrets, in: appURLB), [])
        let plaudAfterClear = try await folderB.transfer.importFromFile(at: plaudFile)
        XCTAssertEqual(plaudAfterClear, .applied(noteID: savedPlaud.id))
        XCTAssertEqual(try folderB.db.note(savedPlaud.id)?.title, "РучноеНазваниеПлауд")
    }

    func testOrdinaryDeletionLeavesZeroWordsInFTSShadowTablesAndRawDatabaseBytes() async throws {
        let folder = try await makeFolder("ordinary-delete-fts")
        defer { Task { try? await folder.close() } }

        // Keep an unrelated surviving meeting so all FTS5 indexes remain populated after deletion.
        let keepPlaud = try PlaudRecording(
            id: "plaud-surviving-keep",
            name: "SurvivingBeaconTitle",
            start: Date(timeIntervalSince1970: 1_798_530_000),
            duration: 120
        )
        let keptNote = try XCTUnwrap(try folder.db.save(recording: keepPlaud, transcript: "00:00 A: SurvivingBeaconTranscript"))
        try folder.db.updateCard(keptNote.id, description: "SurvivingBeaconCardDesc")
        try folder.db.notesModel.setBody("SurvivingBeaconBodyText", for: keptNote.id)

        // Ordinary PLAUD meeting (no sync transfer) with unique words across title, manual title,
        // card description, note text, summary, and transcript.
        let plaud = try PlaudRecording(
            id: "plaud-ordinary-del",
            name: "ZirconPlaudOriginalTitle",
            start: Date(timeIntervalSince1970: 1_798_538_400),
            duration: 180
        )
        let plaudNote = try XCTUnwrap(try folder.db.save(recording: plaud, transcript: "00:00 A: CobaltPlaudTranscriptWord"))
        try folder.db.rename(plaudNote.id, to: "AmberPlaudManualTitle")
        try folder.db.updateCard(plaudNote.id, description: "VelvetPlaudCardDescription")
        try folder.db.notesModel.setBody("QuartzPlaudNoteBodyText", for: plaudNote.id)
        _ = try await folder.db.setSummary(id: plaudNote.id, markdown: "TopazPlaudSummaryWord")

        // Ordinary local Since recording (no sync transfer) with unique words across every field.
        let (recID, recNoteID, _) = try await recordAndProcess(
            in: folder,
            lines: [(nil, 0, 2, "OnyxRecordingMicWord"), (1, 3, 6, "JasperRecordingRemoteWord")]
        )
        try folder.db.rename(recNoteID, to: "GarnetRecordingManualTitle")
        try folder.db.updateCard(recNoteID, description: "BerylRecordingCardDescription")
        try folder.db.notesModel.setBody("AgateRecordingNoteBodyText", for: recNoteID)
        _ = try await folder.db.setSummary(id: recNoteID, markdown: "OpalRecordingSummaryWord")

        let plaudWords = [
            "ZirconPlaudOriginalTitle", "CobaltPlaudTranscriptWord", "AmberPlaudManualTitle",
            "VelvetPlaudCardDescription", "QuartzPlaudNoteBodyText", "TopazPlaudSummaryWord"
        ]
        let recWords = [
            "OnyxRecordingMicWord", "JasperRecordingRemoteWord", "GarnetRecordingManualTitle",
            "BerylRecordingCardDescription", "AgateRecordingNoteBodyText", "OpalRecordingSummaryWord"
        ]

        let settings = RecordingSettings(
            root: folder.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controller = MeetingRecording(database: folder.db, settings: settings)
        let runTask = Task { await controller.run(store: folder.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where !controller.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Delete both via ordinary deletion.
        try await folder.db.delete(try XCTUnwrap(try folder.db.note(plaudNote.id)))
        try await controller.delete(recID)

        let appURL = try XCTUnwrap(folder.db.fileURL)
        let recURL = folder.store.disk.root.appending(path: "recordings.sqlite")

        let appHits = try await folder.db.writer.read { try Self.findForbiddenText(plaudWords + recWords, in: $0) }
        let recHits = try await folder.store.disk.db.read { try Self.findForbiddenText(recWords, in: $0) }
        XCTAssertEqual(appHits, [])
        XCTAssertEqual(recHits, [])
        XCTAssertEqual(try Self.findForbiddenBytes(plaudWords + recWords, in: appURL), [])
        XCTAssertEqual(try Self.findForbiddenBytes(recWords, in: recURL), [])

        // Surviving meeting remains searchable across all FTS5 indexes and passes integrity checks.
        XCTAssertEqual(try folder.db.search("SurvivingBeaconTranscript").map(\.id), [keptNote.id])
        XCTAssertEqual(try folder.db.appSearch("SurvivingBeaconBodyText").map(\.id), [keptNote.id])
        XCTAssertEqual(try folder.db.appSearch("SurvivingBeaconCardDesc").map(\.id), [keptNote.id])
        try await folder.db.writer.write { db in
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)")
            try db.execute(sql: "INSERT INTO noteText_fts(noteText_fts) VALUES ('integrity-check')")
            try db.execute(sql: "INSERT INTO noteBodies_fts(noteBodies_fts, rank) VALUES ('integrity-check', 1)")
        }
    }

    func testMigrationFromMainClearsOldTombstonedFTSWordsIncludingSingleSegmentIndex() throws {
        // Case 1: Database from main (v28-sync-meetings) with a surviving meeting and an already-deleted meeting.
        let upgradeDir = root.appending(path: "upgrade-from-main")
        try FileManager.default.createDirectory(at: upgradeDir, withIntermediateDirectories: true)
        let upgradeURL = upgradeDir.appending(path: "since.sqlite")

        let keepID = AppDatabase.noteID(for: "main-keep-1").uuidString
        let delID = AppDatabase.noteID(for: "main-deleted-1").uuidString
        let deletedWords = [
            "LegacyDeletedTitleToken",
            "LegacyDeletedManualToken",
            "LegacyDeletedTranscriptToken",
            "LegacyDeletedCardDescToken",
            "LegacyDeletedBodyToken",
            "LegacyDeletedSummaryToken"
        ]

        let (beforeSurvivingRows, beforeSearchIDs): (([Row], [Row], [Row], [Row]), [String: [UUID]]) = try {
            let pool = try DatabasePool(path: upgradeURL.path)
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA secure_delete=ON")
            }
            try AppDatabase.migrator.migrate(pool, upTo: "v28-sync-meetings")
            try pool.write { db in
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, 'main-keep-1', 'SurvivingMainTitle', '2026-12-20T10:00:00Z', 60, 'ready', 'SurvivingMainTranscript', 'h1');
                    INSERT INTO noteTitles(id, title, seq) VALUES (?, 'SurvivingMainManual', 1);
                    INSERT INTO noteProfiles(id, tileColor, description, descriptionSeq) VALUES (?, 'teal', 'SurvivingMainDesc', 1);
                    INSERT INTO noteBodies(id, body, updatedAt) VALUES (?, 'SurvivingMainBody', '2026-12-20T10:00:00Z');
                    INSERT INTO noteSummaries(id, body, writtenAt) VALUES (?, 'SurvivingMainSummary', '2026-12-20T10:00:00Z');
                    """, arguments: [keepID, keepID, keepID, keepID, keepID])
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, 'main-deleted-1', 'LegacyDeletedTitleToken', '2026-12-21T10:00:00Z', 60, 'ready', 'LegacyDeletedTranscriptToken', 'h2');
                    INSERT INTO noteTitles(id, title, seq) VALUES (?, 'LegacyDeletedManualToken', 2);
                    INSERT INTO noteProfiles(id, tileColor, description, descriptionSeq) VALUES (?, 'blue', 'LegacyDeletedCardDescToken', 2);
                    INSERT INTO noteBodies(id, body, updatedAt) VALUES (?, 'LegacyDeletedBodyToken', '2026-12-21T10:00:00Z');
                    INSERT INTO noteSummaries(id, body, writtenAt) VALUES (?, 'LegacyDeletedSummaryToken', '2026-12-21T10:00:00Z');
                    """, arguments: [delID, delID, delID, delID, delID])
            }
            // Delete the second meeting on the pre-v30 schema (without FTS5 secure-delete).
            try pool.write { db in
                try db.execute(sql: "INSERT INTO deletedPlaudIDs(id, plaudID, deletedAt) VALUES (?, 'main-deleted-1', '2026-12-22T10:00:00Z')",
                               arguments: [delID])
                try db.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [delID])
                try db.execute(sql: "DELETE FROM noteBodies WHERE id = ?", arguments: [delID])
                try db.execute(sql: "DELETE FROM noteProfiles WHERE id = ?", arguments: [delID])
                try db.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [delID])
                try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [delID])
            }
            try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }

            // Confirm the pre-v30 database really retained tombstoned FTS5 words in *_data and raw bytes.
            let preUpgradeHits = try pool.read { try Self.findForbiddenText(deletedWords, in: $0) }
            XCTAssertFalse(preUpgradeHits.isEmpty, "Pre-v30 DB should retain tombstoned words in FTS5 shadow tables")
            XCTAssertFalse(try Self.findForbiddenBytes(deletedWords, in: upgradeURL).isEmpty,
                           "Pre-v30 raw since.sqlite should retain tombstoned FTS5 bytes")

            let rows = try pool.read { db in
                (
                    try Row.fetchAll(db, sql: "SELECT * FROM notes ORDER BY id"),
                    try Row.fetchAll(db, sql: "SELECT * FROM noteTitles ORDER BY id"),
                    try Row.fetchAll(db, sql: "SELECT * FROM noteBodies ORDER BY id"),
                    try Row.fetchAll(db, sql: "SELECT * FROM noteProfiles ORDER BY id")
                )
            }
            let queries = ["SurvivingMainManual", "SurvivingMainTranscript", "SurvivingMainDesc", "SurvivingMainBody", "LegacyDeletedTranscriptToken"]
            let searchBefore: [String: [UUID]] = try pool.read { db in
                var result: [String: [UUID]] = [:]
                for q in queries {
                    let noteRows = try String.fetchAll(db, sql: """
                        SELECT n.id FROM notes n WHERE n.rowid IN (
                            SELECT rowid FROM notes_fts WHERE notes_fts MATCH ?
                            UNION
                            SELECT rowid FROM noteText_fts WHERE noteText_fts MATCH ?
                        ) ORDER BY n.id
                        """, arguments: [q, q])
                    result[q] = noteRows.compactMap(UUID.init(uuidString:))
                }
                return result
            }
            try pool.close()
            return (rows, searchBefore)
        }()

        // Open with current AppDatabase: runs v29-sync-reset + v30-fts-secure-delete + WAL truncation.
        let upgraded = try AppDatabase(url: upgradeURL)
        try upgraded.writer.read { db in
            for table in ["notes_fts", "noteText_fts", "noteBodies_fts"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT v FROM \(table)_config WHERE k = 'secure-delete'"), 1, table)
            }
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM notes ORDER BY id"), beforeSurvivingRows.0)
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM noteTitles ORDER BY id"), beforeSurvivingRows.1)
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM noteBodies ORDER BY id"), beforeSurvivingRows.2)
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM noteProfiles ORDER BY id"), beforeSurvivingRows.3)

            for (query, expectedIDs) in beforeSearchIDs {
                let afterIDs = try String.fetchAll(db, sql: """
                    SELECT n.id FROM notes n WHERE n.rowid IN (
                        SELECT rowid FROM notes_fts WHERE notes_fts MATCH ?
                        UNION
                        SELECT rowid FROM noteText_fts WHERE noteText_fts MATCH ?
                    ) ORDER BY n.id
                    """, arguments: [query, query]).compactMap(UUID.init(uuidString:))
                XCTAssertEqual(afterIDs, expectedIDs, query)
            }
            XCTAssertEqual(try Self.findForbiddenText(deletedWords, in: db), [])
        }
        XCTAssertEqual(try Self.findForbiddenBytes(deletedWords, in: upgradeURL), [])
        XCTAssertEqual(try upgraded.search("SurvivingMainTranscript").map(\.id), [UUID(uuidString: keepID)!])
        XCTAssertEqual(try upgraded.appSearch("SurvivingMainTranscript").map(\.id), [UUID(uuidString: keepID)!])
        XCTAssertEqual(try upgraded.appSearch("SurvivingMainBody").map(\.id), [UUID(uuidString: keepID)!])
        XCTAssertEqual(try upgraded.appSearch("SurvivingMainDesc").map(\.id), [UUID(uuidString: keepID)!])
        XCTAssertTrue(try upgraded.appSearch("LegacyDeletedTranscriptToken").isEmpty)
        XCTAssertTrue(try upgraded.appSearch("LegacyDeletedBodyToken").isEmpty)
        XCTAssertTrue(try upgraded.appSearch("LegacyDeletedCardDescToken").isEmpty)
        try upgraded.writer.write { db in
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)")
            try db.execute(sql: "INSERT INTO noteText_fts(noteText_fts) VALUES ('integrity-check')")
            try db.execute(sql: "INSERT INTO noteBodies_fts(noteBodies_fts, rank) VALUES ('integrity-check', 1)")
        }

        // Case 2: Single-segment FTS5 index (all rows deleted in one transaction, leaving a single
        // tombstoned segment where FTS5 'optimize' would be a no-op, whereas 'rebuild' erases it).
        let singleSegDir = root.appending(path: "upgrade-single-segment")
        try FileManager.default.createDirectory(at: singleSegDir, withIntermediateDirectories: true)
        let singleSegURL = singleSegDir.appending(path: "since.sqlite")
        let singleSegWords = ["SingleSegmentTitleWord", "SingleSegmentTranscriptWord", "SingleSegmentBodyWord", "SingleSegmentDescWord"]
        do {
            let pool = try DatabasePool(path: singleSegURL.path)
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA secure_delete=ON")
            }
            try AppDatabase.migrator.migrate(pool, upTo: "v28-sync-meetings")
            let onlyID = AppDatabase.noteID(for: "single-seg-only").uuidString
            // Insert and delete inside one transaction so FTS5 flushes a single segment containing the tombstone.
            try pool.write { db in
                try db.execute(sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, 'single-seg-only', 'SingleSegmentTitleWord', '2026-12-21T10:00:00Z', 60, 'ready', 'SingleSegmentTranscriptWord', 'h3');
                    INSERT INTO noteProfiles(id, tileColor, description, descriptionSeq) VALUES (?, 'red', 'SingleSegmentDescWord', 1);
                    INSERT INTO noteBodies(id, body, updatedAt) VALUES (?, 'SingleSegmentBodyWord', '2026-12-21T10:00:00Z');
                    """, arguments: [onlyID, onlyID, onlyID])
                try db.execute(sql: "DELETE FROM noteBodies WHERE id = ?", arguments: [onlyID])
                try db.execute(sql: "DELETE FROM noteProfiles WHERE id = ?", arguments: [onlyID])
                try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [onlyID])
            }
            try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }

            // Even with a single FTS segment, pre-v30 leaves the deleted tokens in *_data.
            let preSingleHits = try pool.read { try Self.findForbiddenText(singleSegWords, in: $0) }
            XCTAssertFalse(preSingleHits.isEmpty, "Single-segment pre-v30 DB should retain tombstoned words in *_data")
            try pool.close()
        }

        let upgradedSingle = try AppDatabase(url: singleSegURL)
        let afterSingleHits = try upgradedSingle.writer.read { try Self.findForbiddenText(singleSegWords, in: $0) }
        XCTAssertEqual(afterSingleHits, [])
        XCTAssertEqual(try Self.findForbiddenBytes(singleSegWords, in: singleSegURL), [])
    }

    func testTwoRealContinuationsKeepBothBoundariesSeparateAfterTransfer() async throws {
        let folderA = try await makeFolder("sync-ac6-a")
        let folderB = try await makeFolder("sync-ac6-b")
        let folderControl = try await makeFolder("sync-ac6-ctrl")
        defer { Task { try? await folderA.close(); try? await folderB.close(); try? await folderControl.close() } }

        func writeAudioSegment(id: UUID, seconds: Int64) async throws {
            let w = try await folderA.store.createRecording(id: id)
            for s in 0..<seconds {
                _ = try await w.accept([Int16](repeating: 400, count: 24_000), channel: .mic, startUS: s * self.sec)
                _ = try await w.accept([Int16](repeating: 400, count: 24_000), channel: .remote, startUS: s * self.sec)
            }
            _ = try await w.close(endUS: seconds * self.sec)
        }

        let recID = UUID(), cont1ID = UUID(), cont2ID = UUID()
        let noteID = RecordingNote.id(recID)
        try await writeAudioSegment(id: recID, seconds: 3)
        let q1 = ProcessingQueue(
            store: folderA.store,
            transcribe: { track, _ in
                track.channel == .remote ? ([TimedWord(text: "Первая", span: Span(2 * self.sec, 2_900_000)!)], 0) : ([], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(2 * self.sec, 2_900_000)!)] },
            voiceNamingEnabled: false
        )
        try await q1.process(meeting: recID)
        try await folderA.db.beginRecording(recID, for: nil, at: Date(timeIntervalSince1970: 1_798_538_400), callApp: "Zoom")
        try await folderA.db.attachRecording(recID)
        try await refreshTranscript(in: folderA, recordingID: recID)

        // Transfer rev 1 (before continuations) to Mac B and locally name "Первая" (whole turn).
        let pkg0 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let importedRev0 = try await folderB.transfer.importPackage(pkg0)
        XCTAssertEqual(importedRev0, .applied(noteID: noteID))
        let run0B = try await folderB.store.analysisRun(for: recID)
        let turns0B = try await folderB.store.review(run0B.key).meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(turns0B.map(\.text), ["Первая"])
        let speakerFirst = try folderB.db.createSpeaker(named: "Вера Первая")
        try await folderB.store.assign(.new(speakerFirst.displayName), to: .turn(turns0B[0].id),
                                       in: run0B.key, externalID: speakerFirst.id.uuidString)
        try await refreshTranscript(in: folderB, recordingID: recID)

        // Continuation 1 at 3s. Gap across boundary 1 is only 0.2s (2.9s -> 3.1s, well under 1.5s).
        try await writeAudioSegment(id: cont1ID, seconds: 3)
        let offset1 = try await folderA.store.recording(recID).durationUS
        try await folderA.store.appendRecording(cont1ID, to: recID, at: offset1)
        let q2 = ProcessingQueue(
            store: folderA.store,
            transcribe: { track, _ in
                track.channel == .remote ? ([
                    TimedWord(text: "Первая", span: Span(2 * self.sec, 2_900_000)!),
                    TimedWord(text: "Вторая", span: Span(offset1 + 100_000, offset1 + 2_900_000)!)
                ], 0) : ([], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(2 * self.sec, offset1 + 2_900_000)!)] },
            voiceNamingEnabled: false
        )
        try await q2.process(meeting: recID)
        try await refreshTranscript(in: folderA, recordingID: recID)

        // Transfer rev 2 after continuation 1 to Mac B: "Первая" must stay separate and keep its local name,
        // then locally name "Вторая" before continuation 2 arrives.
        let pkg1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let importedRev1 = try await folderB.transfer.importPackage(pkg1)
        XCTAssertEqual(importedRev1, .applied(noteID: noteID))
        let run1B = try await folderB.store.analysisRun(for: recID)
        let review1B = try await folderB.store.review(run1B.key)
        let turns1B = review1B.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(turns1B.map(\.text), ["Первая", "Вторая"])
        XCTAssertEqual(review1B.authors[turns1B[0].id]?.externalID, speakerFirst.id.uuidString)
        let speakerSecond = try folderB.db.createSpeaker(named: "Глеб Вторая")
        try await folderB.store.assign(.new(speakerSecond.displayName), to: .turn(turns1B[1].id),
                                       in: run1B.key, externalID: speakerSecond.id.uuidString)
        try await refreshTranscript(in: folderB, recordingID: recID)

        // Continuation 2 at 6s (longer 8s segment). Gap across boundary 2 is also only 0.2s (5.9s -> 6.1s),
        // so losing EITHER boundary merges adjacent words into one turn and breaks speaker preservation.
        try await writeAudioSegment(id: cont2ID, seconds: 8)
        let offset2 = try await folderA.store.recording(recID).durationUS
        try await folderA.store.appendRecording(cont2ID, to: recID, at: offset2)
        let q3 = ProcessingQueue(
            store: folderA.store,
            transcribe: { track, _ in
                track.channel == .remote ? ([
                    TimedWord(text: "Первая", span: Span(2 * self.sec, 2_900_000)!),
                    TimedWord(text: "Вторая", span: Span(offset1 + 100_000, offset1 + 2_900_000)!),
                    TimedWord(text: "Третья", span: Span(offset2 + 100_000, offset2 + 7 * self.sec)!)
                ], 0) : ([], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(2 * self.sec, offset2 + 7 * self.sec)!)] },
            voiceNamingEnabled: false
        )
        try await q3.process(meeting: recID)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let pkg = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 3,
                                                           baseRevision: 2, baseWriter: "mac-a")
        let importedAC6 = try await folderB.transfer.importPackage(pkg)
        XCTAssertEqual(importedAC6, .applied(noteID: noteID))

        let runB = try await folderB.store.analysisRun(for: recID)
        let reviewB = try await folderB.store.review(runB.key)
        let remoteTurnsB = reviewB.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurnsB.map(\.text), ["Первая", "Вторая", "Третья"])
        XCTAssertEqual(reviewB.authors[remoteTurnsB[0].id]?.externalID, speakerFirst.id.uuidString)
        XCTAssertEqual(reviewB.authors[remoteTurnsB[1].id]?.externalID, speakerSecond.id.uuidString)
        let transcriptB = try XCTUnwrap(try folderB.db.note(noteID)).transcript
        XCTAssertTrue(transcriptB.contains("Вера Первая"))
        XCTAssertTrue(transcriptB.contains("Глеб Вторая"))
        XCTAssertTrue(transcriptB.contains("Третья"))

        // Fresh third Mac importing rev 2 also keeps all 3 turns separate.
        let folderC = try await makeFolder("sync-ac6-c")
        defer { Task { try? await folderC.close() } }
        let importedC = try await folderC.transfer.importPackage(pkg)
        XCTAssertEqual(importedC, .applied(noteID: noteID))
        let runC = try await folderC.store.analysisRun(for: recID)
        let remoteTurnsC = try await folderC.store.review(runC.key).meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurnsC.map(\.text), ["Первая", "Вторая", "Третья"])

        // Negative control: stripping recordingJoins merges all 3 words into a single turn!
        var strippedContent = try SyncMeetingContent.decompress(try XCTUnwrap(pkg.compressedContent))
        strippedContent.recording?["recordingJoins"] = []
        let (strippedData, strippedSHA) = try strippedContent.compressed()
        var strippedMeta = pkg.metadata
        strippedMeta.contentSHA256 = strippedSHA
        let strippedPkg = SyncMeetingPackage(metadata: strippedMeta, compressedContent: strippedData)
        _ = try await folderControl.transfer.importPackage(strippedPkg)
        let ctrlRun = try await folderControl.store.analysisRun(for: recID)
        let ctrlTurns = try await folderControl.store.review(ctrlRun.key).meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(ctrlTurns.map(\.text), ["Первая Вторая Третья"])
    }

    func testExportCleansUpStaleTempFilesFromInterruptedExport() async throws {
        let folderA = try await makeFolder("sync-ac7-a")
        defer { Task { try? await folderA.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )

        let exportDir = root.appending(path: "exports")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let targetFile = exportDir.appending(path: "meeting.sncm")

        // Stale temp files from crashed exports (legacy UUID format + dead PID format).
        let staleSameTarget = exportDir.appending(path: ".meeting.sncm.\(UUID().uuidString).tmp")
        let staleDeadPID = exportDir.appending(path: ".previous.sncm.sncm-pid999999.\(UUID().uuidString).tmp")
        // Active temp file from live PID, unrelated similarly-named file, and directory must ALL stay untouched!
        let liveOtherTarget = exportDir.appending(path: ".other.sncm.sncm-pid\(getpid()).\(UUID().uuidString).tmp")
        let unrelatedBackupFile = exportDir.appending(path: ".meeting.sncm.backup.tmp")
        let unrelatedArchiveDir = exportDir.appending(path: ".meeting.sncm.archive.tmp")
        try Data("crashed-copy-1".utf8).write(to: staleSameTarget)
        try Data("crashed-copy-2".utf8).write(to: staleDeadPID)
        try Data("live-export".utf8).write(to: liveOtherTarget)
        try Data("keep-me".utf8).write(to: unrelatedBackupFile)
        try FileManager.default.createDirectory(at: unrelatedArchiveDir, withIntermediateDirectories: true)
        try Data("keep-dir-data".utf8).write(to: unrelatedArchiveDir.appending(path: "data.txt"))

        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: targetFile, writer: "mac-a", revision: 1)

        XCTAssertTrue(FileManager.default.fileExists(atPath: targetFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleSameTarget.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDeadPID.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveOtherTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedBackupFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedArchiveDir.appending(path: "data.txt").path))
    }

    func testCrashAfterRecordingDBRetryUpdatesTranscriptAndKeepsNewRemotePersonName() async throws {
        struct CrashAfterStep1: Error {}
        let folderA = try await makeFolder("sync-r1-56-a")
        let folderB = try await makeFolder("sync-r1-56-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (recID, noteID, run1Key) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Старт"), (1, 3, 6, "Первая фраза")]
        )
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let r1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(r1, .applied(noteID: noteID))

        // On Mac B, pre-create newcomer with email-only (empty name), locally name turn 0, and refresh notes.transcript.
        _ = try folderB.db.savePerson(email: "newcomer@example.test", PersonChanges(name: ""))
        let localPerson = try folderB.db.createSpeaker(named: "Дарья Местная")
        let rev1B = try await folderB.store.review(run1Key)
        let turn0 = try XCTUnwrap(rev1B.meeting.turns.first { $0.channel == .remote })
        try await folderB.store.assign(.new(localPerson.displayName), to: .turn(turn0.id),
                                       in: run1Key, externalID: localPerson.id.uuidString)
        try await refreshTranscript(in: folderB, recordingID: recID)

        // On Mac A, continue recording and assign a brand-new person (with email, unknown on Mac B) to the new turn.
        let part2ID = UUID()
        let w = try await folderA.store.createRecording(id: part2ID)
        for s in 0..<8 {
            _ = try await w.accept([Int16](repeating: 400, count: 24_000), channel: .mic, startUS: Int64(s) * self.sec)
            _ = try await w.accept([Int16](repeating: 400, count: 24_000), channel: .remote, startUS: Int64(s) * self.sec)
        }
        _ = try await w.close(endUS: 8 * self.sec)
        let offset = try await folderA.store.recording(recID).durationUS
        try await folderA.store.appendRecording(part2ID, to: recID, at: offset)

        let contQ = ProcessingQueue(
            store: folderA.store,
            transcribe: { track, _ in
                if track.channel == .mic { return ([TimedWord(text: "Старт", span: Span(0, 2 * self.sec)!)], 0) }
                return ([
                    TimedWord(text: "Первая фраза", span: Span(3 * self.sec, 6 * self.sec)!),
                    TimedWord(text: "Реплика новичка", span: Span(offset + 2 * self.sec, offset + 5 * self.sec)!)
                ], 0)
            },
            diarize: { _, _, _ in
                [Activity(group: 1, span: Span(3 * self.sec, 6 * self.sec)!),
                 Activity(group: 2, span: Span(offset + 2 * self.sec, offset + 5 * self.sec)!)]
            },
            voiceNamingEnabled: false
        )
        try await contQ.process(meeting: recID)
        let run2A = try await folderA.store.analysisRun(for: recID)
        let newcomer = try folderA.db.savePerson(email: "newcomer@example.test", PersonChanges(name: "Максим Новый")).person
        let review2A = try await folderA.store.review(run2A.key)
        let turn1A = try XCTUnwrap(review2A.meeting.turns.filter { $0.channel == .remote }.last)
        try await folderA.store.assign(.new(newcomer.displayName), to: .turn(turn1A.id),
                                       in: run2A.key, externalID: newcomer.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev2 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")

        // Crash right after Step 1 (afterRecordingDB), then retry!
        do {
            _ = try await folderB.transfer.importPackage(rev2) { step in
                if step == .afterRecordingDB { throw CrashAfterStep1() }
            }
            XCTFail("Expected simulated crash after Step 1")
        } catch is CrashAfterStep1 {}

        let retryResult = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(retryResult, .applied(noteID: noteID))
        let noteAfter = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertTrue(noteAfter.transcript.contains("Дарья Местная"))
        XCTAssertTrue(noteAfter.transcript.contains("Максим Новый"))
        XCTAssertTrue(noteAfter.transcript.contains("Реплика новичка"))

        // Also test crash-retry in afterRecordingDB when the sole locally-signed utterance changed words.
        let folderC = try await makeFolder("sync-r2-crash-c")
        let folderD = try await makeFolder("sync-r2-crash-d")
        defer { Task { try? await folderC.close(); try? await folderD.close() } }
        let (recC, noteC, runC1) = try await recordAndProcess(
            in: folderC,
            lines: [(nil, 0, 2, "Начало"), (1, 3, 6, "Старая строка")]
        )
        let pkgC1 = try await folderC.transfer.exportPackage(noteID: noteC, writer: "mac-c", revision: 1)
        _ = try await folderD.transfer.importPackage(pkgC1)
        let localD = try folderD.db.createSpeaker(named: "Сергей Локальный")
        let revD1 = try await folderD.store.review(runC1)
        let turnD0 = try XCTUnwrap(revD1.meeting.turns.first { $0.channel == .remote })
        try await folderD.store.assign(.new(localD.displayName), to: .turn(turnD0.id), in: runC1, externalID: localD.id.uuidString)
        try await refreshTranscript(in: folderD, recordingID: recC)

        let trialC = try await folderC.store.createTrial(for: recC, mode: .offline)
        let qC = ProcessingQueue(store: folderC.store, transcribe: { _, _ in ([], 0) },
                                 diarize: { _, _, _ in [Activity(group: 1, span: Span(3 * self.sec, 6 * self.sec)!)] },
                                 voiceNamingEnabled: false)
        try await qC.processTrial(trialC)
        try await folderC.store.disk.db.write { db in
            try db.execute(sql: "UPDATE words SET text='Изменённая строка' WHERE run=? AND channel='remote' AND ordinal=0",
                           arguments: [trialC.runID.uuidString])
            try db.execute(sql: "UPDATE turns SET text='Изменённая строка' WHERE run=? AND channel='remote'",
                           arguments: [trialC.runID.uuidString])
        }
        _ = try await folderC.store.publishTrial(trialC)
        try await refreshTranscript(in: folderC, recordingID: recC)
        let pkgC2 = try await folderC.transfer.exportPackage(noteID: noteC, writer: "mac-c", revision: 2,
                                                             baseRevision: 1, baseWriter: "mac-c")
        do {
            _ = try await folderD.transfer.importPackage(pkgC2) { step in
                if step == .afterRecordingDB { throw CrashAfterStep1() }
            }
            XCTFail("Expected simulated crash")
        } catch is CrashAfterStep1 {}
        let retryD = try await folderD.transfer.importPackage(pkgC2)
        XCTAssertEqual(retryD, .applied(noteID: noteC))
        let noteDAfter = try XCTUnwrap(try folderD.db.note(noteC))
        XCTAssertTrue(noteDAfter.transcript.contains("Изменённая строка"))
        XCTAssertFalse(noteDAfter.transcript.contains("Сергей Локальный"))
    }

    func testFirstReimportOfOwnOlderCopyPreservesPostExportSpeakerAssignment() async throws {
        let folderA = try await makeFolder("sync-r1-8-a")
        defer { Task { try? await folderA.close() } }

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Ответ")]
        )
        let file = root.appending(path: "own-older.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a", revision: 1)

        // User edits speaker assignment locally AFTER export, before ever importing own file.
        let speaker = try folderA.db.createSpeaker(named: "Игорь ПослеЭкспорта")
        let reviewBefore = try await folderA.store.review(key)
        let remoteTurn = try XCTUnwrap(reviewBefore.meeting.turns.first { $0.channel == .remote })
        try await folderA.store.assign(.new(speaker.displayName), to: .turn(remoteTurn.id),
                                       in: key, externalID: speaker.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        _ = try await folderA.transfer.importFromFile(at: file)
        XCTAssertEqual(try folderA.db.syncMeeting(noteID)?.origin, .own)
        let reviewAfter = try await folderA.store.review(key)
        XCTAssertEqual(reviewAfter.authors[remoteTurn.id]?.externalID, speaker.id.uuidString)
        XCTAssertTrue(try XCTUnwrap(try folderA.db.note(noteID)).transcript.contains("Игорь ПослеЭкспорта"))
    }

    func testReimportingOwnFileAllowsActualTrimAndSplit() async throws {
        let folderA = try await makeFolder("s430-ac8-a")
        defer { Task { try? await folderA.close() } }

        let (recID, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Первая часть"),
                (1, 3, 5, "Ответ первой"),
                (nil, 7, 9, "Вторая часть"),
                (1, 10, 12, "Ответ второй")
            ]
        )

        let file = root.appending(path: "own-ac8.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: file, writer: "mac-a", revision: 1)
        // Re-import own file WITHOUT passing localWriter.
        _ = try await folderA.transfer.importFromFile(at: file)

        XCTAssertEqual(try folderA.db.syncMeeting(noteID)?.origin, .own)
        let isReceived: Bool = try await folderA.db.isReceivedSyncMeeting(noteID)
        XCTAssertFalse(isReceived)

        let noteSummary = try XCTUnwrap(try folderA.db.noteSummaries().first { $0.id == noteID })
        let editSource = try await folderA.store.recordingEditSource(recID)
        XCTAssertEqual(
            TrimRules.availability(recording: noteSummary, recordingID: recID, source: .loaded(editSource),
                                   continuing: nil, libraryReady: true, editing: false),
            .available
        )

        let settingsA = RecordingSettings(
            root: folderA.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerA = MeetingRecording(database: folderA.db, settings: settingsA)
        let runTask = Task { await controllerA.run(store: folderA.store) }
        defer { runTask.cancel() }
        for _ in 0..<200 where !controllerA.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Actual trim succeeds on own recording after re-import.
        _ = try await controllerA.editRecording(recID, .trim(.after, at: 13 * sec))
        // Actual split succeeds on own recording after re-import.
        let secondRecID = try await controllerA.editRecording(recID, .split(at: 6 * sec))
        XCTAssertNotEqual(secondRecID, recID)
        XCTAssertNotNil(try folderA.db.note(RecordingNote.id(secondRecID)))
    }

    // MARK: - Transfer Audio Status, Own-Copy Merge, and Concurrent Export Tests

    func testForwardingReceivedCardWithoutAudioDoesNotMarkDamageWhileRealDamagePreserved() async throws {
        let folderA = try await makeFolder("forward-no-audio-a")
        let folderB = try await makeFolder("forward-no-audio-b")
        let folderC = try await makeFolder("forward-no-audio-c")
        defer { Task { try? await folderA.close(); try? await folderB.close(); try? await folderC.close() } }

        // 1. Clean meeting recorded on Mac A, imported on Mac B without local WAVs.
        let (recID, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Начало"), (1, 3, 6, "Ответ")]
        )
        let originalRec = try await folderA.store.recording(recID)
        let expectedPartCounts = Dictionary(uniqueKeysWithValues: originalRec.tracks.map { ($0.channel, $0.parts.count) })

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let importB1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(importB1, .applied(noteID: noteID))

        // Forward from Mac B with NO local meeting folder at all.
        _ = try await folderB.db.setSummary(id: noteID, markdown: "Итог с Mac B без звука")
        let rev2 = try await folderB.transfer.exportPackage(noteID: noteID, writer: "mac-b", revision: 2,
                                                            baseRevision: 1, baseWriter: "mac-a")
        let importC2 = try await folderC.transfer.importPackage(rev2)
        XCTAssertEqual(importC2, .applied(noteID: noteID))
        let recC2 = try await folderC.store.recording(recID)
        XCTAssertEqual(recC2.outcome, .saved)
        for track in recC2.tracks {
            XCTAssertEqual(track.parts.count, expectedPartCounts[track.channel])
            XCTAssertFalse(track.audioGaps.contains { $0.reason == .unreadable })
        }

        // Re-importing Mac B's own forwarded B2 with localWriter="mac-b" must keep origin=.received
        // so exporting B3 to Mac C still does NOT mark undownloaded audio as damaged (Round 1 Finding 3).
        _ = try await folderB.transfer.importPackage(rev2, localWriter: "mac-b")
        XCTAssertEqual(try folderB.db.syncMeeting(noteID)?.origin, .received)

        // Also create Meetings/<id> and register remote packedAudio on Mac B (simulating partial/undownloaded audio),
        // then forward rev 3 -> Mac C still must NOT see any audio marked unreadable!
        try FileManager.default.createDirectory(at: folderB.store.disk.folder(recID), withIntermediateDirectories: true)
        let remoteFrames = originalRec.tracks.first { $0.channel == .remote }?.parts.reduce(Int64(0)) { $0 + Int64($1.sampleCount) } ?? 0
        _ = try await folderB.store.registerRemotePackedAudio(
            recID, channel: .remote, sha256: String(repeating: "a", count: 64), frames: remoteFrames
        )
        _ = try await folderB.db.setSummary(id: noteID, markdown: "Итог с Mac B с нескачанным звуком")
        let rev3 = try await folderB.transfer.exportPackage(noteID: noteID, writer: "mac-b", revision: 3,
                                                            baseRevision: 2, baseWriter: "mac-b")
        let importC3 = try await folderC.transfer.importPackage(rev3)
        XCTAssertEqual(importC3, .applied(noteID: noteID))
        let recC3 = try await folderC.store.recording(recID)
        XCTAssertEqual(recC3.outcome, .saved)
        for track in recC3.tracks {
            XCTAssertEqual(track.parts.count, expectedPartCounts[track.channel])
            XCTAssertFalse(track.audioGaps.contains { $0.reason == .unreadable })
        }

        // Also verify re-import of B2 on a fresh received folder with NO folder & NO packedAudio keeps .received.
        let folderBNoAudio = try await makeFolder("forward-no-audio-b2")
        let folderCNoAudio = try await makeFolder("forward-no-audio-c2")
        defer { Task { try? await folderBNoAudio.close(); try? await folderCNoAudio.close() } }
        _ = try await folderBNoAudio.transfer.importPackage(rev1)
        _ = try await folderBNoAudio.db.setSummary(id: noteID, markdown: "Переслано без папки")
        let b2Fresh = try await folderBNoAudio.transfer.exportPackage(noteID: noteID, writer: "mac-b2", revision: 2,
                                                                      baseRevision: 1, baseWriter: "mac-a")
        _ = try await folderBNoAudio.transfer.importPackage(b2Fresh, localWriter: "mac-b2")
        XCTAssertEqual(try folderBNoAudio.db.syncMeeting(noteID)?.origin, .received)
        let b3Fresh = try await folderBNoAudio.transfer.exportPackage(noteID: noteID, writer: "mac-b2", revision: 3,
                                                                      baseRevision: 2, baseWriter: "mac-b2")
        _ = try await folderCNoAudio.transfer.importPackage(b3Fresh)
        let recCNoAudio = try await folderCNoAudio.store.recording(recID)
        XCTAssertEqual(recCNoAudio.outcome, .saved)
        for track in recCNoAudio.tracks {
            XCTAssertEqual(track.parts.count, expectedPartCounts[track.channel])
            XCTAssertFalse(track.audioGaps.contains { $0.reason == .unreadable })
        }

        // 2. Truly corrupted WAV on Mac A IS marked unreadable on export AND preserved when forwarded through Mac B to Mac C.
        let folderD = try await makeFolder("forward-damaged-d")
        let folderE = try await makeFolder("forward-damaged-e")
        defer { Task { try? await folderD.close(); try? await folderE.close() } }
        let damagedPart = try XCTUnwrap(originalRec.tracks.first { $0.channel == .remote }?.parts.first)
        try Data("corrupt-wav-payload".utf8).write(to: damagedPart.file)

        let damagedRev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 4,
                                                                   baseRevision: 3, baseWriter: "mac-b")
        let importD = try await folderD.transfer.importPackage(damagedRev1)
        XCTAssertEqual(importD, .applied(noteID: noteID))
        let forwardedDamaged = try await folderD.transfer.exportPackage(noteID: noteID, writer: "mac-d", revision: 5,
                                                                        baseRevision: 4, baseWriter: "mac-a")
        let importE = try await folderE.transfer.importPackage(forwardedDamaged)
        XCTAssertEqual(importE, .applied(noteID: noteID))

        let recE = try await folderE.store.recording(recID)
        XCTAssertEqual(recE.outcome, .partial)
        let remoteE = try XCTUnwrap(recE.tracks.first { $0.channel == .remote })
        XCTAssertTrue(remoteE.audioGaps.contains { $0.kind == .loss && $0.reason == .unreadable && $0.span.startUS == damagedPart.startUS })
        XCTAssertFalse(remoteE.parts.contains { $0.number == damagedPart.number })
        let micE = try XCTUnwrap(recE.tracks.first { $0.channel == .mic })
        XCTAssertEqual(micE.parts.count, expectedPartCounts[.mic])
        XCTAssertFalse(micE.audioGaps.contains { $0.reason == .unreadable })
    }

    func testOwnOlderCopyPreservesPostExportNamesAndForeignNewerCopyAppliesUpdates() async throws {
        // Part A: Own meeting with a queued `.pending` syncMeetings row (lastAccepted == nil)
        // must preserve post-export group & line speaker assignments when importing its own older copy.
        let folderA = try await makeFolder("own-copy-pending-a")
        defer { Task { try? await folderA.close() } }

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Начало"),
                (1, 3, 5, "Первая фраза"),
                (nil, 6, 7, "Ага"),
                (2, 8, 10, "Вторая фраза")
            ]
        )
        let ownFile = root.appending(path: "own-pending.sncm")
        _ = try await folderA.transfer.exportToFile(noteID: noteID, to: ownFile, writer: "mac-a", revision: 1)

        // Simulate queued upload record (`origin: .own`, `stage: .pending`, `revision: 0`, `lastAccepted: nil`).
        try await folderA.db.writer.write { db in
            try AppDatabase.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteID,
                accountHash: "",
                origin: .own,
                revision: 0,
                writer: "",
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: "",
                format: SyncMeetingFormat.current,
                minReader: SyncMeetingFormat.current,
                stage: .pending,
                deletedAt: nil,
                lastAccepted: nil,
                sortTime: "",
                updatedAt: AppDatabase.timestamp(Date())
            ), in: db)
        }

        let groupSpeaker = try folderA.db.createSpeaker(named: "Клара Группа")
        let lineSpeaker = try folderA.db.createSpeaker(named: "Роман Строка")
        let revBefore = try await folderA.store.review(key)
        let remoteTurns = revBefore.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurns.count, 2)
        try await folderA.store.assign(.new(groupSpeaker.displayName), to: .group(1),
                                       in: key, externalID: groupSpeaker.id.uuidString)
        try await folderA.store.assign(.new(lineSpeaker.displayName), to: .turn(remoteTurns[1].id),
                                       in: key, externalID: lineSpeaker.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        _ = try await folderA.transfer.importFromFile(at: ownFile, localWriter: "mac-a")
        XCTAssertEqual(try folderA.db.syncMeeting(noteID)?.origin, .own)
        let revAfter = try await folderA.store.review(key)
        XCTAssertEqual(revAfter.groupNames[1]?.externalID, groupSpeaker.id.uuidString)
        XCTAssertEqual(revAfter.authors[remoteTurns[1].id]?.externalID, lineSpeaker.id.uuidString)
        let transcriptAfter = try XCTUnwrap(try folderA.db.note(noteID)).transcript
        XCTAssertTrue(transcriptAfter.contains("Клара Группа"))
        XCTAssertTrue(transcriptAfter.contains("Роман Строка"))

        // Part B (main risk): Importing a FOREIGN newer copy from Mac B onto Mac A (even when Mac A
        // has no `lastAccepted` yet) MUST apply Mac B's newer speaker edits while keeping `origin == .own`.
        let folderOwn = try await makeFolder("own-copy-foreign-own")
        let folderPeer = try await makeFolder("own-copy-foreign-peer")
        defer { Task { try? await folderOwn.close(); try? await folderPeer.close() } }

        let (ownRecID, ownNoteID, ownKey) = try await recordAndProcess(
            in: folderOwn,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Реплика партнёра")]
        )
        let rev1 = try await folderOwn.transfer.exportPackage(noteID: ownNoteID, writer: "mac-a", revision: 1)
        let peerImport = try await folderPeer.transfer.importPackage(rev1)
        XCTAssertEqual(peerImport, .applied(noteID: ownNoteID))

        let peerSpeaker = try folderPeer.db.createSpeaker(named: "Борис Сосед")
        try await folderPeer.store.assign(.new(peerSpeaker.displayName), to: .group(1),
                                          in: ownKey, externalID: peerSpeaker.id.uuidString)
        try await refreshTranscript(in: folderPeer, recordingID: ownRecID)
        let rev2FromPeer = try await folderPeer.transfer.exportPackage(noteID: ownNoteID, writer: "mac-b", revision: 2,
                                                                       baseRevision: 1, baseWriter: "mac-a")

        let ownImport = try await folderOwn.transfer.importPackage(rev2FromPeer, localWriter: "mac-a")
        XCTAssertEqual(ownImport, .applied(noteID: ownNoteID))
        XCTAssertEqual(try folderOwn.db.syncMeeting(ownNoteID)?.origin, .own)
        let ownRevAfter = try await folderOwn.store.review(ownKey)
        XCTAssertEqual(ownRevAfter.groupNames[1]?.name, "Борис Сосед")
        XCTAssertTrue(try XCTUnwrap(try folderOwn.db.note(ownNoteID)).transcript.contains("Борис Сосед"))

        // Part C (Round 1 Finding 1): First reverse import of summary-only B2 on Mac A must NOT erase
        // speaker names assigned on Mac A after exporting A1 (even with localWriter="mac-a" and lastAccepted=nil).
        let folderOwnC = try await makeFolder("own-copy-summary-own")
        let folderPeerC = try await makeFolder("own-copy-summary-peer")
        defer { Task { try? await folderOwnC.close(); try? await folderPeerC.close() } }
        let (recC, noteC, keyC) = try await recordAndProcess(
            in: folderOwnC,
            lines: [(nil, 0, 2, "Старт"), (1, 3, 6, "Фраза")]
        )
        let revC1 = try await folderOwnC.transfer.exportPackage(noteID: noteC, writer: "mac-a", revision: 1)
        _ = try await folderPeerC.transfer.importPackage(revC1)
        _ = try await folderPeerC.db.setSummary(id: noteC, markdown: "Итог от Mac B")
        let revC2SummaryOnly = try await folderPeerC.transfer.exportPackage(noteID: noteC, writer: "mac-b", revision: 2,
                                                                            baseRevision: 1, baseWriter: "mac-a")

        let localCSpeaker = try folderOwnC.db.createSpeaker(named: "Вера Локальная")
        try await folderOwnC.store.assign(.new(localCSpeaker.displayName), to: .group(1),
                                          in: keyC, externalID: localCSpeaker.id.uuidString)
        try await refreshTranscript(in: folderOwnC, recordingID: recC)

        _ = try await folderOwnC.transfer.importPackage(revC2SummaryOnly, localWriter: "mac-a")
        let revCAfter = try await folderOwnC.store.review(keyC)
        XCTAssertEqual(revCAfter.groupNames[1]?.externalID, localCSpeaker.id.uuidString)
        XCTAssertTrue(try XCTUnwrap(try folderOwnC.db.note(noteC)).transcript.contains("Вера Локальная"))
        XCTAssertEqual(try folderOwnC.db.summary(noteC)?.body, "Итог от Mac B")

        // Part D (Round 1 Finding 2 + Finding 4): Two consecutive foreign versions B2 -> B3 (baseWriter == writer == "mac-b")
        // imported on Mac A WITHOUT localWriter (with pending row & lastAccepted=nil) MUST apply B3's speaker name,
        // AND crashing after afterRecordingDB + retrying must still update notes.transcript with the new name!
        struct CrashAfterRec: Error {}
        let folderOwnD = try await makeFolder("own-copy-retry-own")
        let folderPeerD = try await makeFolder("own-copy-retry-peer")
        defer { Task { try? await folderOwnD.close(); try? await folderPeerD.close() } }
        let (recD, noteD, keyD) = try await recordAndProcess(
            in: folderOwnD,
            lines: [(nil, 0, 2, "Старт"), (1, 3, 6, "Фраза D")]
        )
        let revD1 = try await folderOwnD.transfer.exportPackage(noteID: noteD, writer: "mac-a", revision: 1)
        try await folderOwnD.db.writer.write { db in
            try AppDatabase.saveSyncMeeting(SyncMeetingRecord(
                noteID: noteD, accountHash: "", origin: .own, revision: 0, writer: "",
                baseRevision: nil, baseWriter: nil, contentSHA256: "",
                format: SyncMeetingFormat.current, minReader: SyncMeetingFormat.current,
                stage: .pending, deletedAt: nil, lastAccepted: nil, sortTime: "",
                updatedAt: AppDatabase.timestamp(Date())
            ), in: db)
        }
        _ = try await folderPeerD.transfer.importPackage(revD1)
        _ = try await folderPeerD.db.setSummary(id: noteD, markdown: "B2 итог")
        _ = try await folderPeerD.transfer.exportPackage(noteID: noteD, writer: "mac-b", revision: 2,
                                                         baseRevision: 1, baseWriter: "mac-a")
        let speakerD = try folderPeerD.db.createSpeaker(named: "Денис ВтораяВерсия")
        try await folderPeerD.store.assign(.new(speakerD.displayName), to: .group(1),
                                           in: keyD, externalID: speakerD.id.uuidString)
        try await refreshTranscript(in: folderPeerD, recordingID: recD)
        let revD3 = try await folderPeerD.transfer.exportPackage(noteID: noteD, writer: "mac-b", revision: 3,
                                                                 baseRevision: 2, baseWriter: "mac-b")

        // Simulate crash after afterRecordingDB on first import (without localWriter), then retry.
        do {
            _ = try await folderOwnD.transfer.importPackage(revD3) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash after afterRecordingDB")
        } catch is CrashAfterRec {}
        let retryD3 = try await folderOwnD.transfer.importPackage(revD3)
        XCTAssertEqual(retryD3, .applied(noteID: noteD))
        XCTAssertEqual(try folderOwnD.db.syncMeeting(noteD)?.origin, .own)
        let revDAfter = try await folderOwnD.store.review(keyD)
        XCTAssertEqual(revDAfter.groupNames[1]?.name, "Денис ВтораяВерсия")
        XCTAssertTrue(try XCTUnwrap(try folderOwnD.db.note(noteD)).transcript.contains("Денис ВтораяВерсия"))
    }

    func testConcurrentExportsToSameFileProduceCompleteReadablePackage() async throws {
        let folderA = try await makeFolder("concurrent-export-a")
        let folderB = try await makeFolder("concurrent-export-b")
        let folderVerify = try await makeFolder("concurrent-export-verify")
        defer { Task { try? await folderA.close(); try? await folderB.close(); try? await folderVerify.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Первая реплика"), (1, 3, 6, "Вторая реплика")]
        )
        _ = try await folderA.db.setSummary(id: noteID, markdown: String(repeating: "Итог версии A. ", count: 200))
        let pkgA = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)

        _ = try await folderB.transfer.importPackage(pkgA)
        _ = try await folderB.db.setSummary(id: noteID, markdown: String(repeating: "Итог версии B. ", count: 250))

        let exportDir = root.appending(path: "concurrent-exports")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let symlinkDir = root.appending(path: "concurrent-exports-link")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: exportDir)

        let targetReal = exportDir.appending(path: "shared.sncm")
        let targetViaLink = symlinkDir.appending(path: "shared.sncm")

        for round in 1...12 {
            let revA = Int64(round * 2 - 1)
            let revB = Int64(round * 2)
            let transferA = folderA.transfer
            let transferB = folderB.transfer

            let exported = try await withThrowingTaskGroup(of: SyncMeetingPackage.self) { group in
                group.addTask {
                    try await transferA.exportToFile(noteID: noteID, to: targetReal, writer: "mac-a", revision: revA)
                }
                group.addTask {
                    try await transferB.exportToFile(noteID: noteID, to: targetViaLink, writer: "mac-b", revision: revB,
                                                     baseRevision: 1, baseWriter: "mac-a")
                }
                var results: [SyncMeetingPackage] = []
                for try await pkg in group {
                    results.append(pkg)
                }
                return results
            }
            XCTAssertEqual(exported.count, 2)

            let readBack = try SyncMeetingPackage.read(from: targetReal)
            XCTAssertTrue(exported.contains(readBack), "Round \(round): file must match one complete exported package")
            let decompressed = try SyncMeetingContent.decompress(
                try XCTUnwrap(readBack.compressedContent),
                expectedSHA256: readBack.metadata.contentSHA256
            )
            XCTAssertEqual(decompressed.app["notes"]?.count, 1)

            let leftoverTemps = try FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasSuffix(".tmp") }
            XCTAssertEqual(leftoverTemps, [])
        }

        // The final file must also import cleanly end-to-end into a fresh folder.
        let imported = try await folderVerify.transfer.importFromFile(at: targetReal)
        XCTAssertEqual(imported, .applied(noteID: noteID))
    }

    func testReadRejectsOversizedSparseFileWithoutLoadingContentsAndReadsNormalFile() async throws {
        let folderA = try await makeFolder("size-limit-a")
        let folderB = try await makeFolder("size-limit-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let (_, noteID, _) = try await recordAndProcess(
            in: folderA,
            lines: [(nil, 0, 2, "Привет"), (1, 3, 6, "Обычный пакет")]
        )

        // Normal file reads and imports as before.
        let normalFile = root.appending(path: "normal.sncm")
        let exported = try await folderA.transfer.exportToFile(noteID: noteID, to: normalFile, writer: "mac-a", revision: 1)
        let readNormal = try SyncMeetingPackage.read(from: normalFile)
        XCTAssertEqual(readNormal, exported)
        let importedNormal = try await folderB.transfer.importFromFile(at: normalFile)
        XCTAssertEqual(importedNormal, .applied(noteID: noteID))

        // Sparse file 1 byte over the derived limit, with a valid SNCM header so only an upfront
        // size check rejects it before loading the body into memory.
        let validEnvelopePrefix = try SyncMeetingPackage.tombstone(
            noteID: noteID, revision: 2, writer: "mac-a", baseRevision: 1, baseWriter: "mac-a"
        ).encodeFileData()
        let limitOverByOne = Int64(SyncMeetingPackage.maxFileLength) + 1
        let boundarySparse = root.appending(path: "boundary-oversized.sncm")
        try validEnvelopePrefix.write(to: boundarySparse)
        let boundaryFD = open(boundarySparse.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(boundaryFD, 0)
        XCTAssertEqual(ftruncate(boundaryFD, limitOverByOne), 0)
        close(boundaryFD)

        do {
            _ = try SyncMeetingPackage.read(from: boundarySparse)
            XCTFail("Expected oversized file (limit + 1) to be rejected with invalidPackage")
            return
        } catch let error as SyncTransferError {
            guard case .invalidPackage = error else {
                XCTFail("Expected SyncTransferError.invalidPackage, got \(error)")
                return
            }
        }

        // Non-regular paths (such as a directory) are rejected cleanly with invalidPackage.
        let dirPath = root.appending(path: "not-a-file.sncm")
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        do {
            _ = try SyncMeetingPackage.read(from: dirPath)
            XCTFail("Expected directory path to be rejected")
        } catch let error as SyncTransferError {
            guard case .invalidPackage = error else {
                XCTFail("Expected SyncTransferError.invalidPackage, got \(error)")
                return
            }
        }

        // Multi-gigabyte sparse file (4 GiB, zero data blocks allocated) must fail immediately
        // without reading its contents into memory.
        let hugeSparse = root.appending(path: "huge-sparse.sncm")
        let hugeFD = open(hugeSparse.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(hugeFD, 0)
        let fourGiB: Int64 = 4 * 1024 * 1024 * 1024
        XCTAssertEqual(ftruncate(hugeFD, fourGiB), 0)
        var st = stat()
        XCTAssertEqual(fstat(hugeFD, &st), 0)
        XCTAssertEqual(st.st_size, fourGiB)
        XCTAssertEqual(st.st_blocks, 0)
        close(hugeFD)

        let started = ContinuousClock.now
        do {
            _ = try SyncMeetingPackage.read(from: hugeSparse)
            XCTFail("Expected 4 GiB sparse file to be rejected")
        } catch let error as SyncTransferError {
            guard case .invalidPackage = error else {
                XCTFail("Expected SyncTransferError.invalidPackage, got \(error)")
                return
            }
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(elapsed, .seconds(1), "Oversized sparse file must be rejected without reading contents")

        do {
            _ = try await folderB.transfer.importFromFile(at: hugeSparse)
            XCTFail("Expected importFromFile to reject oversized sparse file")
        } catch let error as SyncTransferError {
            guard case .invalidPackage = error else {
                XCTFail("Expected SyncTransferError.invalidPackage, got \(error)")
                return
            }
        }
    }

    func testFirstReverseImportCrashAfterRecordingDBRetryMatchesCleanImportAndSearch() async throws {
        struct CrashAfterRec: Error {}

        let recID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_798_538_400)
        let fixedNow = Date(timeIntervalSince1970: 1_798_541_000)
        let lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)] = [
            (nil, 0, 2, "Начало звонка"),
            (1, 3, 6, "Первая реплика партнёра"),
            (nil, 7, 9, "Понял"),
            (2, 11, 15, "Вторая реплика гостя")
        ]

        let folderSeed = try await makeFolder("rev-crash-seed")
        let (_, noteID, keySeed) = try await recordAndProcess(
            in: folderSeed, recordingID: recID, startedAt: startedAt, lines: lines
        )
        let rev1 = try await folderSeed.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        try await folderSeed.close()

        // Clone the exact origin folder (same runID, recordings.sqlite, since.sqlite, and WAV files)
        // so clean import and crash-retry start from bit-for-bit identical origin state.
        let cleanDir = root.appending(path: "rev-crash-clean")
        let crashDir = root.appending(path: "rev-crash-retry")
        try FileManager.default.copyItem(at: folderSeed.root, to: cleanDir)
        try FileManager.default.copyItem(at: folderSeed.root, to: crashDir)

        let cleanDB = try AppDatabase(url: cleanDir.appending(path: "since.sqlite"))
        let cleanStore = try await MeetingStore.open(in: EngineDirectory(root: cleanDir.appending(path: "Recordings")))
        let folderClean = FolderRig(root: cleanDir, db: cleanDB, store: cleanStore,
                                    transfer: SyncMeetingTransfer(database: cleanDB, store: cleanStore))

        let crashDB = try AppDatabase(url: crashDir.appending(path: "since.sqlite"))
        let crashStore = try await MeetingStore.open(in: EngineDirectory(root: crashDir.appending(path: "Recordings")))
        let folderCrash = FolderRig(root: crashDir, db: crashDB, store: crashStore,
                                    transfer: SyncMeetingTransfer(database: crashDB, store: crashStore))

        let folderPeer = try await makeFolder("rev-crash-peer")
        defer {
            Task {
                try? await folderClean.close()
                try? await folderCrash.close()
                try? await folderPeer.close()
            }
        }
        let keyClean = keySeed

        // Import rev1 into peer Mac B, assign both a named speaker and an email-only person, and export rev2.
        let peerImport = try await folderPeer.transfer.importPackage(rev1, now: fixedNow)
        XCTAssertEqual(peerImport, .applied(noteID: noteID))

        let peerRun = try await folderPeer.store.analysisRun(for: recID)
        let namedSpeaker = try folderPeer.db.createSpeaker(named: "Борис Сосед")
        let emailOnlyPerson = try folderPeer.db.savePerson(email: "guest@example.test", PersonChanges(name: "")).person
        let peerReview = try await folderPeer.store.review(peerRun.key)
        let remoteTurns = peerReview.meeting.turns.filter { $0.channel == .remote }
        XCTAssertEqual(remoteTurns.count, 2)
        try await folderPeer.store.assign(.new(namedSpeaker.displayName), to: .group(1),
                                          in: peerRun.key, externalID: namedSpeaker.id.uuidString)
        try await folderPeer.store.assign(.new(emailOnlyPerson.displayName), to: .turn(remoteTurns[1].id),
                                          in: peerRun.key, externalID: emailOnlyPerson.id.uuidString)
        try await refreshTranscript(in: folderPeer, recordingID: recID)
        let rev2 = try await folderPeer.transfer.exportPackage(
            noteID: noteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        // Reference clean first reverse import on Mac A.
        let cleanResult = try await folderClean.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(cleanResult, .applied(noteID: noteID))

        // Interrupted first reverse import on Mac A: crashes right after writing recordings.sqlite.
        do {
            _ = try await folderCrash.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash after recording DB")
        } catch is CrashAfterRec {}
        XCTAssertNil(try folderCrash.db.syncMeeting(noteID))
        XCTAssertFalse(try XCTUnwrap(try folderCrash.db.note(noteID)).transcript.contains("Борис Сосед"))

        // Retry after crash must yield the exact same card text, names, search hits, and sync state as clean import.
        let retryResult = try await folderCrash.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(retryResult, .applied(noteID: noteID))

        let cleanNote = try XCTUnwrap(try folderClean.db.note(noteID))
        let crashNote = try XCTUnwrap(try folderCrash.db.note(noteID))
        XCTAssertEqual(crashNote, cleanNote)
        XCTAssertEqual(crashNote.transcript, cleanNote.transcript)
        XCTAssertTrue(crashNote.transcript.contains("Борис Сосед"))
        XCTAssertTrue(crashNote.transcript.contains("guest@example.test"))

        XCTAssertEqual(try folderCrash.db.syncMeeting(noteID), try folderClean.db.syncMeeting(noteID))
        XCTAssertEqual(try folderCrash.db.syncMeeting(noteID)?.origin, .own)

        let crashRun = try await folderCrash.store.analysisRun(for: recID)
        let cleanReviewAfter = try await folderClean.store.review(keyClean)
        let crashReviewAfter = try await folderCrash.store.review(crashRun.key)
        XCTAssertEqual(crashReviewAfter.groupNames[1]?.name, "Борис Сосед")
        XCTAssertEqual(crashReviewAfter.groupNames[1]?.externalID, cleanReviewAfter.groupNames[1]?.externalID)
        XCTAssertEqual(crashReviewAfter.meeting.turns.map(crashReviewAfter.author),
                       cleanReviewAfter.meeting.turns.map(cleanReviewAfter.author))

        // Full-text search reflects the assigned names after retry.
        XCTAssertEqual(try folderClean.db.search("Борис").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.search("Борис").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.appSearch("Борис").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.search("guest").map(\.id), [noteID])

        // Local edits made before first reverse import remain preserved across crash + retry.
        let folderLocal = try await makeFolder("rev-crash-local-preserve")
        let folderPeerSummary = try await makeFolder("rev-crash-peer-summary")
        defer { Task { try? await folderLocal.close(); try? await folderPeerSummary.close() } }
        let (localRecID, localNoteID, localKey) = try await recordAndProcess(
            in: folderLocal, lines: [(nil, 0, 2, "Старт"), (1, 3, 6, "Фраза")]
        )
        let localRev1 = try await folderLocal.transfer.exportPackage(noteID: localNoteID, writer: "mac-a", revision: 1)
        _ = try await folderPeerSummary.transfer.importPackage(localRev1, now: fixedNow)
        _ = try await folderPeerSummary.db.setSummary(id: localNoteID, markdown: "Итог с другого Mac")
        let summaryOnlyRev2 = try await folderPeerSummary.transfer.exportPackage(
            noteID: localNoteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        let localSpeaker = try folderLocal.db.createSpeaker(named: "Вера Местная")
        try await folderLocal.store.assign(.new(localSpeaker.displayName), to: .group(1),
                                           in: localKey, externalID: localSpeaker.id.uuidString)
        try await refreshTranscript(in: folderLocal, recordingID: localRecID)
        try folderLocal.db.rename(localNoteID, to: "Местное название")

        do {
            _ = try await folderLocal.transfer.importPackage(summaryOnlyRev2, localWriter: "mac-a", now: fixedNow) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash after recording DB")
        } catch is CrashAfterRec {}
        let retryLocal = try await folderLocal.transfer.importPackage(summaryOnlyRev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(retryLocal, .applied(noteID: localNoteID))

        let localNoteAfter = try XCTUnwrap(try folderLocal.db.note(localNoteID))
        XCTAssertEqual(localNoteAfter.title, "Местное название")
        XCTAssertTrue(localNoteAfter.transcript.contains("Вера Местная"))
        XCTAssertEqual(try folderLocal.db.summary(localNoteID)?.body, "Итог с другого Mac")
        XCTAssertEqual(try folderLocal.db.search("Вера").map(\.id), [localNoteID])
    }

    func testFirstReverseImportMergesDifferentVoicesAcrossRecordingCardSearchAndCrashRetry() async throws {
        struct CrashAfterRec: Error {}

        let recID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_798_538_400)
        let fixedNow = Date(timeIntervalSince1970: 1_798_542_000)
        let lines: [(voice: Int?, startSec: Int64, endSec: Int64, text: String)] = [
            (nil, 0, 2, "Начало звонка"),
            (1, 3, 6, "Реплика первого голоса"),
            (nil, 7, 9, "Понял"),
            (2, 11, 15, "Реплика второго голоса")
        ]

        // Seed Mac A with two unnamed voices and export rev1.
        let folderSeed = try await makeFolder("merge-voices-seed")
        let (_, noteID, key) = try await recordAndProcess(
            in: folderSeed, recordingID: recID, startedAt: startedAt, lines: lines
        )
        let rev1 = try await folderSeed.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)

        // Mac A signs voice 1 BEFORE first reverse import.
        let speakerAnna = try folderSeed.db.createSpeaker(named: "Алина Первая")
        try await folderSeed.store.assign(.new(speakerAnna.displayName), to: .group(1),
                                          in: key, externalID: speakerAnna.id.uuidString)
        try await refreshTranscript(in: folderSeed, recordingID: recID)
        try await folderSeed.close()

        // Clone Mac A so clean import and crash-retry start from bit-for-bit identical state.
        let cleanDir = root.appending(path: "merge-voices-clean")
        let crashDir = root.appending(path: "merge-voices-crash")
        try FileManager.default.copyItem(at: folderSeed.root, to: cleanDir)
        try FileManager.default.copyItem(at: folderSeed.root, to: crashDir)

        let cleanDB = try AppDatabase(url: cleanDir.appending(path: "since.sqlite"))
        let cleanStore = try await MeetingStore.open(in: EngineDirectory(root: cleanDir.appending(path: "Recordings")))
        let folderClean = FolderRig(root: cleanDir, db: cleanDB, store: cleanStore,
                                    transfer: SyncMeetingTransfer(database: cleanDB, store: cleanStore))

        let crashDB = try AppDatabase(url: crashDir.appending(path: "since.sqlite"))
        let crashStore = try await MeetingStore.open(in: EngineDirectory(root: crashDir.appending(path: "Recordings")))
        let folderCrash = FolderRig(root: crashDir, db: crashDB, store: crashStore,
                                    transfer: SyncMeetingTransfer(database: crashDB, store: crashStore))

        // Mac B imports rev1, signs voice 2, and exports rev2.
        let folderPeer = try await makeFolder("merge-voices-peer")
        defer {
            Task {
                try? await folderClean.close()
                try? await folderCrash.close()
                try? await folderPeer.close()
            }
        }
        let peerImport = try await folderPeer.transfer.importPackage(rev1, now: fixedNow)
        XCTAssertEqual(peerImport, .applied(noteID: noteID))
        let speakerBoris = try folderPeer.db.createSpeaker(named: "Богдан Второй")
        try await folderPeer.store.assign(.new(speakerBoris.displayName), to: .group(2),
                                          in: key, externalID: speakerBoris.id.uuidString)
        try await refreshTranscript(in: folderPeer, recordingID: recID)
        let rev2 = try await folderPeer.transfer.exportPackage(
            noteID: noteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        // 1. Clean first reverse import on Mac A: BOTH names appear in recording, card, and search.
        let cleanResult = try await folderClean.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(cleanResult, .applied(noteID: noteID))

        let cleanReview = try await folderClean.store.review(key)
        XCTAssertEqual(cleanReview.groupNames[1]?.externalID, speakerAnna.id.uuidString)
        XCTAssertEqual(cleanReview.groupNames[2]?.externalID, speakerBoris.id.uuidString)
        XCTAssertEqual(cleanReview.groupNames[1]?.name, "Алина Первая")
        XCTAssertEqual(cleanReview.groupNames[2]?.name, "Богдан Второй")

        let cleanNote = try XCTUnwrap(try folderClean.db.note(noteID))
        XCTAssertTrue(cleanNote.transcript.contains("Алина Первая"))
        XCTAssertTrue(cleanNote.transcript.contains("Богдан Второй"))
        XCTAssertEqual(try folderClean.db.search("Алина").map(\.id), [noteID])
        XCTAssertEqual(try folderClean.db.search("Богдан").map(\.id), [noteID])
        XCTAssertEqual(try folderClean.db.appSearch("Алина").map(\.id), [noteID])
        XCTAssertEqual(try folderClean.db.appSearch("Богдан").map(\.id), [noteID])
        XCTAssertEqual(try folderClean.db.syncMeeting(noteID)?.origin, .own)

        // 2. Interrupted right after recording DB write, then retried -> identical result.
        do {
            _ = try await folderCrash.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash after recording DB")
        } catch is CrashAfterRec {}
        XCTAssertNil(try folderCrash.db.syncMeeting(noteID))
        XCTAssertFalse(try XCTUnwrap(try folderCrash.db.note(noteID)).transcript.contains("Богдан Второй"))

        let retryResult = try await folderCrash.transfer.importPackage(rev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(retryResult, .applied(noteID: noteID))

        let crashNote = try XCTUnwrap(try folderCrash.db.note(noteID))
        XCTAssertEqual(crashNote, cleanNote)
        XCTAssertEqual(try folderCrash.db.syncMeeting(noteID), try folderClean.db.syncMeeting(noteID))
        let crashReview = try await folderCrash.store.review(key)
        XCTAssertEqual(crashReview.groupNames[1]?.externalID, speakerAnna.id.uuidString)
        XCTAssertEqual(crashReview.groupNames[2]?.externalID, speakerBoris.id.uuidString)
        XCTAssertEqual(crashReview.meeting.turns.map(crashReview.author),
                       cleanReview.meeting.turns.map(cleanReview.author))
        XCTAssertEqual(try folderCrash.db.search("Алина").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.search("Богдан").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.appSearch("Алина").map(\.id), [noteID])
        XCTAssertEqual(try folderCrash.db.appSearch("Богдан").map(\.id), [noteID])

        // 3. Same voice signed differently on two Macs -> previous behavior (incoming wins).
        let folderConflictA = try await makeFolder("merge-voices-conflict-a")
        let folderConflictB = try await makeFolder("merge-voices-conflict-b")
        defer {
            Task {
                try? await folderConflictA.close()
                try? await folderConflictB.close()
            }
        }
        let (conflictRecID, conflictNoteID, conflictKey) = try await recordAndProcess(
            in: folderConflictA, startedAt: startedAt, lines: lines
        )
        let conflictRev1 = try await folderConflictA.transfer.exportPackage(noteID: conflictNoteID, writer: "mac-a", revision: 1)
        _ = try await folderConflictB.transfer.importPackage(conflictRev1, now: fixedNow)

        let localConflictSpeaker = try folderConflictA.db.createSpeaker(named: "Дарья Местная")
        try await folderConflictA.store.assign(.new(localConflictSpeaker.displayName), to: .group(1),
                                               in: conflictKey, externalID: localConflictSpeaker.id.uuidString)
        try await refreshTranscript(in: folderConflictA, recordingID: conflictRecID)

        let peerConflictSpeaker = try folderConflictB.db.createSpeaker(named: "Егор Входящий")
        try await folderConflictB.store.assign(.new(peerConflictSpeaker.displayName), to: .group(1),
                                               in: conflictKey, externalID: peerConflictSpeaker.id.uuidString)
        try await refreshTranscript(in: folderConflictB, recordingID: conflictRecID)
        let conflictRev2 = try await folderConflictB.transfer.exportPackage(
            noteID: conflictNoteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        let conflictImport = try await folderConflictA.transfer.importPackage(conflictRev2, localWriter: "mac-a", now: fixedNow)
        XCTAssertEqual(conflictImport, .applied(noteID: conflictNoteID))

        let conflictReview = try await folderConflictA.store.review(conflictKey)
        XCTAssertEqual(conflictReview.groupNames[1]?.externalID, peerConflictSpeaker.id.uuidString)
        XCTAssertEqual(conflictReview.groupNames[1]?.name, "Егор Входящий")
        let conflictNote = try XCTUnwrap(try folderConflictA.db.note(conflictNoteID))
        XCTAssertTrue(conflictNote.transcript.contains("Егор Входящий"))
        XCTAssertFalse(conflictNote.transcript.contains("Дарья Местная"))
        XCTAssertEqual(try folderConflictA.db.search("Егор").map(\.id), [conflictNoteID])
        XCTAssertEqual(try folderConflictA.db.search("Дарья"), [])

        // 4. End-to-end P1 regression: Mac A manually signs voice 1 BEFORE export, Mac B forgets
        // that person and signs voice 2 -> Mac A's first reverse import must NOT resurrect voice 1
        // in recording, card, or search (both clean and after recording-DB crash retry).
        let folderDelSeed = try await makeFolder("merge-voices-forget-seed")
        let (delRecID, delNoteID, delKey) = try await recordAndProcess(
            in: folderDelSeed, startedAt: startedAt, lines: lines
        )
        let deletedSpeaker = try folderDelSeed.db.createSpeaker(named: "Жанна Удалённая")
        try await folderDelSeed.store.assign(.new(deletedSpeaker.displayName), to: .group(1),
                                             in: delKey, externalID: deletedSpeaker.id.uuidString)
        try await refreshTranscript(in: folderDelSeed, recordingID: delRecID)
        let delRev1 = try await folderDelSeed.transfer.exportPackage(noteID: delNoteID, writer: "mac-a", revision: 1)
        try await folderDelSeed.close()

        let delCleanDir = root.appending(path: "merge-voices-forget-clean")
        let delCrashDir = root.appending(path: "merge-voices-forget-crash")
        try FileManager.default.copyItem(at: folderDelSeed.root, to: delCleanDir)
        try FileManager.default.copyItem(at: folderDelSeed.root, to: delCrashDir)
        let delCleanDB = try AppDatabase(url: delCleanDir.appending(path: "since.sqlite"))
        let delCleanStore = try await MeetingStore.open(in: EngineDirectory(root: delCleanDir.appending(path: "Recordings")))
        let folderDelClean = FolderRig(root: delCleanDir, db: delCleanDB, store: delCleanStore,
                                       transfer: SyncMeetingTransfer(database: delCleanDB, store: delCleanStore))
        let delCrashDB = try AppDatabase(url: delCrashDir.appending(path: "since.sqlite"))
        let delCrashStore = try await MeetingStore.open(in: EngineDirectory(root: delCrashDir.appending(path: "Recordings")))
        let folderDelCrash = FolderRig(root: delCrashDir, db: delCrashDB, store: delCrashStore,
                                       transfer: SyncMeetingTransfer(database: delCrashDB, store: delCrashStore))
        let folderDelPeer = try await makeFolder("merge-voices-forget-peer")
        defer {
            Task {
                try? await folderDelClean.close()
                try? await folderDelCrash.close()
                try? await folderDelPeer.close()
            }
        }

        _ = try await folderDelPeer.transfer.importPackage(delRev1, now: fixedNow)
        _ = try await folderDelPeer.store.forget(externalID: deletedSpeaker.id.uuidString)
        let peerNewSpeaker = try folderDelPeer.db.createSpeaker(named: "Захар Новый")
        try await folderDelPeer.store.assign(.new(peerNewSpeaker.displayName), to: .group(2),
                                             in: delKey, externalID: peerNewSpeaker.id.uuidString)
        try await refreshTranscript(in: folderDelPeer, recordingID: delRecID)
        let delRev2 = try await folderDelPeer.transfer.exportPackage(
            noteID: delNoteID, writer: "mac-b", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        _ = try await folderDelClean.transfer.importPackage(delRev2, localWriter: "mac-a", now: fixedNow)
        do {
            _ = try await folderDelCrash.transfer.importPackage(delRev2, localWriter: "mac-a", now: fixedNow) { step in
                if step == .afterRecordingDB { throw CrashAfterRec() }
            }
            XCTFail("Expected simulated crash after recording DB")
        } catch is CrashAfterRec {}
        _ = try await folderDelCrash.transfer.importPackage(delRev2, localWriter: "mac-a", now: fixedNow)

        for rig in [folderDelClean, folderDelCrash] {
            let rev = try await rig.store.review(delKey)
            XCTAssertNil(rev.groupNames[1])
            XCTAssertEqual(rev.groupNames[2]?.externalID, peerNewSpeaker.id.uuidString)
            let note = try XCTUnwrap(try rig.db.note(delNoteID))
            XCTAssertFalse(note.transcript.contains("Жанна Удалённая"))
            XCTAssertTrue(note.transcript.contains("Захар Новый"))
            XCTAssertEqual(try rig.db.search("Жанна"), [])
            XCTAssertEqual(try rig.db.search("Захар").map(\.id), [delNoteID])
        }
        XCTAssertEqual(try folderDelCrash.db.note(delNoteID), try folderDelClean.db.note(delNoteID))
        XCTAssertEqual(try folderDelCrash.db.syncMeeting(delNoteID), try folderDelClean.db.syncMeeting(delNoteID))
    }

    func testReceiverMergesDisjointSpeakerNamesAcrossMacsAndKeepsLocalOnSameVoiceConflict() async throws {
        let folderA = try await makeFolder("merge-receiver-a")
        let folderB = try await makeFolder("merge-receiver-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let startedAt = Date(timeIntervalSince1970: 1_798_700_000)
        let lines: [(Int?, Int64, Int64, String)] = [
            (nil, 0, 2, "Opening remark"),
            (1, 3, 6, "First remote voice line"),
            (2, 7, 10, "Second remote voice line"),
            (3, 11, 14, "Third remote voice line"),
            (1, 15, 18, "First remote voice second turn")
        ]
        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            startedAt: startedAt,
            lines: lines
        )
        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let import1 = try await folderB.transfer.importPackage(rev1)
        XCTAssertEqual(import1, .applied(noteID: noteID))

        // On receiving Mac B: sign voice 1 ("Clara Local") and voice 2 ("Owen Local").
        let claraLocal = try folderB.db.createSpeaker(named: "Clara Local")
        let owenLocal = try folderB.db.createSpeaker(named: "Owen Local")
        try await folderB.store.assign(.new(claraLocal.displayName), to: .group(1),
                                       in: key, externalID: claraLocal.id.uuidString)
        try await folderB.store.assign(.new(owenLocal.displayName), to: .group(2),
                                       in: key, externalID: owenLocal.id.uuidString)
        try await refreshTranscript(in: folderB, recordingID: recID)

        // On origin Mac A: sign conflicting voice 2 ("Victor Remote") and disjoint voice 3 ("Maya Remote").
        let victorRemote = try folderA.db.createSpeaker(named: "Victor Remote")
        let mayaRemote = try folderA.db.createSpeaker(named: "Maya Remote")
        try await folderA.store.assign(.new(victorRemote.displayName), to: .group(2),
                                       in: key, externalID: victorRemote.id.uuidString)
        try await folderA.store.assign(.new(mayaRemote.displayName), to: .group(3),
                                       in: key, externalID: mayaRemote.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)
        let rev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        let import2 = try await folderB.transfer.importPackage(rev2)
        XCTAssertEqual(import2, .applied(noteID: noteID))

        // AC3: Disjoint voices from both Macs (Clara Local + Maya Remote) are visible together.
        // AC4: Conflicting voice 2 keeps receiving Mac's local name (Owen Local, NOT Victor Remote).
        let review2B = try await folderB.store.review(key)
        XCTAssertEqual(review2B.groupNames[1]?.externalID, claraLocal.id.uuidString)
        XCTAssertEqual(review2B.groupNames[1]?.name, "Clara Local")
        XCTAssertEqual(review2B.groupNames[2]?.externalID, owenLocal.id.uuidString)
        XCTAssertEqual(review2B.groupNames[2]?.name, "Owen Local")
        XCTAssertEqual(review2B.groupNames[3]?.externalID, mayaRemote.id.uuidString)
        XCTAssertEqual(review2B.groupNames[3]?.name, "Maya Remote")

        let note2B = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertTrue(note2B.transcript.contains("Clara Local"))
        XCTAssertTrue(note2B.transcript.contains("Owen Local"))
        XCTAssertTrue(note2B.transcript.contains("Maya Remote"))
        XCTAssertFalse(note2B.transcript.contains("Victor Remote"))
        XCTAssertEqual(try folderB.db.search("Clara").map(\.id), [noteID])
        XCTAssertEqual(try folderB.db.search("Owen").map(\.id), [noteID])
        XCTAssertEqual(try folderB.db.search("Maya").map(\.id), [noteID])
        XCTAssertEqual(try folderB.db.search("Victor"), [])

        // Subsequent Rev 3: Mac A changes untouched voice 3 -> "Nora Remote" while keeping voice 2 = Victor Remote.
        // Mac B must still keep local voice 1 & voice 2 AND adopt updated voice 3.
        let noraRemote = try folderA.db.createSpeaker(named: "Nora Remote")
        try await folderA.store.assign(.new(noraRemote.displayName), to: .group(3),
                                       in: key, externalID: noraRemote.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)
        let rev3 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 3, baseRevision: 2, baseWriter: "mac-a"
        )
        let import3 = try await folderB.transfer.importPackage(rev3)
        XCTAssertEqual(import3, .applied(noteID: noteID))

        let review3B = try await folderB.store.review(key)
        XCTAssertEqual(review3B.groupNames[1]?.externalID, claraLocal.id.uuidString)
        XCTAssertEqual(review3B.groupNames[2]?.externalID, owenLocal.id.uuidString)
        XCTAssertEqual(review3B.groupNames[3]?.externalID, noraRemote.id.uuidString)
        let note3B = try XCTUnwrap(try folderB.db.note(noteID))
        XCTAssertTrue(note3B.transcript.contains("Clara Local"))
        XCTAssertTrue(note3B.transcript.contains("Owen Local"))
        XCTAssertTrue(note3B.transcript.contains("Nora Remote"))
        XCTAssertFalse(note3B.transcript.contains("Victor Remote"))

        // Also verify same-voice conflict when ONLY a single voice exists (pure AC4): local name stays
        // and transcript is never overwritten with incoming name.
        let folderSoloA = try await makeFolder("merge-solo-a")
        let folderSoloB = try await makeFolder("merge-solo-b")
        defer { Task { try? await folderSoloA.close(); try? await folderSoloB.close() } }
        let (soloRecID, soloNoteID, soloKey) = try await recordAndProcess(
            in: folderSoloA,
            startedAt: startedAt,
            lines: [(nil, 0, 2, "Hi"), (1, 3, 6, "Solo remote utterance")]
        )
        let soloRev1 = try await folderSoloA.transfer.exportPackage(noteID: soloNoteID, writer: "mac-a", revision: 1)
        _ = try await folderSoloB.transfer.importPackage(soloRev1)

        let localSolo = try folderSoloB.db.createSpeaker(named: "Helena Local")
        try await folderSoloB.store.assign(.new(localSolo.displayName), to: .group(1),
                                           in: soloKey, externalID: localSolo.id.uuidString)
        try await refreshTranscript(in: folderSoloB, recordingID: soloRecID)

        let remoteSolo = try folderSoloA.db.createSpeaker(named: "Marcus Remote")
        try await folderSoloA.store.assign(.new(remoteSolo.displayName), to: .group(1),
                                           in: soloKey, externalID: remoteSolo.id.uuidString)
        try await refreshTranscript(in: folderSoloA, recordingID: soloRecID)
        let soloRev2 = try await folderSoloA.transfer.exportPackage(
            noteID: soloNoteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        _ = try await folderSoloB.transfer.importPackage(soloRev2)

        let soloReviewB = try await folderSoloB.store.review(soloKey)
        XCTAssertEqual(soloReviewB.groupNames[1]?.externalID, localSolo.id.uuidString)
        let soloNoteB = try XCTUnwrap(try folderSoloB.db.note(soloNoteID))
        XCTAssertTrue(soloNoteB.transcript.contains("Helena Local"))
        XCTAssertFalse(soloNoteB.transcript.contains("Marcus Remote"))

        // Verify Undo history preservation (both group and multi-step line edits) after merging disjoint updates:
        // Rev 1 has Voice 1 = Anna; Mac B re-signs Voice 1 -> Vera and edits a line twice (Olga -> Pavel);
        // Mac A signs Voice 2 = Boris (Rev 2). After import on Mac B:
        // - Voice 1 = Vera, Voice 2 = Boris, line = Pavel.
        // - Undo steps back cleanly: line -> Olga, then Voice 1 -> Anna (never unnamed!).
        let folderUndoA = try await makeFolder("merge-undo-a")
        let folderUndoB = try await makeFolder("merge-undo-b")
        defer { Task { try? await folderUndoA.close(); try? await folderUndoB.close() } }
        let (undoRecID, undoNoteID, undoKey) = try await recordAndProcess(
            in: folderUndoA,
            startedAt: startedAt,
            lines: [
                (nil, 0, 2, "Intro"),
                (1, 3, 6, "First voice turn"),
                (2, 7, 10, "Second voice turn"),
                (1, 11, 14, "Line to edit twice")
            ]
        )
        let anna = try folderUndoA.db.createSpeaker(named: "Anna Accepted")
        try await folderUndoA.store.assign(.new(anna.displayName), to: .group(1),
                                           in: undoKey, externalID: anna.id.uuidString)
        try await refreshTranscript(in: folderUndoA, recordingID: undoRecID)
        let undoRev1 = try await folderUndoA.transfer.exportPackage(noteID: undoNoteID, writer: "mac-a", revision: 1)
        _ = try await folderUndoB.transfer.importPackage(undoRev1)

        let vera = try folderUndoB.db.createSpeaker(named: "Vera Local")
        let olga = try folderUndoB.db.createSpeaker(named: "Olga LineOne")
        let pavel = try folderUndoB.db.createSpeaker(named: "Pavel LineTwo")
        try await folderUndoB.store.assign(.new(vera.displayName), to: .group(1),
                                           in: undoKey, externalID: vera.id.uuidString)
        let undoReviewBefore = try await folderUndoB.store.review(undoKey)
        let editedLineTurn = try XCTUnwrap(undoReviewBefore.meeting.turns.filter { $0.channel == .remote }.last)
        try await folderUndoB.store.assign(.new(olga.displayName), to: .turn(editedLineTurn.id),
                                           in: undoKey, externalID: olga.id.uuidString)
        try await folderUndoB.store.assign(.new(pavel.displayName), to: .turn(editedLineTurn.id),
                                           in: undoKey, externalID: pavel.id.uuidString)
        try await refreshTranscript(in: folderUndoB, recordingID: undoRecID)

        let boris = try folderUndoA.db.createSpeaker(named: "Boris Remote")
        try await folderUndoA.store.assign(.new(boris.displayName), to: .group(2),
                                           in: undoKey, externalID: boris.id.uuidString)
        try await refreshTranscript(in: folderUndoA, recordingID: undoRecID)
        let undoRev2 = try await folderUndoA.transfer.exportPackage(
            noteID: undoNoteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let undoImport2 = try await folderUndoB.transfer.importPackage(undoRev2)
        XCTAssertEqual(undoImport2, .applied(noteID: undoNoteID))

        let afterMerge = try await folderUndoB.store.review(undoKey)
        XCTAssertEqual(afterMerge.groupNames[1]?.externalID, vera.id.uuidString)
        XCTAssertEqual(afterMerge.groupNames[2]?.externalID, boris.id.uuidString)
        XCTAssertEqual(afterMerge.authors[editedLineTurn.id]?.externalID, pavel.id.uuidString)

        // Undo 1: Pavel -> Olga (multi-step line edit history preserved!)
        try await folderUndoB.store.undoAssignment(in: undoKey)
        let afterUndo1 = try await folderUndoB.store.review(undoKey)
        XCTAssertEqual(afterUndo1.authors[editedLineTurn.id]?.externalID, olga.id.uuidString)
        XCTAssertEqual(afterUndo1.groupNames[1]?.externalID, vera.id.uuidString)

        // Undo 2: Olga -> Vera (falls back to voice 1 group)
        try await folderUndoB.store.undoAssignment(in: undoKey)
        let afterUndo2 = try await folderUndoB.store.review(undoKey)
        XCTAssertNil(afterUndo2.authors[editedLineTurn.id])
        XCTAssertEqual(afterUndo2.author(of: editedLineTurn), "Vera Local")

        // Undo 3: Vera -> Anna (previous accepted group name preserved!)
        try await folderUndoB.store.undoAssignment(in: undoKey)
        let afterUndo3 = try await folderUndoB.store.review(undoKey)
        XCTAssertEqual(afterUndo3.groupNames[1]?.externalID, anna.id.uuidString,
                       "Undoing local group edit after merge must restore prior accepted name Anna")
        XCTAssertEqual(afterUndo3.groupNames[2]?.externalID, boris.id.uuidString)
    }

    func testLegacyBaselineWithoutPeopleNamesPreservesLocalSpeakerAndVoiceNameEdits() async throws {
        let folderA = try await makeFolder("legacy-baseline-a")
        let folderB = try await makeFolder("legacy-baseline-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_600_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        // Non-calendar meeting (meetingPeople is empty), so recordingSpeakerBaseline is the only
        // record of which speakers and voice-matched people were part of Rev 1.
        let maya = try folderA.db.savePerson(email: "maya.legacy@example.test", PersonChanges(name: "Maya"), at: t1).person
        let sam = try folderA.db.savePerson(email: "sam.legacy@example.test", PersonChanges(name: "Sam"), at: t1).person
        let nina = try folderA.db.savePerson(email: "nina.legacy@example.test", PersonChanges(name: "Nina"), at: t1).person
        let owen = try folderA.db.savePerson(email: "owen.legacy@example.test", PersonChanges(name: "Owen"), at: t1).person
        let vera = try folderA.db.savePerson(email: "vera.legacy@example.test", PersonChanges(name: "Vera"), at: t1).person

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [
                (nil, 0, 2, "Opening"),
                (1, 2, 4, "Maya line"),
                (2, 4, 6, "Sam line"),
                (3, 6, 8, "Nina line"),
                (4, 8, 10, "Owen line"),
                (5, 10, 12, "Vera line")
            ]
        )

        // Voices 1, 3, 5 are signed in `people`; voices 2 and 4 are voice-matched in `voiceNames` only.
        try await folderA.store.assign(.new(maya.displayName), to: .group(1), in: key, externalID: maya.id.uuidString)
        try await folderA.store.assign(.new(nina.displayName), to: .group(3), in: key, externalID: nina.id.uuidString)
        try await folderA.store.assign(.new(vera.displayName), to: .group(5), in: key, externalID: vera.id.uuidString)
        try await folderA.store.disk.db.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?);
                INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 4, ?);
                """, arguments: [key.runID.uuidString, sam.id.uuidString, key.runID.uuidString, owen.id.uuidString])
        }
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let import1 = try await folderB.transfer.importPackage(rev1, accountHash: "acct-legacy", localWriter: "mac-b", now: t1)
        XCTAssertEqual(import1, .applied(noteID: noteID))

        // Simulate a legacy pre-v32 syncMeetings row whose `lastAccepted` lacks `peopleNames`.
        try await rewriteLastAccepted(in: folderB.db, noteID: noteID) { accepted in
            accepted.peopleNames = nil
        }

        // Local edits on Mac B before receiving Rev 2:
        // - Clear Maya (signed speaker) at exact same timestamp t1 (recording speaker name must still prove clear).
        // - Clear Sam (voiceNames-only speaker) at t2 (voiceNameIDs must prove Sam belonged to Rev 1).
        // - Locally rename Vera (signed speaker) to "Vera Local" at t2.
        // - Leave Nina (signed speaker) and Owen (voiceNames-only speaker) untouched.
        _ = try folderB.db.updatePerson(maya.id, PersonChanges(name: ""), at: t1)
        _ = try folderB.db.updatePerson(sam.id, PersonChanges(name: ""), at: t2)
        _ = try folderB.db.updatePerson(vera.id, PersonChanges(name: "Vera Local"), at: t2)

        // Remote changes on Mac A for Rev 2:
        try folderA.db.updateCard(noteID, title: "Updated Legacy Call")
        _ = try folderA.db.updatePerson(nina.id, PersonChanges(name: "Nina Park"), at: t3)
        _ = try folderA.db.updatePerson(owen.id, PersonChanges(name: "Owen Lee"), at: t3)
        _ = try folderA.db.updatePerson(vera.id, PersonChanges(name: "Vera Remote"), at: t3)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let import2 = try await folderB.transfer.importPackage(rev2, accountHash: "acct-legacy", localWriter: "mac-b", now: t3)
        XCTAssertEqual(import2, .applied(noteID: noteID))

        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Updated Legacy Call")
        XCTAssertEqual(try folderB.db.person(maya.id)?.name, "",
                       "Locally cleared non-calendar speaker must not be overwritten back to Maya")
        XCTAssertEqual(try folderB.db.person(sam.id)?.name, "",
                       "Locally cleared voice-matched speaker must not be overwritten back to Sam")
        XCTAssertEqual(try folderB.db.person(vera.id)?.name, "Vera Local",
                       "Locally renamed speaker must stay preserved")
        XCTAssertEqual(try folderB.db.person(nina.id)?.name, "Nina Park",
                       "Untouched non-calendar speaker must receive remote rename")
        XCTAssertEqual(try folderB.db.person(owen.id)?.name, "Owen Lee",
                       "Untouched voice-matched speaker must receive remote rename")

        let transcriptB = try XCTUnwrap(try folderB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptB.contains("**maya.legacy@example.test**"))
        XCTAssertFalse(transcriptB.contains("**Maya**"))
        XCTAssertTrue(transcriptB.contains("**sam.legacy@example.test**"))
        XCTAssertFalse(transcriptB.contains("**Sam**"))
        XCTAssertTrue(transcriptB.contains("**Vera Local**"))
        XCTAssertTrue(transcriptB.contains("**Nina Park**"))
        XCTAssertTrue(transcriptB.contains("**Owen Lee**"))
    }

    func testLegacyBaselineQueryFailureThrowsWithoutOverwritingLocalSpeakerName() async throws {
        let folderA = try await makeFolder("legacy-error-a")
        let folderB = try await makeFolder("legacy-error-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_610_000)
        let t2 = t1.addingTimeInterval(30)

        let maya = try folderA.db.savePerson(email: "maya.err@example.test", PersonChanges(name: "Maya"), at: t1).person
        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [(nil, 0, 2, "Opening"), (1, 2, 4, "Maya line")]
        )
        try await folderA.store.assign(.new(maya.displayName), to: .group(1), in: key, externalID: maya.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        _ = try await folderB.transfer.importPackage(rev1, accountHash: "acct-err", localWriter: "mac-b", now: t1)

        // Strip `peopleNames` to trigger `recordingSpeakerBaseline`.
        try await rewriteLastAccepted(in: folderB.db, noteID: noteID) { accepted in
            accepted.peopleNames = nil
        }
        _ = try folderB.db.updatePerson(maya.id, PersonChanges(name: ""), at: t2)

        try folderA.db.updateCard(noteID, title: "Title Update")
        let fullRev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        // Build a metadata-only package (`recording: nil`) so Step 1 is skipped and ONLY
        // `recordingSpeakerBaseline` queries `visibleRuns` — isolating `try?` error swallowing.
        let decodedRev2 = try SyncMeetingContent.decompress(
            try XCTUnwrap(fullRev2.compressedContent),
            expectedSHA256: fullRev2.metadata.contentSHA256
        )
        let appOnlyContent = SyncMeetingContent(
            format: decodedRev2.format,
            minReader: decodedRev2.minReader,
            app: decodedRev2.app,
            recording: nil
        )
        let (compressedAppOnly, shaAppOnly) = try appOnlyContent.compressed()
        var appOnlyMeta = fullRev2.metadata
        appOnlyMeta.contentSHA256 = shaAppOnly
        let rev2 = SyncMeetingPackage(metadata: appOnlyMeta, compressedContent: compressedAppOnly)

        // Break the recordings DB view that `recordingSpeakerBaseline` queries so the query throws.
        try await folderB.store.disk.db.write { db in
            try db.execute(sql: "DROP VIEW visibleRuns")
        }

        do {
            _ = try await folderB.transfer.importPackage(rev2, accountHash: "acct-err", localWriter: "mac-b", now: t2)
            XCTFail("Expected baseline query failure to propagate instead of turning into an empty baseline")
        } catch let error as MeetingAudioError {
            XCTAssertEqual(error, .unavailable)
        } catch {
            XCTFail("Expected MeetingAudioError.unavailable, got \(error)")
        }

        XCTAssertEqual(try folderB.db.person(maya.id)?.name, "",
                       "Failed baseline read must not overwrite local speaker edit")
        XCTAssertEqual(try folderB.db.syncMeeting(noteID)?.revision, 1,
                       "Failed baseline read must not advance syncMeetings revision")
    }

    private func rewriteLastAccepted(
        in db: AppDatabase,
        noteID: UUID,
        mutate: (inout SyncLastAccepted) -> Void
    ) async throws {
        let row = try XCTUnwrap(try db.syncMeeting(noteID))
        var accepted = try XCTUnwrap(row.lastAccepted)
        mutate(&accepted)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try XCTUnwrap(String(data: try encoder.encode(accepted), encoding: .utf8))
        try await db.writer.write { writer in
            try writer.execute(
                sql: "UPDATE syncMeetings SET lastAccepted = ? WHERE noteID = ?",
                arguments: [json, noteID.uuidString]
            )
        }
    }

    func testLegacyV24RecordingHashPreservesVoiceNamesAndSpeakersWithoutCrashFalsePositive() async throws {
        let folderA = try await makeFolder("legacy-v24-hash-a")
        let folderB = try await makeFolder("legacy-v24-hash-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_620_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        // Exact scenario: non-calendar meeting where Sam is ONLY in `voiceNames` (no manual assignments/rejections).
        let sam = try folderA.db.savePerson(email: "sam.v24@example.test", PersonChanges(name: "Sam"), at: t1).person
        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [(nil, 0, 2, "Opening"), (1, 2, 4, "Sam voice line")]
        )
        try await folderA.store.disk.db.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO voiceNames(run, voice, externalID) VALUES (?, 1, ?)",
                arguments: [key.runID.uuidString, sam.id.uuidString]
            )
        }
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let import1 = try await folderB.transfer.importPackage(rev1, accountHash: "acct-v24", localWriter: "mac-b", now: t1)
        XCTAssertEqual(import1, .applied(noteID: noteID))

        // Compute the genuine legacy v24 recording hashes (pre-K2: without meetingTimeline, voiceFingerprints,
        // or editedAt/writer columns) and strip `peopleNames`, matching a real migrated pre-1.1.0 row.
        let snapshotB = try await folderB.store.exportSyncRecording(recID)
        let legacyHashes = try await folderB.store.disk.db.read { db -> (content: String, assignments: String) in
            let allExported = [
                "meetings", "runs", "people",
                "tracks", "parts", "gaps", "meetingDevices", "recordingRanges",
                "words", "activity", "echoParts", "turns", "assignments",
                "clippedWords", "voiceGroups", "voiceNames", "voiceRejections",
                "recordingJoins"
            ]
            var canonical: [String: [SyncRow]] = [:]
            for table in allExported {
                let cols = try db.columns(in: table)
                    .map(\.name)
                    .filter { !(table == "assignments" || table == "voiceRejections") || ($0 != "editedAt" && $0 != "writer") }
                let rows = (snapshotB.tables[table] ?? []).map { row -> SyncRow in
                    var out: SyncRow = [:]
                    for col in cols {
                        let value = row[col] ?? .null
                        if case .double(let d) = value, let exact = Int64(exactly: d) {
                            out[col] = .int(exact)
                        } else {
                            out[col] = value
                        }
                    }
                    return out
                }
                canonical[table] = rows
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let allData = try encoder.encode(canonical)
            let assignData = try encoder.encode([
                "people": canonical["people"] ?? [],
                "assignments": canonical["assignments"] ?? [],
                "voiceRejections": canonical["voiceRejections"] ?? []
            ])
            let sha: (Data) -> String = { data in
                let digest = SHA256.hash(data: data)
                return digest.map { String(format: "%02x", $0) }.joined()
            }
            return (sha(allData), sha(assignData))
        }
        try await rewriteLastAccepted(in: folderB.db, noteID: noteID) { accepted in
            accepted.peopleNames = nil
            accepted.recordingContentSHA256 = legacyHashes.content
            accepted.recordingAssignmentsSHA256 = legacyHashes.assignments
        }

        // User clears Sam's name locally on Mac B.
        _ = try folderB.db.updatePerson(sam.id, PersonChanges(name: ""), at: t2)

        // Mac A updates only the meeting title (same recording), exports Rev 2.
        try folderA.db.updateCard(noteID, title: "Updated V24 Call Title")
        let rev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let import2 = try await folderB.transfer.importPackage(rev2, accountHash: "acct-v24", localWriter: "mac-b", now: t3)
        XCTAssertEqual(import2, .applied(noteID: noteID))

        XCTAssertEqual(try folderB.db.note(noteID)?.title, "Updated V24 Call Title")
        XCTAssertEqual(try folderB.db.person(sam.id)?.name, "",
                       "Legacy v24 hash format mismatch must not discard voiceNames baseline and overwrite local clear")
        let transcriptB = try XCTUnwrap(try folderB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptB.contains("**sam.v24@example.test**"))
        XCTAssertFalse(transcriptB.contains("**Sam**"))
    }

    func testLegacyV24CrashRetryAfterDifferentRecordingClearsStaleBaseline() async throws {
        enum CrashAfterRec: Error { case injected }

        let folderA = try await makeFolder("legacy-v24-crash-a")
        let folderB = try await makeFolder("legacy-v24-crash-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_630_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        let maya = try folderA.db.savePerson(email: "maya.crash@example.test", PersonChanges(name: "Maya"), at: t1).person
        let veraA = try folderA.db.savePerson(email: "vera.crash@example.test", PersonChanges(name: "Vera"), at: t1).person
        // Pre-existing empty-name Vera on Mac B who was NOT part of Rev 1.
        let veraB = try folderB.db.savePerson(email: "vera.crash@example.test", PersonChanges(name: "Temp"), at: t1.addingTimeInterval(-120)).person
        _ = try folderB.db.updatePerson(veraB.id, PersonChanges(name: ""), at: t1.addingTimeInterval(-60))

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [(nil, 0, 2, "Opening"), (1, 2, 4, "Maya line"), (2, 4, 6, "Vera line")]
        )
        try await folderA.store.assign(.new(maya.displayName), to: .group(1), in: key, externalID: maya.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        _ = try await folderB.transfer.importPackage(rev1, accountHash: "acct-v24-crash", localWriter: "mac-b", now: t1)

        // Store legacy v24 hashes and nil `peopleNames` for Rev 1.
        let snapshotB = try await folderB.store.exportSyncRecording(recID)
        let legacyV24 = try await folderB.store.disk.db.read { db in
            try MeetingDatabase.legacyV24Fingerprints(for: snapshotB, in: db)
        }
        try await rewriteLastAccepted(in: folderB.db, noteID: noteID) { accepted in
            accepted.peopleNames = nil
            accepted.recordingContentSHA256 = legacyV24.contentSHA256
            accepted.recordingAssignmentsSHA256 = legacyV24.assignmentsSHA256
        }

        // Mac A assigns Vera (not in Rev 1) for Rev 2.
        try await folderA.store.assign(.new(veraA.displayName), to: .group(2), in: key, externalID: veraA.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)
        let rev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )

        // Attempt 1 crashes right after Step 1 (recordings.sqlite already has Vera, syncMeetings still has Rev 1).
        do {
            _ = try await folderB.transfer.importPackage(rev2, accountHash: "acct-v24-crash", localWriter: "mac-b", now: t2) { step in
                if step == .afterRecordingDB { throw CrashAfterRec.injected }
            }
            XCTFail("Expected injected crash after recording DB")
        } catch CrashAfterRec.injected {}

        // Attempt 2 retries Rev 2: because Rev 2's recording genuinely differs from Rev 1's v24 hash,
        // `step1AlreadyAppliedDifferentIncoming` must ignore the post-Step-1 Vera row so Vera receives "Vera".
        let retry = try await folderB.transfer.importPackage(rev2, accountHash: "acct-v24-crash", localWriter: "mac-b", now: t3)
        XCTAssertEqual(retry, .applied(noteID: noteID))
        XCTAssertEqual(try folderB.db.person(veraB.id)?.name, "Vera",
                       "Crash-retry after Step 1 wrote a new speaker must not mistake that speaker for a Rev 1 baseline")
    }

    func testLegacyDisplayNameFallbackEmailAndPlaceholderAcceptIncomingName() async throws {
        let folderA = try await makeFolder("legacy-fallback-a")
        let folderB = try await makeFolder("legacy-fallback-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_640_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        // Speaker 1: unnamed person with visible email -> displayName writes email into recordings.sqlite.
        let alex = try folderA.db.savePerson(email: "alex.fallback@example.test", PersonChanges(name: ""), at: t1).person
        XCTAssertEqual(alex.displayName, "alex.fallback@example.test")

        // Speaker 2: unnamed synthetic speaker (@voice.invalid) -> displayName writes "Unnamed person".
        let blakeEmail = "blake-\(UUID().uuidString.lowercased())@voice.invalid"
        let blakeID = AppDatabase.personID(for: blakeEmail)
        let t1Stamp = AppDatabase.timestamp(t1)
        try await folderA.db.writer.write { db in
            try db.execute(
                sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, '', ?, ?)",
                arguments: [blakeID.uuidString, blakeEmail, t1Stamp, t1Stamp]
            )
        }
        let blake = try XCTUnwrap(try folderA.db.person(blakeID))
        XCTAssertEqual(blake.displayName, "Unnamed person")

        // Speaker 3: unnamed person whose recordings.sqlite name has mixed-case/whitespace email.
        let casey = try folderA.db.savePerson(email: "casey.fallback@example.test", PersonChanges(name: ""), at: t1).person

        // Speaker 4: person deliberately given their own email as a name on Mac B before import (createdAt == updatedAt).
        let deliberateA = try folderA.db.savePerson(email: "deliberate@example.test", PersonChanges(name: ""), at: t1).person
        let deliberateB = try folderB.db.savePerson(
            email: "deliberate@example.test",
            PersonChanges(name: "deliberate@example.test"),
            at: t1.addingTimeInterval(-120)
        ).person

        // Speaker 5 & 6: real-named speakers that Mac B clears or renames locally (must stay preserved).
        let maya = try folderA.db.savePerson(email: "maya.fallback@example.test", PersonChanges(name: "Maya"), at: t1).person
        let vera = try folderA.db.savePerson(email: "vera.fallback@example.test", PersonChanges(name: "Vera"), at: t1).person

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [
                (nil, 0, 2, "Opening"),
                (1, 2, 4, "Alex line"),
                (2, 4, 6, "Blake line"),
                (3, 6, 8, "Casey line"),
                (4, 8, 10, "Deliberate line"),
                (5, 10, 12, "Maya line"),
                (6, 12, 14, "Vera line")
            ]
        )

        try await folderA.store.assign(.new(alex.displayName), to: .group(1), in: key, externalID: alex.id.uuidString)
        try await folderA.store.assign(.new(blake.displayName), to: .group(2), in: key, externalID: blake.id.uuidString)
        try await folderA.store.assign(.new("  CASEY.FALLBACK@EXAMPLE.TEST  "), to: .group(3), in: key, externalID: casey.id.uuidString)
        try await folderA.store.assign(.new(deliberateA.displayName), to: .group(4), in: key, externalID: deliberateA.id.uuidString)
        try await folderA.store.assign(.new(maya.displayName), to: .group(5), in: key, externalID: maya.id.uuidString)
        try await folderA.store.assign(.new(vera.displayName), to: .group(6), in: key, externalID: vera.id.uuidString)
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev1 = try await folderA.transfer.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let import1 = try await folderB.transfer.importPackage(rev1, accountHash: "acct-fallback", localWriter: "mac-b", now: t1)
        XCTAssertEqual(import1, .applied(noteID: noteID))

        // Simulate a migrated pre-1.1.0 record (nil `peopleNames` + legacy v24 recording hashes).
        let snapshotB = try await folderB.store.exportSyncRecording(recID)
        let legacyV24 = try await folderB.store.disk.db.read { db in
            try MeetingDatabase.legacyV24Fingerprints(for: snapshotB, in: db)
        }
        try await rewriteLastAccepted(in: folderB.db, noteID: noteID) { accepted in
            accepted.peopleNames = nil
            accepted.recordingContentSHA256 = legacyV24.contentSHA256
            accepted.recordingAssignmentsSHA256 = legacyV24.assignmentsSHA256
        }

        // Local edits on Mac B: clear Maya at t1 (same timestamp), rename Vera at t2.
        _ = try folderB.db.updatePerson(maya.id, PersonChanges(name: ""), at: t1)
        _ = try folderB.db.updatePerson(vera.id, PersonChanges(name: "Vera Local"), at: t2)

        // Remote edits on Mac A: give real names to Alex, Blake, Casey, Deliberate; rename Vera.
        _ = try folderA.db.updatePerson(alex.id, PersonChanges(name: "Alex Rivera"), at: t3)
        _ = try folderA.db.updatePerson(blake.id, PersonChanges(name: "Blake Chen"), at: t3)
        _ = try folderA.db.updatePerson(casey.id, PersonChanges(name: "Casey Morgan"), at: t3)
        _ = try folderA.db.updatePerson(deliberateA.id, PersonChanges(name: "Deliberate Remote"), at: t3)
        _ = try folderA.db.updatePerson(vera.id, PersonChanges(name: "Vera Remote"), at: t3)
        try folderA.db.updateCard(noteID, title: "Named Speakers Call")
        try await refreshTranscript(in: folderA, recordingID: recID)

        let rev2 = try await folderA.transfer.exportPackage(
            noteID: noteID, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let import2 = try await folderB.transfer.importPackage(rev2, accountHash: "acct-fallback", localWriter: "mac-b", now: t3)
        XCTAssertEqual(import2, .applied(noteID: noteID))

        XCTAssertEqual(try folderB.db.person(alex.id)?.name, "Alex Rivera",
                       "Email displayName fallback in recordings.sqlite must not block incoming name")
        XCTAssertEqual(try folderB.db.person(blake.id)?.name, "Blake Chen",
                       "Unnamed person placeholder in recordings.sqlite must not block incoming name")
        XCTAssertEqual(try folderB.db.person(casey.id)?.name, "Casey Morgan",
                       "Case/whitespace email fallback must not block incoming name")
        XCTAssertEqual(try folderB.db.person(deliberateB.id)?.name, "deliberate@example.test",
                       "Pre-existing deliberate email-as-name must keep base behavior and not be overwritten")
        XCTAssertEqual(try folderB.db.person(maya.id)?.name, "",
                       "Locally cleared real speaker name must stay cleared")
        XCTAssertEqual(try folderB.db.person(vera.id)?.name, "Vera Local",
                       "Locally renamed real speaker must stay preserved")

        let transcriptB = try XCTUnwrap(try folderB.db.note(noteID)?.transcript)
        XCTAssertTrue(transcriptB.contains("**Alex Rivera**"))
        XCTAssertTrue(transcriptB.contains("**Blake Chen**"))
        XCTAssertTrue(transcriptB.contains("**Casey Morgan**"))
        XCTAssertTrue(transcriptB.contains("**deliberate@example.test**"))
        XCTAssertTrue(transcriptB.contains("**maya.fallback@example.test**"))
        XCTAssertFalse(transcriptB.contains("**Maya**"))
        XCTAssertTrue(transcriptB.contains("**Vera Local**"))
        XCTAssertFalse(transcriptB.contains("**Vera Remote**"))
    }

    func testLegacyDisplayNameFallbackAcrossReprocessingAndTrim() async throws {
        // Part 1: Reprocessing (new published AnalysisRun) on Mac A alongside naming an email-fallback speaker
        // and keeping locally cleared / renamed real speakers on Mac B.
        let reprocA = try await makeFolder("legacy-reproc-a")
        let reprocB = try await makeFolder("legacy-reproc-b")
        defer { Task { try? await reprocA.close(); try? await reprocB.close() } }

        let t1 = Date(timeIntervalSince1970: 1_798_650_000)
        let t2 = t1.addingTimeInterval(30)
        let t3 = t1.addingTimeInterval(60)

        let alex = try reprocA.db.savePerson(email: "alex.reproc@example.test", PersonChanges(name: ""), at: t1).person
        let maya = try reprocA.db.savePerson(email: "maya.reproc@example.test", PersonChanges(name: "Maya"), at: t1).person
        let vera = try reprocA.db.savePerson(email: "vera.reproc@example.test", PersonChanges(name: "Vera"), at: t1).person

        let (recID1, noteID1, key1) = try await recordAndProcess(
            in: reprocA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [
                (nil, 0, 2, "Opening"),
                (1, 2, 4, "Original Alex line"),
                (2, 4, 6, "Original Maya line"),
                (3, 6, 8, "Original Vera line")
            ]
        )
        try await reprocA.store.assign(.new(alex.displayName), to: .group(1), in: key1, externalID: alex.id.uuidString)
        try await reprocA.store.assign(.new(maya.displayName), to: .group(2), in: key1, externalID: maya.id.uuidString)
        try await reprocA.store.assign(.new(vera.displayName), to: .group(3), in: key1, externalID: vera.id.uuidString)
        try await refreshTranscript(in: reprocA, recordingID: recID1)

        let rev1 = try await reprocA.transfer.exportPackage(noteID: noteID1, writer: "mac-a", revision: 1)
        _ = try await reprocB.transfer.importPackage(rev1, accountHash: "acct-reproc", localWriter: "mac-b", now: t1)

        let snapReprocB = try await reprocB.store.exportSyncRecording(recID1)
        let legacyReprocV24 = try await reprocB.store.disk.db.read { db in
            try MeetingDatabase.legacyV24Fingerprints(for: snapReprocB, in: db)
        }
        try await rewriteLastAccepted(in: reprocB.db, noteID: noteID1) { accepted in
            accepted.peopleNames = nil
            accepted.recordingContentSHA256 = legacyReprocV24.contentSHA256
            accepted.recordingAssignmentsSHA256 = legacyReprocV24.assignmentsSHA256
        }

        _ = try reprocB.db.updatePerson(maya.id, PersonChanges(name: ""), at: t1)
        _ = try reprocB.db.updatePerson(vera.id, PersonChanges(name: "Vera Local"), at: t2)

        // Mac A names Alex, renames Vera, and publishes a reprocessed AnalysisRun with new diarization voice IDs.
        _ = try reprocA.db.updatePerson(alex.id, PersonChanges(name: "Alex Rivera"), at: t3)
        _ = try reprocA.db.updatePerson(vera.id, PersonChanges(name: "Vera Remote"), at: t3)
        let secUS = sec
        let reprocessQueue = ProcessingQueue(
            store: reprocA.store,
            transcribe: { _, _ in
                XCTFail("Trial reprocessing reuses existing words without re-running recognition")
                return ([], 0)
            },
            diarize: { _, _, _ in
                [
                    Activity(group: 10, span: Span(2 * secUS, 4 * secUS)!),
                    Activity(group: 20, span: Span(4 * secUS, 6 * secUS)!),
                    Activity(group: 30, span: Span(6 * secUS, 8 * secUS)!)
                ]
            },
            voiceNamingEnabled: false
        )
        let trial = try await reprocA.store.createTrial(for: recID1, mode: .recordingDefault)
        try await reprocessQueue.processTrial(trial)
        _ = try await reprocA.store.publishTrial(trial)
        try await refreshTranscript(in: reprocA, recordingID: recID1)

        let rev2Reproc = try await reprocA.transfer.exportPackage(
            noteID: noteID1, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let import2Reproc = try await reprocB.transfer.importPackage(
            rev2Reproc, accountHash: "acct-reproc", localWriter: "mac-b", now: t3
        )
        XCTAssertEqual(import2Reproc, .applied(noteID: noteID1))
        let runIDAfterReproc = try await reprocB.store.analysisRun(for: recID1).id
        XCTAssertEqual(runIDAfterReproc, trial.runID)
        XCTAssertEqual(try reprocB.db.person(alex.id)?.name, "Alex Rivera")
        XCTAssertEqual(try reprocB.db.person(maya.id)?.name, "")
        XCTAssertEqual(try reprocB.db.person(vera.id)?.name, "Vera Local")
        let reprocTranscriptB = try XCTUnwrap(try reprocB.db.note(noteID1)?.transcript)
        XCTAssertTrue(reprocTranscriptB.contains("Original Alex line"))
        XCTAssertTrue(reprocTranscriptB.contains("**Alex Rivera**"))
        XCTAssertTrue(reprocTranscriptB.contains("**maya.reproc@example.test**"))
        XCTAssertFalse(reprocTranscriptB.contains("**Maya**"))
        XCTAssertTrue(reprocTranscriptB.contains("**Vera Local**"))
        XCTAssertFalse(reprocTranscriptB.contains("**Vera Remote**"))

        // Part 2: Trim on Mac A alongside naming an "Unnamed person" speaker and keeping local edits on Mac B.
        let trimA = try await makeFolder("legacy-trim-a")
        let trimB = try await makeFolder("legacy-trim-b")
        defer { Task { try? await trimA.close(); try? await trimB.close() } }

        let blakeEmail = "blake-trim-\(UUID().uuidString.lowercased())@voice.invalid"
        let blakeID = AppDatabase.personID(for: blakeEmail)
        let t1Stamp = AppDatabase.timestamp(t1)
        try await trimA.db.writer.write { db in
            try db.execute(
                sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, '', ?, ?)",
                arguments: [blakeID.uuidString, blakeEmail, t1Stamp, t1Stamp]
            )
        }
        let blake = try XCTUnwrap(try trimA.db.person(blakeID))
        XCTAssertEqual(blake.displayName, "Unnamed person")
        let mayaTrim = try trimA.db.savePerson(email: "maya.trim@example.test", PersonChanges(name: "Maya"), at: t1).person
        let veraTrim = try trimA.db.savePerson(email: "vera.trim@example.test", PersonChanges(name: "Vera"), at: t1).person

        let (recID2, noteID2, key2) = try await recordAndProcess(
            in: trimA,
            calendarMeeting: nil,
            startedAt: t1,
            lines: [
                (nil, 0, 2, "Trimmed opening"),
                (1, 2, 4, "Blake line"),
                (2, 4, 6, "Maya line"),
                (3, 6, 8, "Vera line")
            ]
        )
        try await trimA.store.assign(.new(blake.displayName), to: .group(1), in: key2, externalID: blake.id.uuidString)
        try await trimA.store.assign(.new(mayaTrim.displayName), to: .group(2), in: key2, externalID: mayaTrim.id.uuidString)
        try await trimA.store.assign(.new(veraTrim.displayName), to: .group(3), in: key2, externalID: veraTrim.id.uuidString)
        try await refreshTranscript(in: trimA, recordingID: recID2)

        let trimRev1 = try await trimA.transfer.exportPackage(noteID: noteID2, writer: "mac-a", revision: 1)
        _ = try await trimB.transfer.importPackage(trimRev1, accountHash: "acct-trim", localWriter: "mac-b", now: t1)

        let snapTrimB = try await trimB.store.exportSyncRecording(recID2)
        let legacyTrimV24 = try await trimB.store.disk.db.read { db in
            try MeetingDatabase.legacyV24Fingerprints(for: snapTrimB, in: db)
        }
        try await rewriteLastAccepted(in: trimB.db, noteID: noteID2) { accepted in
            accepted.peopleNames = nil
            accepted.recordingContentSHA256 = legacyTrimV24.contentSHA256
            accepted.recordingAssignmentsSHA256 = legacyTrimV24.assignmentsSHA256
        }

        _ = try trimB.db.updatePerson(mayaTrim.id, PersonChanges(name: ""), at: t1)
        _ = try trimB.db.updatePerson(veraTrim.id, PersonChanges(name: "Vera Local"), at: t2)

        // Mac A names Blake, renames Vera, and trims the opening 2 seconds.
        _ = try trimA.db.updatePerson(blake.id, PersonChanges(name: "Blake Chen"), at: t3)
        _ = try trimA.db.updatePerson(veraTrim.id, PersonChanges(name: "Vera Remote"), at: t3)
        let settingsTrimA = RecordingSettings(
            root: trimA.root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }),
            voiceNamingEnabled: false
        )
        let controllerTrimA = MeetingRecording(database: trimA.db, settings: settingsTrimA)
        let trimRunTask = Task { await controllerTrimA.run(store: trimA.store) }
        defer { trimRunTask.cancel() }
        for _ in 0..<200 where !controllerTrimA.canStart {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await controllerTrimA.editRecording(recID2, .trim(.before, at: 2 * sec), now: t3)

        let trimRev2 = try await trimA.transfer.exportPackage(
            noteID: noteID2, writer: "mac-a", revision: 2, baseRevision: 1, baseWriter: "mac-a"
        )
        let trimImport2 = try await trimB.transfer.importPackage(
            trimRev2, accountHash: "acct-trim", localWriter: "mac-b", now: t3
        )
        XCTAssertEqual(trimImport2, .applied(noteID: noteID2))
        XCTAssertEqual(try trimB.db.person(blake.id)?.name, "Blake Chen")
        XCTAssertEqual(try trimB.db.person(mayaTrim.id)?.name, "")
        XCTAssertEqual(try trimB.db.person(veraTrim.id)?.name, "Vera Local")
        let trimTranscriptB = try XCTUnwrap(try trimB.db.note(noteID2)?.transcript)
        XCTAssertFalse(trimTranscriptB.contains("Trimmed opening"))
        XCTAssertTrue(trimTranscriptB.contains("**Blake Chen**"))
        XCTAssertTrue(trimTranscriptB.contains("**maya.trim@example.test**"))
        XCTAssertFalse(trimTranscriptB.contains("**Maya**"))
        XCTAssertTrue(trimTranscriptB.contains("**Vera Local**"))
        XCTAssertFalse(trimTranscriptB.contains("**Vera Remote**"))
    }

    func testTwoRevisionsWithPreExistingLocalPersonKeepStageSyncedAndUploadRealEdits() async throws {
        let folderA = try await makeFolder("two-revs-pre-a")
        let folderB = try await makeFolder("two-revs-pre-b")
        defer { Task { try? await folderA.close(); try? await folderB.close() } }

        let transferA = SyncMeetingTransfer(database: folderA.db, store: folderA.store, receivedMeetingEditsEnabled: true)
        let transferB = SyncMeetingTransfer(database: folderB.db, store: folderB.store, receivedMeetingEditsEnabled: true)

        let t0 = Date(timeIntervalSince1970: 1_798_500_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t2.addingTimeInterval(60)

        let claireEmail = "claire.transfer@example.com"
        let claireB = try folderB.db.savePerson(email: claireEmail, PersonChanges(name: "Claire Old Calendar"), at: t0).person
        let claireA = try folderA.db.savePerson(email: claireEmail, PersonChanges(name: "Claire Corrected"), at: t1).person
        let bobA = try folderA.db.savePerson(email: "bob.transfer@example.com", PersonChanges(name: "Bob Initial"), at: t1).person

        let (recID, noteID, key) = try await recordAndProcess(
            in: folderA,
            lines: [
                (nil, 0, 2, "Start"),
                (1, 3, 6, "Claire line"),
                (2, 7, 10, "Bob line"),
            ]
        )
        try await folderA.store.assign(.new(claireA.displayName), to: .group(1), in: key,
                                       externalID: claireA.id.uuidString, editedAt: 100, writer: "mac-a")
        try await folderA.store.assign(.new(bobA.displayName), to: .group(2), in: key,
                                       externalID: bobA.id.uuidString, editedAt: 101, writer: "mac-a")
        try await refreshTranscript(in: folderA, recordingID: recID)

        // Rev 1 import: pre-existing local Claire is not recorded as an accepted baseline.
        let rev1 = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 1)
        let import1 = try await transferB.importPackage(rev1, accountHash: "acct-pre", localWriter: "mac-b", now: t1)
        XCTAssertEqual(import1, .applied(noteID: noteID))
        let sync1 = try XCTUnwrap(try folderB.db.syncMeeting(noteID))
        XCTAssertEqual(sync1.stage, .synced)
        XCTAssertNil(sync1.lastAccepted?.peopleNames?[claireB.id.uuidString])
        XCTAssertEqual(
            sync1.lastAccepted?.preservedPeopleNames?[claireB.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Claire Old Calendar", incoming: "Claire Corrected")
        )
        XCTAssertEqual(sync1.lastAccepted?.peopleNames?[bobA.id.uuidString], "Bob Initial")

        // Rev 2 import (Mac A updates title): stage stays synced and preserved pair keeps latest incoming name.
        try folderA.db.rename(noteID, to: "Follow-up Revision 2")
        let rev2 = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 2,
                                                     baseRevision: 1, baseWriter: "mac-a")
        let import2 = try await transferB.importPackage(rev2, accountHash: "acct-pre", localWriter: "mac-b", now: t2)
        XCTAssertEqual(import2, .applied(noteID: noteID))
        let sync2 = try XCTUnwrap(try folderB.db.syncMeeting(noteID))
        XCTAssertEqual(sync2.stage, .synced, "Pre-existing calendar person must not mark received meeting pending on rev 2")
        XCTAssertNil(sync2.lastAccepted?.peopleNames?[claireB.id.uuidString])
        XCTAssertEqual(
            sync2.lastAccepted?.preservedPeopleNames?[claireB.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Claire Old Calendar", incoming: "Claire Corrected")
        )

        // Genuine local edit on accepted person Bob + incoming Rev 3 from Mac A DOES mark pending to upload Bob's rename.
        _ = try folderB.db.updatePerson(bobA.id, PersonChanges(name: "Bob Renamed Locally"), at: t3)
        try folderA.db.rename(noteID, to: "Follow-up Revision 3")
        let rev3 = try await transferA.exportPackage(noteID: noteID, writer: "mac-a", revision: 3,
                                                     baseRevision: 2, baseWriter: "mac-a")
        let import3 = try await transferB.importPackage(rev3, accountHash: "acct-pre", localWriter: "mac-b", now: t3)
        XCTAssertEqual(import3, .applied(noteID: noteID))
        let sync3 = try XCTUnwrap(try folderB.db.syncMeeting(noteID))
        XCTAssertEqual(sync3.stage, .pending, "Real local edit on an accepted person must still queue upload")
        XCTAssertEqual(try folderB.db.person(bobA.id)?.name, "Bob Renamed Locally")
    }
}
