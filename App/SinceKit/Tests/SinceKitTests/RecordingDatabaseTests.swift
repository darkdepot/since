import AppKit
import XCTest
import GRDB
import SinceMeetings
@testable import SinceKit

final class RecordingDatabaseTests: XCTestCase {
    func testPlaudNeverRequestsReservedIDsFromHistoryOrRemotePages() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Synthetic", Date())
        let own = "local:" + UUID().uuidString
        let id = AppDatabase.noteID(for: own)
        try await db.writer.write {
            try $0.execute(sql: "INSERT INTO notes(id,plaudID,start) VALUES (?,?,?)",
                           arguments: [id.uuidString, own, AppDatabase.timestamp(event.start)])
        }
        let collision = try PlaudRecording(id: own, name: "Collision", start: event.start, duration: 30)
        let source = ImportSource([[collision]])
        await source.setTranscript(own, [syntheticTranscript()])
        let importer = PlaudImporter(source: source, database: db)
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: .distantPast, lastSync: nil, lastFullScan: nil),
                                    now: event.start, manual: true)
        try await importer.importPeriod(from: event.start, through: event.start, timeZone: .gmt)
        await source.replacePages([[]])
        _ = try await importer.sync(policy: SyncPolicy(firstLaunch: .distantPast, lastSync: nil, lastFullScan: nil),
                                    now: event.start, manual: true)
        let requests = await source.transcriptIDs
        XCTAssertEqual(requests, [])
        XCTAssertEqual(try db.note(id)?.transcript, "")
    }
}

extension RecordingDatabaseTests {
    func testRollbackRejectsNewSchemaAndRestoresCommittedWALWithoutChangingEngineAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: directory.appending(path: "Recordings")))
        let recorder = try await store.createRecording()
        _ = try await recorder.accept([45, 67, 89], channel: .mic, startUS: 0)
        _ = try await recorder.close(endUS: 125)
        let url = directory.appending(path: "since.sqlite")
        try Self.checkRollback(url)
        let samples = try await store.samples(recorder.id, channel: .mic, range: .init(0, 125)!)
        XCTAssertEqual(samples, [45, 67, 89])
        try await store.close()
    }

    func testFailedBackupPreventsMigrationAndUnknownSchemaIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A valid database name, but the final backup name exceeds NAME_MAX.
        let url = folder.appending(path: String(repeating: "x", count: 214))
        let old = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v20-spaces")
        XCTAssertThrowsError(try AppDatabase(url: url))
        XCTAssertFalse(try old.read { try $0.tableExists("recordingIntents") })
        try old.close()

        let other = folder.appending(path: "newer.sqlite")
        let future = try AppDatabase(url: other)
        try future.writer.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('v99-later')") }
        XCTAssertThrowsError(try AppDatabase(url: other)) { error in
            guard case CardReadError.updateHelper = error else { return XCTFail("Unexpected refusal: \(error)") }
        }
        try future.writer.close()
    }

    private static func checkRollback(_ url: URL) throws {
        let previous = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(previous, upTo: "v20-spaces")
        // The v21 writer ignores unknown identifiers and runs any missing step.
        var old = DatabaseMigrator()
        old.registerMigration("v21-database-markers") { db in
            try db.execute(sql: "CREATE TABLE databaseMarkers(name TEXT PRIMARY KEY NOT NULL, createdAt TEXT NOT NULL) STRICT")
        }
        try old.migrate(previous)
        try previous.write { db in
            try db.execute(sql: "INSERT INTO notes(id, plaudID, title) VALUES (?, 'prior', 'Cobalt')", arguments: [UUID().uuidString])
            try db.execute(sql: "INSERT INTO databaseMarkers VALUES ('fixture','before')")
        }
        let upgraded = try AppDatabase(url: url)
        XCTAssertThrowsError(try old.migrate(previous))
        XCTAssertTrue(try upgraded.writer.read { try $0.tableExists("recordingIntents") })
        XCTAssertTrue(try upgraded.writer.read { try AppDatabase.hasMarker("fixture", in: $0) })
        try previous.close()
        try upgraded.writer.close()
        let reopened = try AppDatabase(url: url)
        try reopened.writer.close()
        let folder = url.deletingLastPathComponent()
        let backups = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("since.sqlite.before-") }
        XCTAssertEqual(backups.count, 1)
        let restored = folder.appending(path: "restored.sqlite")
        try FileManager.default.copyItem(at: XCTUnwrap(backups.first), to: restored)
        let legacy = try DatabasePool(path: restored.path)
        try old.migrate(legacy)
        try legacy.read {
            XCTAssertFalse(try $0.tableExists("recordingIntents"))
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT title FROM notes"), "Cobalt")
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), "v21-database-markers")
        }
    }
}

