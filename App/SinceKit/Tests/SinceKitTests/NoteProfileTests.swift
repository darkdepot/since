import XCTest
import GRDB
@testable import SinceKit

@MainActor final class NoteProfileTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private func note(_ db: AppDatabase, _ id: String = "profile") throws -> NoteRecord {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: id, name: "Plaud original", start: now.addingTimeInterval(-7200), duration: 60), transcript: "Transcript"))
    }
    private func card(_ db: AppDatabase, _ id: UUID) throws -> NoteFeedItem {
        try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(id.uuidString)
    }
    private func profile(_ db: AppDatabase, _ id: UUID) throws -> NoteProfile {
        try XCTUnwrap(db.meetingSnapshot().profiles[id])
    }
    private func counter(_ db: AppDatabase) throws -> Int64 {
        try db.writer.read { try XCTUnwrap(Int64.fetchOne($0, sql: "SELECT value FROM writeCounter WHERE id = 1")) }
    }
    private func titleSeq(_ db: AppDatabase, _ id: UUID) throws -> Int64? {
        try db.writer.read { try Int64.fetchOne($0, sql: "SELECT seq FROM noteTitles WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func invariant(_ db: AppDatabase, file: StaticString = #filePath, line: UInt = #line) throws {
        try db.writer.read { database in
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM (SELECT id FROM notes UNION SELECT id FROM meetings) AS cards LEFT JOIN noteProfiles USING(id) WHERE noteProfiles.id IS NULL"), 0, file: file, line: line)
        }
    }
    private func materialize(_ db: AppDatabase, _ event: CalendarEvent) throws {
        try db.updateCard(event.meetingID, materializing: CalendarMeeting(event: event))
        try invariant(db)
    }
    private func link(_ path: String, _ db: AppDatabase, _ note: NoteRecord, _ event: CalendarEvent) async throws {
        switch path {
        case "link": try await db.link(noteID: note.id, to: event)
        case "attach": try await db.attach(noteID: note.id, to: event.meetingID)
        case "import": try await db.autoLinkImported(noteID: note.id, events: [event], enabledIDs: [event.calendarID])
        default:
            _ = try await MeetingReconciler(source: MeetingTestSource([event]), database: db).reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: []))
        }
        try invariant(db)
    }

    func testFreshSchemaStoresProfilesAndCounter() throws {
        let database = try AppDatabase(url: nil)
        try database.writer.read { db in
            for table in ["noteProfiles", "writeCounter"] {
                XCTAssertTrue(try db.tableExists(table))
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT strict FROM pragma_table_list WHERE name = ?", arguments: [table]), 1)
            }
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA table_info(noteProfiles)").map { $0["name"] as String }, ["id", "tileColor", "description", "descriptionSeq", "icon", "iconSeq"])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT value FROM writeCounter WHERE id = 1"), 0)
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO writeCounter VALUES (2, 0)"))
        }
        XCTAssertEqual(NoteTileColor.allCases.map(\.rawValue), ["gray", "slate", "indigo", "blue", "teal", "green", "yellow", "purple", "red"])
    }

    func testAllLinkPathsMergeEachFieldBySequenceIncludingExplicitClears() async throws {
        for path in ["link", "attach", "import", "reconcile"] {
            for scenario in ["untouched", "cleared", "sourceLater", "targetLater", "split"] {
                let db = try AppDatabase(url: nil, profileColor: { .red })
                let note = try note(db, path + scenario), event = meetingEvent(path + scenario, note.date)
                try materialize(db, event)
                try db.updateCard(event.meetingID, title: "Meeting title", description: "Meeting description", icon: .emoji("📅"))
                if scenario != "untouched" {
                    try db.updateCard(note.id, title: scenario == "cleared" ? "" : "Recording title", description: scenario == "cleared" ? "" : "Recording description", icon: scenario == "cleared" ? .clear : .emoji("🎙️"))
                }
                if scenario == "sourceLater" { try db.updateCard(event.meetingID, title: "Later title", description: "Later description", icon: .emoji("🧑🏽‍💻")) }
                if scenario == "split" { try db.updateCard(event.meetingID, icon: .emoji("🧑🏽‍💻")) }
                let source = try profile(db, event.meetingID), target = try profile(db, note.id)
                let sourceTitleSeq = try XCTUnwrap(titleSeq(db, event.meetingID)), targetTitleSeq = try titleSeq(db, note.id)
                try await link(path, db, note, event)
                let merged = try card(db, note.id), stored = try profile(db, note.id)
                let sourceWins = scenario == "untouched" || scenario == "sourceLater"
                XCTAssertEqual(merged.title, scenario == "cleared" ? event.title : sourceWins ? (scenario == "sourceLater" ? "Later title" : "Meeting title") : "Recording title", path + scenario)
                XCTAssertEqual(stored.description, sourceWins ? source.description : target.description, path + scenario)
                XCTAssertEqual(stored.descriptionSeq, sourceWins ? source.descriptionSeq : target.descriptionSeq)
                XCTAssertEqual(stored.icon, sourceWins || scenario == "split" ? source.icon : target.icon)
                XCTAssertEqual(stored.iconSeq, sourceWins || scenario == "split" ? source.iconSeq : target.iconSeq)
                XCTAssertEqual(try titleSeq(db, note.id), sourceWins ? sourceTitleSeq : targetTitleSeq)
                let emptied = try profile(db, event.meetingID)
                XCTAssertNil(emptied.description); XCTAssertNil(emptied.icon)
                XCTAssertEqual(emptied.descriptionSeq, 0); XCTAssertEqual(emptied.iconSeq, 0)
                XCTAssertNil(try titleSeq(db, event.meetingID))
                // Agent writes through the old calendar id after the identity move.
                try db.updateCard(event.meetingID, description: "Agent after link")
                XCTAssertEqual(try card(db, note.id).description, "Agent after link")
                XCTAssertNil(try profile(db, event.meetingID).description)
            }
        }
    }

    func testConsecutiveWritesAndRenameUseOneStrictlyIncreasingCounterAndOmissionDoesNotWrite() throws {
        let db = try AppDatabase(url: nil), note = try note(db)
        let initial = try profile(db, note.id)
        XCTAssertNil(initial.description); XCTAssertNil(initial.icon); XCTAssertEqual(initial.descriptionSeq, 0)
        try db.updateCard(note.id, title: "First", description: "First", icon: .emoji("🇮🇩"))
        let first = try profile(db, note.id), firstTitle = try XCTUnwrap(titleSeq(db, note.id))
        XCTAssertLessThan(firstTitle, first.descriptionSeq); XCTAssertLessThan(first.descriptionSeq, first.iconSeq)
        try db.updateCard(note.id, description: "", icon: .clear)
        let second = try profile(db, note.id)
        XCTAssertEqual(second.description, ""); XCTAssertEqual(second.icon, "")
        XCTAssertGreaterThan(second.descriptionSeq, first.iconSeq); XCTAssertGreaterThan(second.iconSeq, second.descriptionSeq)
        XCTAssertEqual(try titleSeq(db, note.id), firstTitle)
        XCTAssertEqual(try card(db, note.id).title, "First")
        let before = try counter(db)
        try db.updateCard(note.id)
        XCTAssertEqual(try counter(db), before)
        try db.rename(note.id, to: "Renamed")
        XCTAssertEqual(try titleSeq(db, note.id), before + 1)
        try db.updateCard(note.id, title: "")
        XCTAssertEqual(try card(db, note.id).title, "Plaud original")
        XCTAssertGreaterThan(try XCTUnwrap(titleSeq(db, note.id)), before + 1)
    }

    func testMaterializationAndClearTitleAreAtomicAndLucideDefaultsToDisplayedColor() async throws {
        let db = try AppDatabase(url: nil, profileColor: { .blue })
        let event = meetingEvent("Future", now.addingTimeInterval(3600))
        XCTAssertThrowsError(try db.updateCard(event.meetingID, title: "Ghost")) { guard case CardReadError.notFound = $0 else { return XCTFail("\($0)") } }
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        XCTAssertEqual(try counter(db), 0)
        let cleared = try db.updateCard(event.meetingID, title: "", icon: .lucide("calendar"), materializing: CalendarMeeting(event: event))
        XCTAssertEqual(cleared.title, "Future"); XCTAssertEqual(cleared.icon, "lucide:calendar:blue"); XCTAssertEqual(cleared.tileColor, .blue)
        XCTAssertGreaterThan(try XCTUnwrap(titleSeq(db, event.meetingID)), 0)
        try db.updateCard(event.meetingID, title: "Owner title")
        XCTAssertEqual(try card(db, event.meetingID).title, "Owner title")
        try db.updateCard(event.meetingID, description: "Agent only")
        XCTAssertEqual(try card(db, event.meetingID).title, "Owner title")
        try db.updateCard(event.meetingID, title: "Agent title")
        XCTAssertEqual(try card(db, event.meetingID).title, "Agent title")
        let note = try note(db)
        try await db.link(noteID: note.id, to: event)
        XCTAssertEqual(try card(db, note.id).title, "Agent title")
        try db.updateCard(event.meetingID, title: "")
        XCTAssertEqual(try card(db, note.id).title, "Future")
        try invariant(db)
        let absent = UUID()
        XCTAssertThrowsError(try db.updateCard(absent, title: "Wrong", materializing: CalendarMeeting(event: event)))
        XCTAssertNil(try titleSeq(db, absent))
    }

    func testInvalidTextRejectsWholeUpdateWithoutMaterializingOrAdvancingCounter() throws {
        let db = try AppDatabase(url: nil), note = try note(db)
        let event = meetingEvent("Invalid", now)
        for text in ["a\nb", "a\rb", "tail\n", "\u{2028}", String(repeating: "я", count: 201)] {
            for field in ["title", "description"] {
                let before = try counter(db)
                XCTAssertThrowsError(try db.updateCard(event.meetingID, title: field == "title" ? text : "Valid", description: field == "description" ? text : "Valid", materializing: CalendarMeeting(event: event))) {
                    XCTAssertEqual(($0 as? CardUpdateError)?.code, "invalid_request")
                }
                XCTAssertEqual(try counter(db), before)
                XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
            }
        }
        let cluster = "👩🏽‍💻"
        let updated = try db.updateCard(note.id, title: "  Trimmed \t", description: " \t" + String(repeating: cluster, count: 200) + "  ")
        XCTAssertEqual(updated.title, "Trimmed"); XCTAssertEqual(updated.description?.count, 200)
        XCTAssertThrowsError(try db.updateCard(note.id, title: "Changed", description: "bad\nline"))
        XCTAssertEqual(try card(db, note.id).title, "Trimmed")
    }

    func testColorLifecycleRelinkTwoRecordingsAndDeletionNeverRewriteStoredColors() async throws {
        let db = try AppDatabase(url: nil, profileColor: { .red })
        let note = try note(db), second = try self.note(db, "second")
        let a = meetingEvent("A", note.date), b = meetingEvent("B", now.addingTimeInterval(-3600))
        try materialize(db, a); try materialize(db, b)
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE noteProfiles SET tileColor = 'blue' WHERE id = ?", arguments: [a.meetingID.uuidString])
            try database.execute(sql: "UPDATE noteProfiles SET tileColor = 'green' WHERE id = ?", arguments: [b.meetingID.uuidString])
        }
        try db.updateCard(a.meetingID, description: "Only first gets this", icon: .emoji("📅"))
        try await db.link(noteID: note.id, to: a)
        try await db.link(noteID: second.id, to: a)
        XCTAssertEqual(try card(db, note.id).description, "Only first gets this")
        XCTAssertNil(try card(db, second.id).description)
        for id in [note.id, second.id] { XCTAssertEqual(try card(db, id).tileColor, .blue); XCTAssertEqual(try profile(db, id).tileColor, .red) }
        let icon = try db.updateCard(note.id, icon: .lucide("phone"))
        XCTAssertEqual(icon.icon, "lucide:phone:blue")
        try db.rename(note.id, to: "New letter"); try db.updateCard(note.id, icon: .clear)
        XCTAssertEqual(try card(db, note.id).tileColor, .blue)
        try await db.link(noteID: note.id, to: b)
        XCTAssertEqual(try card(db, note.id).tileColor, .green)
        XCTAssertEqual(try profile(db, note.id).tileColor, .red)
        XCTAssertEqual(try profile(db, a.meetingID).tileColor, .blue)
        XCTAssertEqual(try profile(db, b.meetingID).tileColor, .green)
        // Both raw DELETE triggers and app deletion must remove the profile.
        try await db.delete(note); try await db.delete(second)
        XCTAssertNil(try db.meetingSnapshot().profiles[note.id]); XCTAssertNil(try db.meetingSnapshot().profiles[second.id])
        XCTAssertEqual(try card(db, a.meetingID).tileColor, .blue); XCTAssertEqual(try card(db, b.meetingID).tileColor, .green)
        try db.updateCard(a.meetingID, title: "Delete me")
        try await db.writer.write { try $0.execute(sql: "DELETE FROM meetings WHERE id = ?", arguments: [a.meetingID.uuidString]) }
        XCTAssertNil(try db.meetingSnapshot().profiles[a.meetingID]); XCTAssertNil(try titleSeq(db, a.meetingID))
        try invariant(db)
    }

    func testReimportPreservesAllFieldsAndSequenceWithRecursiveDeleteTriggersEnabled() throws {
        let db = try AppDatabase(url: nil, profileColor: { .purple }), note = try note(db)
        try db.writer.write { try $0.execute(sql: "PRAGMA recursive_triggers = ON") }
        try db.updateCard(note.id, title: "Custom", description: "Description", icon: .lucide("book", color: .yellow))
        let before = try profile(db, note.id), seq = try titleSeq(db, note.id)
        for _ in 0..<2 { _ = try self.note(db) }
        try db.rename(note.id, to: "Rename")
        let renamedSeq = try titleSeq(db, note.id)
        XCTAssertGreaterThan(try XCTUnwrap(renamedSeq), try XCTUnwrap(seq))
        _ = try self.note(db)
        XCTAssertEqual(try profile(db, note.id), before)
        XCTAssertEqual(try titleSeq(db, note.id), renamedSeq)
        XCTAssertEqual(try card(db, note.id).title, "Rename")
        try db.writer.write { try $0.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [note.id.uuidString]) }
        XCTAssertNil(try db.meetingSnapshot().profiles[note.id])
    }

    func testReconcileRetainsDecoratedCalendarRowsButColorAloneDoesNotKeepDeletedEvents() async throws {
        let db = try AppDatabase(url: nil)
        let events = ["description", "icon", "title", "color", "cleared"].map { meetingEvent($0, now.addingTimeInterval(-7200)) }
        for event in events { try materialize(db, event) }
        try db.updateCard(events[0].meetingID, description: "Keep")
        try db.updateCard(events[1].meetingID, icon: .emoji("📅"))
        try db.updateCard(events[2].meetingID, title: "Keep title")
        try db.updateCard(events[4].meetingID, title: "", description: "", icon: .clear)
        _ = try await MeetingReconciler(source: MeetingTestSource(), database: db).reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: []))
        XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.id)), Set(events.prefix(3).map(\.meetingID)))
        XCTAssertEqual(Set(try db.meetingSnapshot().profiles.keys), Set(events.prefix(3).map(\.meetingID)))
        try invariant(db)
        try await db.deleteLocalData()
        XCTAssertTrue(try db.meetingSnapshot().profiles.isEmpty)
    }

    func testProfilesCreatedOnEveryInsertionPathAndRejectedInsertionRollsBackCard() async throws {
        for path in ["link", "import", "reconcile"] {
            let db = try AppDatabase(url: nil, profileColor: { .teal }), note = try note(db, path)
            let event = meetingEvent(path, note.date)
            try invariant(db)
            try await link(path, db, note, event)
            XCTAssertEqual(try profile(db, event.meetingID).tileColor, .teal)
        }
        let reconciled = try AppDatabase(url: nil, profileColor: { .indigo })
        let unrecorded = meetingEvent("No recording", now.addingTimeInterval(-7200))
        _ = try await MeetingReconciler(source: MeetingTestSource([unrecorded]), database: reconciled).reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: []))
        XCTAssertEqual(try card(reconciled, unrecorded.meetingID).tileColor, .indigo)
        try invariant(reconciled)
        let db = try AppDatabase(url: nil)
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_profile BEFORE INSERT ON noteProfiles BEGIN SELECT RAISE(ABORT, 'reject profile'); END") }
        XCTAssertThrowsError(try db.save(recording: PlaudRecording(id: "rejected", name: "Rejected", start: now, duration: 60), transcript: "Text"))
        XCTAssertTrue(try db.notes().isEmpty)
        let event = meetingEvent("Rollback", now)
        XCTAssertThrowsError(try db.updateCard(event.meetingID, title: "Fail", materializing: CalendarMeeting(event: event)))
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        XCTAssertTrue(try db.meetingSnapshot().profiles.isEmpty)
        XCTAssertEqual(try counter(db), 0)
    }

    func testFieldFailureRollsBackEarlierFieldAndCounter() throws {
        let db = try AppDatabase(url: nil), note = try note(db)
        try db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_icon BEFORE UPDATE OF icon ON noteProfiles BEGIN SELECT RAISE(ABORT, 'reject icon'); END") }
        XCTAssertThrowsError(try db.updateCard(note.id, title: "No commit", description: "No commit", icon: .clear))
        XCTAssertNil(try titleSeq(db, note.id)); XCTAssertNil(try profile(db, note.id).description)
        XCTAssertEqual(try counter(db), 0)
    }

    func testLegacyTitleZeroTiePrefersRecordingAndAbsentRowLosesToMeetingTitle() async throws {
        for legacyTarget in [false, true] {
            let db = try AppDatabase(url: nil), note = try note(db)
            let event = meetingEvent("Calendar", note.date)
            try materialize(db, event)
            try await db.writer.write { database in
                try database.execute(sql: "INSERT INTO noteTitles(id, title) VALUES (?, 'Legacy meeting')", arguments: [event.meetingID.uuidString])
                if legacyTarget { try database.execute(sql: "INSERT INTO noteTitles(id, title) VALUES (?, 'Legacy recording')", arguments: [note.id.uuidString]) }
            }
            try await db.link(noteID: note.id, to: event)
            XCTAssertEqual(try card(db, note.id).title, legacyTarget ? "Legacy recording" : "Legacy meeting")
            XCTAssertEqual(try titleSeq(db, note.id), 0)
        }
    }

    func testMigrationBackfillsColorsOnceAndPreservesSummaryNotesLinksAndLegacyTitles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("profile-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("since.sqlite"), noteID = UUID(), meetingID = UUID()
        do {
            let writer = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(writer, upTo: "v7-note-links")
            try writer.write { db in
                try db.execute(sql: "INSERT INTO notes(id, plaudID, title, transcript) VALUES (?, 'old', 'Plaud', 'Transcript')", arguments: [noteID.uuidString])
                try db.execute(sql: "INSERT INTO meetings(id, title) VALUES (?, 'Calendar')", arguments: [meetingID.uuidString])
                try db.execute(sql: "INSERT INTO noteTitles(id, title) VALUES (?, 'Legacy title')", arguments: [noteID.uuidString])
                try db.execute(sql: "INSERT INTO noteSummaries VALUES (?, 'Summary', 'time'); INSERT INTO noteBodies VALUES (?, 'Notes', 'time')", arguments: [noteID.uuidString, noteID.uuidString])
                try db.execute(sql: "INSERT INTO noteLinks VALUES (?, ?, 'https://example.com', 'https://example.com', 'Link', 'time')", arguments: [UUID().uuidString, noteID.uuidString])
            }
        }
        var colors: [UUID: NoteProfile] = [:]
        do {
            let db = try AppDatabase(url: url)
            colors = try db.meetingSnapshot().profiles
            XCTAssertEqual(Set(colors.keys), [noteID, meetingID])
            XCTAssertEqual(try card(db, noteID).title, "Legacy title"); XCTAssertEqual(try titleSeq(db, noteID), 0)
            XCTAssertEqual(try db.summary(noteID)?.body, "Summary"); XCTAssertEqual(try db.notesModel.body(for: noteID), "Notes")
            XCTAssertEqual(try db.links(for: noteID).first?.title, "Link")
            XCTAssertEqual(try db.note(noteID)?.transcript, "Transcript")
            try invariant(db)
        }
        let reopened = try AppDatabase(url: url)
        XCTAssertEqual(try reopened.meetingSnapshot().profiles, colors)
    }

    func testExternallyInsertedRowsReadGrayWithoutCreatingProfilesAndSnapshotsAreBounded() throws {
        let db = try AppDatabase(url: nil), id = UUID()
        try db.writer.write { try $0.execute(sql: "INSERT INTO meetings(id, title) VALUES (?, 'External')", arguments: [id.uuidString]) }
        XCTAssertEqual(try card(db, id).tileColor, .gray)
        XCTAssertNil(try card(db, id).description); XCTAssertTrue(try db.meetingSnapshot().profiles.isEmpty)
        let note = try note(db)
        let snapshot = try db.writer.read { try AppDatabase.fetchMeetingSnapshot($0, matching: note.id) }
        XCTAssertEqual(Set(snapshot.profiles.keys), [note.id])
    }
}
