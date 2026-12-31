import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import MeetKit

/// A Coming up meeting opens its card, its Notes stay with it and search finds them.
@MainActor final class ComingUpNotes204Tests: XCTestCase {
    private let now = calendarDate("2026-11-10T12:00:00Z")
    private var first: Date { now.addingTimeInterval(-90 * 86_400) }

    private func event(_ id: String, _ start: Date, calendar: String = "a", title: String? = nil) -> CalendarEvent {
        CalendarEvent(calendarItemExternalID: id, occurrenceStart: nil, calendarID: calendar, calendarTitle: "Work",
                      title: title ?? id, start: start, end: start.addingTimeInterval(3600), isAllDay: false, isDeclined: false,
                      hasRecurrenceRules: false, isDetached: false, attendees: ["Guest One", "Guest Two"])
    }
    private func context(_ date: Date) -> ReconcileContext {
        .init(now: date, timeZone: .gmt, firstLaunch: first, lastReconcile: nil, startup: false, disabledIDs: [])
    }
    private func setup(_ db: MeetDatabase, _ source: MeetingTestSource, clock: FakeCalendarClock) -> (MeetModel, CalendarModel) {
        let preferences = MemoryFeedPreferences(first)
        preferences.automaticSync = false
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: preferences, timeZone: .gmt, now: { clock.now })
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "test-coming-up-" + UUID().uuidString)!), clock: clock)
        model.configureMeetings(calendars)
        return (model, calendars)
    }
    private func eventually(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<400 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
    private func integrity(_ db: MeetDatabase, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try db.writer.write { db in
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)")
            try db.execute(sql: "INSERT INTO noteBodies_fts(noteBodies_fts, rank) VALUES ('integrity-check', 1)")
        }, file: file, line: line)
    }
    private func search(_ db: MeetDatabase, _ query: String) throws -> [UUID] { try db.appSearch(query).map(\.id) }
    private func notes(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try MeetDatabase.noteBodies(for: [id], in: $0) }[id]
    }
    private func write(_ db: MeetDatabase, _ block: (Database) throws -> Void) throws { try db.writer.write(block) }
    private func triggers(_ db: MeetDatabase) throws -> [String] {
        try db.writer.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'noteBodies_fts%' ORDER BY name") }
    }

    // MARK: openMeeting and reconcile

    func testOpeningAnUpcomingMeetingStoresOneRowAndReconcileKeepsItsNotes() async throws {
        let db = try MeetDatabase(url: nil)
        let upcoming = event("standup", now.addingTimeInterval(3600))
        let id = try db.openMeeting(upcoming)
        XCTAssertEqual(id, upcoming.meetingID, "uuid v5 of the external id and the occurrence start")
        XCTAssertEqual(try db.openMeeting(upcoming), id)
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [id], "Reopening creates no second row")
        XCTAssertEqual(try db.meetingSnapshot().meetings.first?.title, "standup")
        try db.notesModel.setBody("Сначала agenda", for: id)

        let source = MeetingTestSource([upcoming])
        let engine = MeetingReconciler(source: source, database: db)
        // During and after the meeting reconcile finds the same row and only updates it.
        _ = try await engine.reconcile(context(now.addingTimeInterval(4000)))
        _ = try await engine.reconcile(context(now.addingTimeInterval(8000)))
        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.meetings.map(\.id), [id])
        XCTAssertEqual(try notes(db, id), "Сначала agenda")
        let feed = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: first, now: now.addingTimeInterval(8000), timeZone: .gmt)
        XCTAssertEqual(feed.map(\.id), [id], "After the end the same card is in the feed")
        XCTAssertTrue(MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: first, now: now, timeZone: .gmt).isEmpty,
                      "The feed rule endDate <= now is unchanged")
    }

    func testEventRemovedFromCalendarDeletesOnlyRowsWithoutNotesOrSummary() async throws {
        let db = try MeetDatabase(url: nil)
        let empty = event("empty", now.addingTimeInterval(3600))
        let noted = event("noted", now.addingTimeInterval(7200))
        let summarized = event("summarized", now.addingTimeInterval(10800))
        for item in [empty, noted, summarized] { try db.openMeeting(item) }
        try db.notesModel.setBody("Keep these notes", for: noted.meetingID)
        try await db.setSummary(id: summarized.meetingID, markdown: "Keep this summary")
        let source = MeetingTestSource([])
        _ = try await MeetingReconciler(source: source, database: db).reconcile(context(now))
        XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.id)), [noted.meetingID, summarized.meetingID])
    }

    func testAppendNotesForAnUpcomingMeetingWithoutRowCreatesItOnce() async throws {
        let db = try MeetDatabase(url: nil)
        let upcoming = event("planning", now.addingTimeInterval(3600))
        let calendars = CalendarModel(source: MeetingTestSource([upcoming]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "test-coming-up-agent-" + UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        func append(_ text: String) async throws -> [String: Any] {
            try await service.respond(["operation": "append_notes", "meeting": upcoming.meetingID.uuidString, "text": text,
                                       "protocol": AgentChannel.version, "migration": MeetDatabase.latestMigration])
        }
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty)
        let added = try await append("Agenda from the agent")
        XCTAssertEqual(added["status"] as? String, "added")
        XCTAssertEqual(added["id"] as? String, upcoming.meetingID.uuidString)
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [upcoming.meetingID])
        let again = try await append("Agenda from the agent")
        XCTAssertEqual(again["status"] as? String, "already_added")
        XCTAssertEqual(try db.meetingSnapshot().meetings.count, 1)
        XCTAssertEqual(try notes(db, upcoming.meetingID), "Agenda from the agent")
        do { _ = try await append("Nowhere"); _ = try await service.respond(["operation": "append_notes", "meeting": UUID().uuidString, "text": "x",
                "protocol": AgentChannel.version, "migration": MeetDatabase.latestMigration]); XCTFail("Unknown meeting accepted") }
        catch { XCTAssertEqual((error as? MeetReadError)?.code, "meeting_not_found") }
    }

    // MARK: Model: selection and tab

    func testComingUpOpensTheCardOnNotesAndSelectionAndTabSurviveTheEnd() async throws {
        let db = try MeetDatabase(url: nil)
        let clock = FakeCalendarClock(now)
        let ongoing = event("review", now.addingTimeInterval(-600))
        let (model, calendars) = setup(db, MeetingTestSource([ongoing]), clock: clock)
        await calendars.refresh()
        let row = try XCTUnwrap(calendars.days.flatMap(\.events).first)
        model.openUpcoming(row)
        XCTAssertEqual(model.selectedID, ongoing.meetingID)
        XCTAssertEqual(model.selectedNote?.title, "review")
        XCTAssertEqual(model.selectedNote?.attendees, ["Guest One", "Guest Two"])
        await eventually { model.selectedTab == .notes }
        XCTAssertEqual(model.selectedTranscript, .noRecording)
        XCTAssertNil(model.selectedSummary)
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [ongoing.meetingID])
        // The open card is not in the feed (not ended) and stays selected through refreshes.
        await eventually { model.resolved.cardsByID[ongoing.meetingID] != nil }
        model.refreshFeed(now: clock.now, timeZone: .gmt)
        XCTAssertEqual(model.selectedID, ongoing.meetingID)
        XCTAssertFalse(model.feedItems.contains { $0.id == ongoing.meetingID })
        // The meeting ends while the page is open: same card, same tab, now in the feed.
        clock.now = now.addingTimeInterval(7200)
        model.refreshFeed(now: clock.now, timeZone: .gmt)
        XCTAssertEqual(model.selectedID, ongoing.meetingID)
        XCTAssertEqual(model.selectedTab, .notes)
        XCTAssertTrue(model.feedItems.contains { $0.id == ongoing.meetingID })
        // Opened anew after the end: no summary -> Transcript.
        model.selectedID = nil
        model.selectedID = ongoing.meetingID
        await eventually { model.selectedTab == .transcript }
    }

    func testStoredCardOutsideTheFeedStaysSelected() async throws {
        let db = try MeetDatabase(url: nil)
        let clock = FakeCalendarClock(now)
        let disabled = event("other-calendar", now.addingTimeInterval(-7200), calendar: "b")
        try db.openMeeting(disabled)
        let (model, calendars) = setup(db, MeetingTestSource([]), clock: clock)
        calendars.preferences.setEnabled(false, id: "b")
        await eventually { model.resolved.cardsByID[disabled.meetingID] != nil }
        model.refreshFeed(now: clock.now, timeZone: .gmt)
        XCTAssertTrue(model.feedItems.isEmpty)
        model.selectedID = disabled.meetingID
        model.refreshFeed(now: clock.now, timeZone: .gmt)
        XCTAssertEqual(model.selectedID, disabled.meetingID)
        XCTAssertEqual(model.selectedNote?.title, "other-calendar")
    }

    func testComingUpRowIsOneButtonThatOpensTheMeeting() async throws {
        let upcoming = event("Partner sync", now.addingTimeInterval(3600))
        var opened: [CalendarEvent] = []
        let row = MeetUpcomingMeetingRow(event: upcoming, timeZone: .gmt) { opened.append($0) }.frame(width: 600)
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(row.environment(\.meetNativeControls, true)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 80)
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        let buttons = accessible(host) { $0.accessibilityRole() == .button }
        guard let button = buttons.first else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify AXPress interactively in Since Dev")
        }
        XCTAssertEqual(buttons.count, 1, "The row is the only button: no button inside it")
        XCTAssertTrue((button.accessibilityLabel() ?? "").contains("Partner sync"))
        XCTAssertTrue(button.accessibilityPerformPress())
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(opened.map(\.meetingID), [upcoming.meetingID])
    }
    private func accessible(_ object: Any, _ match: (any NSAccessibilityProtocol) -> Bool) -> [any NSAccessibilityProtocol] {
        guard let item = object as? any NSAccessibilityProtocol else { return [] }
        var found: [any NSAccessibilityProtocol] = match(item) ? [item] : []
        for child in item.accessibilityChildren() ?? [] { found += accessible(child, match) }
        return found
    }

    // MARK: Search

    func testNotesSearchFindsUpcomingOngoingDisabledAndUnrecordedMeetingsAfterPreviousResults() async throws {
        let db = try MeetDatabase(url: nil)
        let ongoing = event("ongoing", now.addingTimeInterval(-600))
        let future = event("future", now.addingTimeInterval(86_400))
        let disabled = event("disabled", now.addingTimeInterval(-86_400), calendar: "b")
        let past = event("past", now.addingTimeInterval(-2 * 86_400))
        for item in [ongoing, future, disabled, past] { try db.openMeeting(item) }
        try db.notesModel.setBody("Сначала обсудить бюджет", for: ongoing.meetingID)
        try db.notesModel.setBody("Budget review later", for: future.meetingID)
        try db.notesModel.setBody("budget for the other team", for: disabled.meetingID)
        try db.notesModel.setBody("Unrelated words", for: past.meetingID)
        let recording = try XCTUnwrap(db.save(recording: PlaudRecording(id: "budget-call", name: "Call", start: now.addingTimeInterval(-3 * 86_400), duration: 60),
                                              transcript: "We talked about the budget at length"))
        integrity(db)

        XCTAssertEqual(try search(db, "сначал"), [ongoing.meetingID], "Russian prefix finds «Сначала»")
        let budget = try search(db, "budget")
        XCTAssertEqual(budget.first, recording.id, "Transcript results come first, as before")
        XCTAssertEqual(Set(budget.dropFirst()), [future.meetingID, disabled.meetingID])
        XCTAssertFalse(budget.contains(past.meetingID))
        XCTAssertEqual(try db.search("budget").map(\.id), [recording.id], "MCP search is unchanged")
        let result = try XCTUnwrap(db.appSearch("сначал").first)
        XCTAssertEqual(result.title.text, "ongoing")
        XCTAssertEqual(result.start, MeetMeeting(event: ongoing).start)
        XCTAssertTrue(result.snippet.runs.contains { $0.matched && $0.text == "Сначала" }, "\(result.snippet.runs)")
        // Words from two places are not combined for Notes-only cards.
        XCTAssertEqual(try search(db, "talked обсудить"), [])
        // An empty edit adds no tokens.
        try db.notesModel.setBody("", for: past.meetingID)
        XCTAssertEqual(try search(db, "unrelated"), [])
        integrity(db)
    }

    func testNotesStayFindableAfterTheRecordingAttachesAndLeaveSearchWhenItIsDeleted() async throws {
        let db = try MeetDatabase(url: nil)
        let meeting = event("design", now.addingTimeInterval(-7200))
        try db.openMeeting(meeting)
        try db.notesModel.setBody("Wireframes первым делом", for: meeting.meetingID)
        XCTAssertEqual(try search(db, "wirefr"), [meeting.meetingID])
        let recording = try PlaudRecording(id: "design-recording", name: "Design", start: meeting.start, duration: 60)
        let note = try XCTUnwrap(db.save(recording: recording, transcript: "Spoken text"))
        try await db.link(noteID: note.id, to: meeting)
        integrity(db)
        XCTAssertEqual(try search(db, "wirefr"), [note.id], "AE2: the moved Notes find the recording card")
        try await db.delete(note)
        integrity(db)
        XCTAssertEqual(try search(db, "wirefr"), [], "AE3: deleting the recording removes its Notes from search")
        XCTAssertNil(try db.save(recording: recording, transcript: "Spoken text"))
        XCTAssertEqual(try search(db, "wirefr"), [], "A repeated import does not bring them back")
    }

    func testPlaudAccountChangeKeepsNotesReturnedToAnUnlinkedCalendarMeeting() async throws {
        let db = try MeetDatabase(url: nil)
        let local = event("planning", now.addingTimeInterval(-7200))
        let id = UUID()
        try await db.beginRecording(id, for: MeetMeeting(event: local), at: local.start)
        try await db.attachRecording(id)
        let recording = try XCTUnwrap(db.note(RecordingNote.id(id)))
        try db.notesModel.setBody("Cedar", for: recording.id)
        try await db.commitNoteDeletion(recording, at: now)
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try notes(db, local.meetingID), "Cedar")

        let remote = event("briefing", now.addingTimeInterval(-3600))
        let plaud = try PlaudRecording(id: "field", name: "Field", start: remote.start, duration: 60)
        let imported = try XCTUnwrap(db.save(recording: plaud, transcript: "Imported"))
        try await db.link(noteID: imported.id, to: remote)
        try db.notesModel.setBody("Birch", for: imported.id)
        try await db.deleteLocalData()

        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.meetings.map(\.id), [local.meetingID])
        XCTAssertEqual(try notes(db, local.meetingID), "Cedar")
        XCTAssertEqual(try search(db, "Cedar"), [local.meetingID])
        XCTAssertTrue(snapshot.notes.isEmpty)
        XCTAssertTrue(snapshot.links.isEmpty)
        XCTAssertNil(try notes(db, imported.id))
        XCTAssertTrue(try search(db, "Birch").isEmpty)
        integrity(db)
    }

    func testNoteBodiesIndexPassesIntegrityAfterEveryWriteKindAndRebuild() async throws {
        let db = try MeetDatabase(url: nil)
        let a = event("a-meeting", now.addingTimeInterval(-7200)), b = event("b-meeting", now.addingTimeInterval(-3600))
        try db.openMeeting(a); try db.openMeeting(b)
        try db.notesModel.setBody("alpha", for: a.meetingID); integrity(db)
        try db.notesModel.setBody("alpha beta", for: a.meetingID); integrity(db)
        try db.notesModel.setBody("gamma", for: b.meetingID)
        try write(db) { try CardTextTable.bodies.move($0, a.meetingID, b.meetingID) }; integrity(db)
        XCTAssertEqual(try search(db, "beta"), [b.meetingID], "Moved id")
        try write(db) { try CardTextTable.bodies.erase($0, b.meetingID) }; integrity(db)
        XCTAssertEqual(try search(db, "gamma"), [])
        try db.notesModel.setBody("delta", for: a.meetingID)
        try db.rebuildSearchIndex(); integrity(db)
        XCTAssertEqual(try search(db, "delta"), [a.meetingID])
        try await db.deleteLocalData(); integrity(db)
        XCTAssertEqual(try search(db, "delta"), [a.meetingID])
        try await db.commitMeetingReset(recordings: []); integrity(db)
        XCTAssertEqual(try search(db, "delta"), [])
        XCTAssertEqual(try triggers(db),
                       ["noteBodies_fts_delete", "noteBodies_fts_insert", "noteBodies_fts_update"])
    }

    func testMigrationIndexesExistingNotes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("i204-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let queue = try DatabaseQueue(path: url.path)
        var migrator = MeetDatabase.migrator
        try migrator.migrate(queue, upTo: "v18-owner-profile")
        let id = event("before", now.addingTimeInterval(-3600)).meetingID
        try queue.write { db in
            try db.execute(sql: "INSERT INTO meetings (id, title, start, end) VALUES (?, 'before', ?, ?)",
                           arguments: [id.uuidString, "2026-11-10T11:00:00.000Z", "2026-11-10T12:00:00.000Z"])
            try db.execute(sql: "INSERT INTO noteBodies (id, body, updatedAt) VALUES (?, 'Existing заметка', '')", arguments: [id.uuidString])
        }
        migrator = MeetDatabase.migrator
        try migrator.migrate(queue)
        try queue.close()
        let db = try MeetDatabase(url: url)
        integrity(db)
        XCTAssertEqual(try search(db, "заметк"), [id])
    }
}