extension RecordingDatabaseTests {
    @MainActor func testInterruptedBindingRollsBackAndRecoversExactlyOnceAlongsidePlaud() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Synthetic coast", Date().addingTimeInterval(-7200))
        let plaud = try PlaudRecording(id: "field", name: "Field", start: event.start, duration: 30)
        let source = ImportSource([[plaud]])
        await source.setTranscript(plaud.id, [syntheticTranscript()])
        let importer = PlaudImporter(source: source, database: db)
        try await importer.importPeriod(from: event.start, through: event.start, timeZone: .gmt)
        try await db.link(noteID: AppDatabase.noteID(for: plaud.id), to: event)
        let id = UUID(), note = RecordingNote.id(id)
        try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start)
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER refuseLink BEFORE INSERT ON noteMeetings BEGIN SELECT RAISE(ABORT,'fixture'); END")
        }
        do { try await db.attachRecording(id); XCTFail("Expected link failure") } catch {}
        XCTAssertNil(try db.note(note))
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuseLink") }
        try await db.attachRecording(id)
        try await db.attachRecording(id)
        let later = UUID()
        try await db.beginRecording(later, for: CalendarMeeting(event: event), at: event.start.addingTimeInterval(300))
        try await db.attachRecording(later)
        try await importer.importPeriod(from: event.start, through: event.start, timeZone: .gmt)
        let all = try db.meetingSnapshot()
        XCTAssertEqual(all.notes.count, 3)
        XCTAssertEqual(all.links.filter { $0.link == .manual && $0.meetingID == event.meetingID }.count, 3)
        XCTAssertEqual(try db.openMeeting(event), RecordingNote.id(later))
        XCTAssertEqual(try db.note(note)?.plaudID, "local:" + id.uuidString)
        let intents = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(intents, 0)
        let requested = await source.transcriptIDs
        XCTAssertEqual(requested, ["field", "field"])
    }

    @MainActor func testTranscriptReplacesStaleHashAndReachesSearchMCPAndSummary() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Synthetic plan", Date().addingTimeInterval(-7200))
        let id = UUID(), note = RecordingNote.id(id)
        try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start)
        try await db.attachRecording(id)
        XCTAssertEqual(try db.note(note)?.transcriptStatus, .recording)
        try await db.updateRecording(id, status: .processing, seconds: 84)
        XCTAssertEqual(try db.note(note)?.transcriptStatus, .processing)
        try await db.updateRecording(id, status: .failed, seconds: 84)
        XCTAssertEqual(try db.note(note)?.transcriptStatus, .failed)
        let text = try TranscriptFormat.line(speaker: "A*B", seconds: 62.91, text: "Cobalt delivery")
        XCTAssertEqual(text, "**A\\*B** · 01:02\nCobalt delivery\n")
        try await db.updateRecording(id, status: .ready, seconds: 84)
        let silent = try XCTUnwrap(db.note(note))
        XCTAssertEqual(silent.presentedTranscript, .unavailable)
        XCTAssertEqual(try db.transcript(for: silent), .unavailable)
        try await db.updateRecording(id, status: .ready, seconds: 84, text: "stale")
        try await db.updateRecording(id, status: .ready, seconds: 84, text: text)
        let stored = try XCTUnwrap(db.note(note))
        XCTAssertEqual(stored.transcript, text)
        XCTAssertEqual(stored.transcriptSHA256, AppDatabase.hash(text))
        XCTAssertEqual(try db.appSearch("Cobalt").map(\.id), [note])
        XCTAssertTrue(try db.search("stale").isEmpty)
        let model = AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(.distantPast))
        let card = try XCTUnwrap(ResolvedMeetings(snapshot: db.meetingSnapshot()).cardsByID[note])
        let prompt = model.summaryPrompt(for: card)
        XCTAssertTrue(prompt.contains(note.uuidString))
        XCTAssertTrue(prompt.contains("get_transcript"))
        XCTAssertTrue(prompt.contains("save_summary"))
        let socketDirectory = FileManager.default.temporaryDirectory.appending(path: "r-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: socketDirectory) }
        let calendars = CalendarModel(source: MeetingTestSource([event]),
                                      preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                      clock: FakeCalendarClock(Date()))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let lease = try AgentInstanceLock(directory: socketDirectory)
        let socket = try AgentSocketServer(lease: lease) { try await service.respond($0) }
        defer { socket.stop() }
        let server = MCPServer(database: db, now: { Date() }, timeZone: .gmt, socketDirectory: socketDirectory)
        let args = ["meeting": note.uuidString]
        let page = try server.call("get_transcript", args)
        XCTAssertEqual(page["text"] as? String, text)
        let details = try server.call("get_meeting", args)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: [details, page]), as: UTF8.self)
        for value in ["local:", "file://", "/Meetings/", ".wav", id.uuidString] { XCTAssertFalse(wire.contains(value)) }
        let body = try XCTUnwrap(TranscriptUtterance.parse(try XCTUnwrap(page["text"] as? String))?.first?.content)
        _ = try await Task.detached {
            try server.call("save_summary", ["meeting": note.uuidString, "content": "Decision — " + body])
        }.value
        XCTAssertEqual(try server.call("get_meeting", args)["summary"] as? String, "Decision — Cobalt delivery")
        try await db.commitNoteDeletion(stored, at: Date())
        try await db.attachRecording(id)
        try await db.updateRecording(id, status: .ready, seconds: 84, text: text)
        XCTAssertNil(try db.note(note))
        XCTAssertTrue(try db.search("Cobalt").isEmpty)
    }
}

extension RecordingDatabaseTests {
    @MainActor func testPlaudAccountChangeKeepsLocalCardsPendingIntentsAndTombstones() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Cobalt", Date())
        let pending = meetingEvent("Sky", Date().addingTimeInterval(3600))
        let first = UUID(), second = UUID(), deleted = UUID()
        let note = RecordingNote.id(first)
        let remote = try PlaudRecording(id: "old", name: "Old", start: event.start, duration: 15)
        let old = try XCTUnwrap(db.save(recording: remote, transcript: "Imported"))
        try await db.link(noteID: old.id, to: event)
        try await db.beginRecording(first, for: CalendarMeeting(event: event), at: event.start)
        try await db.attachRecording(first)
        try await db.updateRecording(first, status: .ready, seconds: 15, text: "Cobalt")
        try await db.setSummary(id: note, markdown: "Kept")
        try await db.beginRecording(deleted, for: CalendarMeeting(event: event), at: event.start)
        try await db.attachRecording(deleted)
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(deleted))), at: Date())
        try await db.beginRecording(second, for: CalendarMeeting(event: pending), at: pending.start)
        try await db.deleteLocalData()
        XCTAssertNil(try db.note(old.id))
        XCTAssertTrue(try db.search("Imported").isEmpty)
        XCTAssertEqual(try db.note(note)?.transcript, "Cobalt")
        XCTAssertEqual(try db.summary(note)?.body, "Kept")
        XCTAssertTrue(try db.isDeleted(RecordingNote.source(deleted)))
        try await db.attachRecording(second)
        XCTAssertEqual(try db.openMeeting(event), note)
        XCTAssertEqual(try db.openMeeting(pending), RecordingNote.id(second))
        XCTAssertEqual(try db.meetingSnapshot().links.count, 2)
    }
}

extension RecordingDatabaseTests {
    @MainActor func testDeletingLocalRecordingWithoutNotesKeepsPlaudAsOnlyCard() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Amber", Date())
        let remote = try PlaudRecording(id: "field", name: "Field", start: event.start, duration: 15)
        let imported = try XCTUnwrap(db.save(recording: remote, transcript: "Imported"))
        try await db.link(noteID: imported.id, to: event)
        let id = UUID()
        try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start)
        try await db.attachRecording(id)
        try db.notesModel.setBody("Draft", for: RecordingNote.id(id))
        try db.notesModel.setBody("", for: RecordingNote.id(id))
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(id))), at: Date())
        XCTAssertEqual(try db.openMeeting(event), imported.id)
        XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).cards.map(\.id), [imported.id])
    }

    @MainActor func testDeletingLastLocalRecordingReturnsSearchableCalendarNotesEvenWithNewerPlaud() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Amber", Date().addingTimeInterval(-3600))
        let remote = try PlaudRecording(id: "field", name: "Field", start: event.start.addingTimeInterval(120), duration: 15)
        let imported = try XCTUnwrap(db.save(recording: remote, transcript: "Imported"))
        try await db.link(noteID: imported.id, to: event)
        try db.notesModel.setBody("Paper", for: imported.id)
        let first = UUID(), last = UUID()
        for (id, offset, body) in [(first, 0.0, "Cedar"), (last, 60, "Basil")] {
            try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start.addingTimeInterval(offset))
            try await db.attachRecording(id)
            try db.notesModel.setBody(body, for: RecordingNote.id(id))
        }
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(last))), at: Date())
        XCTAssertEqual(try db.openMeeting(event), RecordingNote.id(first))
        XCTAssertEqual(try db.notesModel.body(for: RecordingNote.id(first)), "Cedar\n\nBasil")
        XCTAssertEqual(try db.notesModel.body(for: imported.id), "Paper")
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(first))), at: Date())
        XCTAssertEqual(try db.notesModel.body(for: imported.id), "Paper")
        XCTAssertEqual(try db.notesModel.body(for: event.meetingID), "Cedar\n\nBasil")
        XCTAssertEqual(try db.openMeeting(event), event.meetingID)
        XCTAssertEqual(try db.appSearch("Basil").map(\.id), [event.meetingID])
        XCTAssertEqual(try db.appSearch("Paper").map(\.id), [imported.id])
        try await db.deleteLocalData()
        XCTAssertNil(try db.note(imported.id))
        XCTAssertEqual(try db.appSearch("Basil").map(\.id), [event.meetingID])
    }

    @MainActor func testDeleteAppendsOnlyOwnerNotesToNewestRemainingRecordingThenCalendar() async throws {
        let db = try AppDatabase(url: nil)
        let meeting = CalendarMeeting(event: meetingEvent("Amber", Date()))
        let first = UUID(), last = UUID(), middle = UUID()
        for (id, offset, text) in [(first, 0.0, "First"), (last, 120, "Last"), (middle, 60, "Middle")] {
            try await db.beginRecording(id, for: meeting, at: Date().addingTimeInterval(offset))
            try await db.attachRecording(id)
            try await db.updateRecording(id, status: .ready, seconds: 20, text: "Speech")
            try db.notesModel.setBody(text, for: RecordingNote.id(id))
        }
        let note = try XCTUnwrap(db.note(RecordingNote.id(middle)))
        try await db.setSummary(id: note.id, markdown: "Private summary")
        let editor = NSTextView()
        try db.notesModel.mountTestEditor(editor, to: note.id)
        editor.string = "Pending"
        XCTAssertTrue(db.notesModel.isDirty)
        try await db.commitNoteDeletion(note, at: Date())
        try await db.commitNoteDeletion(note, at: Date())
        XCTAssertNil(try db.note(note.id))
        XCTAssertNil(try db.summary(note.id))
        XCTAssertNil(try db.summary(RecordingNote.id(last)))
        XCTAssertEqual(try db.notesModel.body(for: RecordingNote.id(last)), "Last\n\nPending")
        XCTAssertEqual(try db.notesModel.body(for: RecordingNote.id(first)), "First")
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(last))), at: Date())
        try await db.commitNoteDeletion(XCTUnwrap(db.note(RecordingNote.id(first))), at: Date())
        XCTAssertEqual(try db.notesModel.body(for: meeting.id), "First\n\nLast\n\nPending")
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [meeting.id])
        XCTAssertEqual(try db.appSearch("Pending").map(\.id), [meeting.id])
    }
}

extension RecordingDatabaseTests {
    @MainActor func testCallMigrationBacksUpV22AndKeepsMeetingIntentAndNote() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "since.sqlite")
        let meeting = CalendarMeeting(event: meetingEvent("Harbor", calendarDate("2026-11-10T14:00:00Z")))
        let prior = UUID(), pending = UUID()
        let old = try DatabasePool(path: file.path)
        try AppDatabase.migrator.migrate(old, upTo: "v22-recording-intents")
        try await old.write { db in
            try AppDatabase.store(meeting, in: db, profileColor: .gray)
            try db.execute(sql: """
                INSERT INTO notes(id, plaudID, title, transcript) VALUES (?, ?, 'Coast', 'Saved text');
                INSERT INTO recordingIntents VALUES (?, ?, ?);
                """, arguments: [RecordingNote.id(prior).uuidString, RecordingNote.source(prior),
                                 pending.uuidString, meeting.id.uuidString, meeting.start])
        }
        try old.close()

        let db = try AppDatabase(url: file)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("since.sqlite.before-\(expectedLatestAppMigrationID)-") })
        let copy = try DatabaseQueue(path: backup.path)
        try await copy.read {
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), "v22-recording-intents")
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT meetingID FROM recordingIntents"), meeting.id.uuidString)
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT transcript FROM notes"), "Saved text")
        }
        try copy.close()
        try await db.attachRecording(pending)
        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.links, [NoteMeeting(noteID: RecordingNote.id(pending), meetingID: meeting.id, link: .manual)])
        XCTAssertEqual(try db.note(RecordingNote.id(pending))?.title, meeting.title)
        XCTAssertEqual(try db.note(RecordingNote.id(prior))?.transcript, "Saved text")
        try await db.writer.read {
            XCTAssertEqual(try Int.fetchOne($0, sql: "SELECT count(*) FROM notes WHERE callApp IS NULL"), 2)
        }
        try db.writer.close()
    }
}

extension RecordingDatabaseTests {
    @MainActor func testCallAppAndTimeSurviveFailedAttachRecoveryAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "since.sqlite")
        let id = UUID(), note = RecordingNote.id(id)
        let start = calendarDate("2026-11-10T14:50:00Z")
        let db = try AppDatabase(url: file)
        try await db.beginRecording(id, for: nil, at: start, callApp: "Telegram")
        try await db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER failBinding BEFORE DELETE ON recordingIntents
                BEGIN SELECT RAISE(ABORT,'fixture'); END
                """)
        }
        do { try await db.attachRecording(id); XCTFail("Expected rollback") } catch is DatabaseError {}
        XCTAssertNil(try db.note(note))
        try await db.writer.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT callTitle FROM recordingIntents"), "Telegram call")
            try db.execute(sql: "DROP TRIGGER failBinding")
        }
        try await db.attachRecording(id, recoveredStart: start.addingTimeInterval(30))
        try await db.updateRecording(id, status: .ready, seconds: 12, text: "Coast")
        try db.writer.close()

        let reopened = try AppDatabase(url: file)
        try await reopened.attachRecording(id, recoveredStart: .distantPast)
        let stored = try XCTUnwrap(reopened.note(note))
        XCTAssertEqual(stored.title, "Telegram call")
        XCTAssertEqual(stored.date, start)
        XCTAssertEqual(stored.callApp, "Telegram")
        let snapshot = try reopened.meetingSnapshot()
        XCTAssertEqual(snapshot.notes.map(\.callApp), ["Telegram"])
        XCTAssertTrue(snapshot.meetings.isEmpty)
        XCTAssertTrue(snapshot.links.isEmpty)
        let count = try await reopened.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingIntents") }
        XCTAssertEqual(count, 0)
        try reopened.writer.close()
    }

    @MainActor func testUnlinkedIntentDoesNotBreakReconcileOrPlaudCleanup() async throws {
        let db = try AppDatabase(url: nil)
        let now = calendarDate("2026-11-10T14:50:00Z")
        let pending = meetingEvent("Pending", now)
        let obsolete = meetingEvent("Obsolete", now)
        let imported = meetingEvent("Imported", now)
        let call = UUID(), calendar = UUID()
        try await db.beginRecording(calendar, for: CalendarMeeting(event: pending), at: now)
        try await db.beginRecording(call, for: nil, at: now)
        _ = try db.openMeeting(obsolete)
        let reconciler = MeetingReconciler(source: MeetingTestSource([]), database: db)
        let context = ReconcileContext(now: now, timeZone: .gmt, firstLaunch: now, lastReconcile: nil,
                                       startup: false, disabledIDs: [])
        _ = try await reconciler.reconcile(context)
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [pending.meetingID])
        let remote = try PlaudRecording(id: "old", name: "Old", start: now, duration: 15)
        let old = try XCTUnwrap(db.save(recording: remote, transcript: "Imported"))
        try await db.link(noteID: old.id, to: imported)
        try await db.deleteLocalData()
        XCTAssertNil(try db.note(old.id))
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [pending.meetingID])
        try await db.attachRecording(call)
        try await db.attachRecording(calendar)
        let saved = try XCTUnwrap(db.note(RecordingNote.id(call)))
        XCTAssertEqual(saved.title, "Call")
        XCTAssertEqual(saved.date, now)
        XCTAssertNil(saved.callApp)
        XCTAssertEqual(try db.meetingSnapshot().links, [
            NoteMeeting(noteID: RecordingNote.id(calendar), meetingID: pending.meetingID, link: .manual)
        ])
    }
}

extension RecordingDatabaseTests {
    @MainActor func testContinuationMigrationBacksUpCallIntentsAndCascadeRemovesOnlyOriginalDividers() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "since.sqlite")
        let old = try DatabasePool(path: file.path)
        try AppDatabase.migrator.migrate(old, upTo: "v23-call-notes")
        let first = UUID()
        try await old.write { db in
            try db.execute(sql: """
                INSERT INTO recordingIntents(recordingID,startedAt,callTitle,callApp)
                VALUES (?,?,'Fixture call','Fixture')
                """, arguments: [first.uuidString, AppDatabase.timestamp(Date())])
        }
        try old.close()
        let db = try AppDatabase(url: file)
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("since.sqlite.before-\(expectedLatestAppMigrationID)-") })
        let backup = try DatabaseQueue(path: copy.path)
        try await backup.read { db in
            XCTAssertFalse(try db.tableExists("recordingContinuations"))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT recordingID FROM recordingIntents"), first.uuidString)
        }
        try backup.close()
        try await db.attachRecording(first)
        let note = try XCTUnwrap(db.note(RecordingNote.id(first)))
        XCTAssertEqual(note.title, "Fixture call")
        let link = RecordingContinuation(id: UUID(), original: first, offsetUS: 120_000, gapUS: 60_000_000)
        try await db.beginRecording(link.id, for: nil, at: Date(), continuation: link)
        try await db.attachRecording(link.id, recoveredStart: Date())
        XCTAssertNil(try db.note(RecordingNote.id(link.id)))
        try await db.completeContinuation(link)
        try await db.discardUnstartedIntents(keeping: [first])
        let completed = try await db.recordingContinuations(completedFor: first)
        XCTAssertEqual(completed, [link])
        try await db.commitNoteDeletion(note, at: Date())
        let after = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM recordingContinuations") }
        XCTAssertEqual(after, 0)
        try db.writer.close()
    }
}
