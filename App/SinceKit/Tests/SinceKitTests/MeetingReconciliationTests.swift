import XCTest
import GRDB
@testable import SinceKit

actor MeetingTestSource: CalendarSource {
    var access: CalendarAccess = .fullAccess
    var available: [SourceCalendar] = [.init(id: "a", title: "Work", account: "Google"), .init(id: "b", title: "Other", account: "Google")]
    var items: [CalendarEvent]
    var fail = false
    var reads: [(DateInterval, Set<String>)] = []
    var lookups: [String] = []
    var activeReads = 0
    var maxActiveReads = 0
    var pauseNextRead = false
    var paused = false
    var removeAfterRead = false
    var denyAfterRead = false
    var failEvents = false
    private var resumeRead: CheckedContinuation<Void, Never>?
    private var listeners: [AsyncStream<Void>.Continuation] = []
    init(_ events: [CalendarEvent] = []) { items = events }
    func accessStatus() -> CalendarAccess { access }
    func requestAccess() {}
    func calendars() throws -> [SourceCalendar] { if fail { throw CalendarTestError.failed }; return available }
    func events(in interval: DateInterval, calendarIDs: Set<String>) async throws -> [CalendarEvent] {
        activeReads += 1; maxActiveReads = max(maxActiveReads, activeReads)
        defer { activeReads -= 1 }
        reads.append((interval, calendarIDs))
        if fail || failEvents { throw CalendarTestError.failed }
        let events = items.filter { calendarIDs.contains($0.calendarID) && $0.start < interval.end && $0.end > interval.start }
        if pauseNextRead {
            pauseNextRead = false
            await withCheckedContinuation { paused = true; resumeRead = $0 }
            paused = false
        }
        if removeAfterRead { available = [] }
        if denyAfterRead { access = .denied }
        return events
    }
    func pauseRead() { pauseNextRead = true }
    func releaseRead() { resumeRead?.resume(); resumeRead = nil }
    func changeDuringRead(remove: Bool = false, deny: Bool = false, fail: Bool = false) {
        removeAfterRead = remove; denyAfterRead = deny; failEvents = fail
    }
    func calendarItems(withExternalIdentifier identifier: String) throws -> [CalendarEvent] {
        lookups.append(identifier); if fail { throw CalendarTestError.failed }; return items.filter { $0.calendarItemExternalID == identifier }
    }
    func changes() -> AsyncStream<Void> { AsyncStream { listeners.append($0) } }
    func update(_ events: [CalendarEvent]) { items = events; listeners.forEach { $0.yield(()) } }
    func setAccess(_ value: CalendarAccess) { access = value }
    func setFailure(_ value: Bool) { fail = value }
    func removeCalendars() { available = [] }
}

func meetingEvent(_ id: String, _ start: Date, calendar: String = "a", occurrence: Date? = nil, detached: Bool = false, allDay: Bool = false, declined: Bool = false, title: String? = nil) -> CalendarEvent {
    CalendarEvent(calendarItemExternalID: id, occurrenceStart: occurrence, calendarID: calendar, calendarTitle: "Work", title: title ?? id, start: start, end: start.addingTimeInterval(3600), isAllDay: allDay, isDeclined: declined, hasRecurrenceRules: occurrence != nil && !detached, isDetached: detached, attendees: ["Ellen Parker", "", "  ", "Robin"])
}

@MainActor final class MeetingReconciliationTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    var first: Date { now.addingTimeInterval(-90 * 86_400) }
    func context(now: Date? = nil, startup: Bool = false, last: Date? = nil, disabled: Set<String> = []) -> ReconcileContext {
        .init(now: now ?? self.now, timeZone: .gmt, firstLaunch: first, lastReconcile: last, startup: startup, disabledIDs: disabled)
    }
    @discardableResult func note(_ db: AppDatabase, _ id: String, _ start: Date) throws -> NoteRecord {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: id, name: id, start: start, duration: 1200), transcript: "Original transcript"))
    }
    func seed(_ db: AppDatabase, _ event: CalendarEvent) async throws {
        let n = try note(db, "seed-" + event.calendarItemExternalID + event.start.description, event.start)
        try await db.link(noteID: n.id, to: event); try await db.delete(n)
    }
    func feed(_ db: AppDatabase, at date: Date? = nil, disabled: Set<String> = [], first: Date? = nil) throws -> [NoteFeedItem] {
        MeetingRules.feed(try db.meetingSnapshot(), disabledIDs: disabled, firstLaunch: first ?? self.first, now: date ?? now, timeZone: .gmt)
    }
    func testAmbiguityInvalidCandidatesAndInclusiveWindowEdges() throws {
        let quarry = meetingEvent("Quarry", now)
        for (offset, expected) in [(-601.0, false), (-600, true), (1260, true), (1500, true), (1501, false), (-2280, false)] {
            XCTAssertEqual(MeetingRules.automaticMeeting(recordingStart: now.addingTimeInterval(offset), events: [quarry], enabledIDs: ["a"])?.calendarItemExternalID, expected ? "Quarry" : nil)
        }
        XCTAssertNil(MeetingRules.automaticMeeting(recordingStart: now, events: [], enabledIDs: ["a"]))
        XCTAssertNil(MeetingRules.automaticMeeting(recordingStart: now, events: [quarry, meetingEvent("other", now)], enabledIDs: ["a"]))
        for invalid in [meetingEvent("all-day", now, allDay: true), meetingEvent("declined", now, declined: true), meetingEvent("disabled", now, calendar: "b")] {
            XCTAssertNil(MeetingRules.automaticMeeting(recordingStart: now, events: [invalid], enabledIDs: ["a"]))
        }
    }
    func testDuplicateCalendarCopiesAreOneCandidateRowAndEmptyNoteUntilAllCopiesDisappear() async throws {
        let db = try AppDatabase(url: nil); let date = now.addingTimeInterval(-7200)
        let a = meetingEvent("copy", date), b = meetingEvent("copy", date, calendar: "b")
        let source = MeetingTestSource([b,a]); let engine = MeetingReconciler(source: source, database: db)
        _ = try await engine.reconcile(context())
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.calendarID), ["a"]); XCTAssertEqual(try feed(db).count, 1)
        let n = try note(db, "AE1", date.addingTimeInterval(1260))
        try await engine.linkImported(noteID: n.id, start: n.date, timeZone: .gmt, disabledIDs: [])
        XCTAssertEqual(try db.meetingSnapshot().links, [.init(noteID: n.id, meetingID: CalendarMeeting(event: a).id, link: .auto)])
        _ = try await engine.reconcile(context())
        XCTAssertEqual(try db.meetingSnapshot().links, [.init(noteID: n.id, meetingID: CalendarMeeting(event: a).id, link: .auto)])
        XCTAssertEqual(try feed(db).map(\.id), [n.id])
        await source.update([b]); _ = try await engine.reconcile(context())
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.calendarID), ["b"])
        await source.update([]); _ = try await engine.reconcile(context())
        XCTAssertTrue(try db.meetingSnapshot().meetings.isEmpty); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try feed(db).first?.title, "AE1")
    }
    func testLongGapDeletionOracleKeepsThirtyDaysButDeletesTenAndStrictBoundaries() async throws {
        let db = try AppDatabase(url: nil)
        let ages: [Double] = [30,10,14,14.5,-14]
        for days in ages { try await seed(db, meetingEvent("age-\(days)", now.addingTimeInterval(-days * 86_400))) }
        let source = MeetingTestSource(); let engine = MeetingReconciler(source: source, database: db)
        _ = try await engine.reconcile(context(startup: true, last: now.addingTimeInterval(-40 * 86_400)))
        XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.title)), Set(["age-30.0","age-14.0","age-14.5","age--14.0"]))
        XCTAssertTrue(try feed(db).contains { $0.title == "age-30.0" }); XCTAssertFalse(try feed(db).contains { $0.title == "age-10.0" })
        let reads = await source.reads
        XCTAssertEqual(reads.count, 1); XCTAssertEqual(reads[0].1, ["a","b"])
        XCTAssertEqual(reads[0].0.start, calendarDate("2026-10-01T00:00:00Z"))
        XCTAssertEqual(reads[0].0.end, calendarDate("2026-11-25T00:00:00Z"))
    }
    func testReadFailureDeniedAndDisappearedCalendarPreserveRowsAndLinks() async throws {
        for mode in 0..<3 {
            let db = try AppDatabase(url: nil); let event = meetingEvent("keep", now.addingTimeInterval(-7200))
            let n = try note(db, "keep", event.start); try await db.link(noteID: n.id, to: event, kind: .auto)
            let before = try db.meetingSnapshot(); let source = MeetingTestSource()
            if mode == 0 { await source.setFailure(true) }
            if mode == 1 { await source.setAccess(.denied) }
            if mode == 2 { await source.removeCalendars() }
            do { _ = try await MeetingReconciler(source: source, database: db).reconcile(context()) } catch { XCTAssertEqual(mode, 0) }
            XCTAssertEqual(try db.meetingSnapshot(), before)
        }
    }
    func testCancelledAndInvalidOccurrencesKeepOnlyManualWithinDeletionWindow() async throws {
        for invalid in 0..<3 {
            let db = try AppDatabase(url: nil); let date = now.addingTimeInterval(-7200)
            let recurring = meetingEvent("series", date, occurrence: date), next = meetingEvent("series", date.addingTimeInterval(-86_400), occurrence: date.addingTimeInterval(-86_400))
            let manual = meetingEvent("manual", date, occurrence: date)
            let n = try note(db,"manual",date); try await db.link(noteID:n.id,to:manual)
            try await seed(db, recurring); try await seed(db,next)
            var events = [next]
            if invalid > 0 { events += [meetingEvent("series", date, occurrence: date, allDay: invalid == 1, declined: invalid == 2),meetingEvent("manual",date,occurrence:date,allDay:invalid == 1,declined:invalid == 2)] }
            let source = MeetingTestSource(events); _ = try await MeetingReconciler(source: source,database:db).reconcile(context())
            XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.id)), Set([CalendarMeeting(event:manual).id,CalendarMeeting(event:next).id]))
            XCTAssertEqual(try db.meetingSnapshot().links.first?.link,.manual)
        }
    }
    func testOneOffMovedAcrossPastDaysFutureAndOutsideWindowKeepsIdentityAndManualLink() async throws {
        let db = try AppDatabase(url:nil); let original = meetingEvent("moved",now.addingTimeInterval(-7200))
        try await seed(db,original)
        let source = MeetingTestSource([original]); let engine = MeetingReconciler(source:source,database:db)
        let id = CalendarMeeting(event:original).id
        let offsets: [TimeInterval] = [-3 * 86_400, 2 * 86_400, 60 * 86_400]
        for offset in offsets {
            let moved = meetingEvent("moved",now.addingTimeInterval(offset),title:"New title")
            await source.update([moved]); _ = try await engine.reconcile(context())
            let meeting = try XCTUnwrap(db.meetingSnapshot().meetings.first)
            XCTAssertEqual(meeting.id,id); XCTAssertEqual(meeting.date,moved.start); XCTAssertEqual(meeting.title,"New title")
            XCTAssertEqual(try feed(db).count, offset < 0 ? 1 : 0)
        }
        // A row now outside deletion bounds is deliberately not searched again.
        let lookups = await source.lookups; XCTAssertTrue(lookups.contains("moved"))
        XCTAssertEqual(try feed(db,at:now.addingTimeInterval(61 * 86_400)).first?.id,id)
    }
    func testDetachedIdentityUsesOriginalOccurrenceAndMovedAutoRecalculatesManualFollows() async throws {
        let db = try AppDatabase(url:nil); let date = now.addingTimeInterval(-7200)
        let old = meetingEvent("series",date,occurrence:date,detached:true)
        let n = try note(db,"auto",date.addingTimeInterval(1260)); let m = try note(db,"manual",date.addingTimeInterval(-2280))
        let source = MeetingTestSource([old]); let engine = MeetingReconciler(source:source,database:db)
        _ = try await engine.reconcile(context()); try await db.link(noteID:m.id,to:old)
        let moved = meetingEvent("series",date.addingTimeInterval(-7 * 86_400),occurrence:date,detached:true)
        await source.update([moved]); _ = try await engine.reconcile(context())
        XCTAssertEqual(CalendarMeeting(event:old).id,CalendarMeeting(event:moved).id)
        XCTAssertEqual(try db.meetingSnapshot().links.map(\.noteID),[m.id])
        XCTAssertEqual(try feed(db).first { $0.id == m.id }?.date,moved.start)
        XCTAssertEqual(try feed(db).first { $0.id == n.id }?.date,n.date)
    }
    func testEmptyEligibilityDisabledProjectionAndOldAutomaticLinkPreservation() async throws {
        let db = try AppDatabase(url:nil); let date = now.addingTimeInterval(-7200)
        let old = meetingEvent("old",now.addingTimeInterval(-40 * 86_400)), current = meetingEvent("current",date)
        let n = try note(db,"old",old.start); try await db.link(noteID:n.id,to:old,kind:.auto)
        let m = try note(db,"current",date)
        let source = MeetingTestSource([current,meetingEvent("future",now),meetingEvent("before-first",first.addingTimeInterval(-7200))])
        let engine = MeetingReconciler(source:source,database:db)
        _ = try await engine.reconcile(context()); XCTAssertEqual(try db.meetingSnapshot().links.count,2)
        _ = try await engine.reconcile(context(disabled:["a"]))
        XCTAssertEqual(try db.meetingSnapshot().links.map(\.noteID),[n.id]); XCTAssertEqual(try db.meetingSnapshot().meetings.count,2)
        XCTAssertEqual(try feed(db,disabled:["a"]).count,2)
        XCTAssertTrue(try feed(db).contains { $0.id == CalendarMeeting(event:current).id && $0.isEmpty })
        XCTAssertFalse(try feed(db).contains { $0.title == "future" || $0.title == "before-first" })
        XCTAssertTrue(try db.noteSummaries().contains { $0.id == m.id })
    }
    func testImportedOldAndOngoingRecordingMaterializesTargetAndReconcileIsIdempotent() async throws {
        for date in [first.addingTimeInterval(-86_400),now.addingTimeInterval(-600)] {
            let db = try AppDatabase(url:nil); let event = meetingEvent("import",date)
            let n = try note(db,"import",date.addingTimeInterval(1260)); let source = MeetingTestSource([event]); let engine = MeetingReconciler(source:source,database:db)
            try await engine.linkImported(noteID:n.id,start:n.date,timeZone:.gmt,disabledIDs:[])
            XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id),[CalendarMeeting(event:event).id]); XCTAssertEqual(try db.meetingSnapshot().links.first?.meetingID,CalendarMeeting(event:event).id)
            _ = try await engine.reconcile(context())
            let before = try await db.writer.read { try Int.fetchOne($0,sql:"SELECT total_changes()") }
            _ = try await engine.reconcile(context())
            let after = try await db.writer.read { try Int.fetchOne($0,sql:"SELECT total_changes()") }
            XCTAssertEqual(after,before)
        }
    }
    func testManualAttachReplacesOldLinkAndDeletedRecordingLeavesEmptyMeeting() async throws {
        let db = try AppDatabase(url:nil); let a = meetingEvent("A",now.addingTimeInterval(-7200)), b = meetingEvent("B",now.addingTimeInterval(-14400))
        let n = try note(db,"recording",a.start); try await db.link(noteID:n.id,to:a); try await seed(db,b)
        try await db.attach(noteID:n.id,to:CalendarMeeting(event:b).id)
        XCTAssertEqual(try db.meetingSnapshot().links.first?.meetingID,CalendarMeeting(event:b).id)
        XCTAssertEqual(try db.meetingSnapshot().links.first?.link, .manual)
        XCTAssertTrue(try feed(db).contains { $0.isEmpty && $0.title == "A" })
        try await db.delete(n); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty); XCTAssertEqual(try feed(db).count,2)
        try await db.deleteLocalData(); XCTAssertEqual(try db.meetingSnapshot(),MeetingSnapshot(notes:[],meetings:[],links:[]))
    }
    func testAccessLossAndCalendarDisappearanceDuringReadPreserveExistingLinks() async throws {
        for mode in 0..<3 {
            let database = try AppDatabase(url: nil)
            let event = meetingEvent("Preserve during IO", now.addingTimeInterval(-7200))
            let recording = try note(database, "existing", event.start)
            try await database.link(noteID: recording.id, to: event, kind: .auto)
            let before = try database.meetingSnapshot()
            let source = MeetingTestSource([])
            await source.changeDuringRead(remove: mode == 0, deny: mode == 1, fail: mode == 2)
            do { _ = try await MeetingReconciler(source: source, database: database).reconcile(context()) }
            catch { XCTAssertEqual(mode, 2) }
            XCTAssertEqual(try database.meetingSnapshot(), before)
        }
    }
    func testOldImportDoesNotLinkWhenItsCalendarDisappearsDuringRead() async throws {
        let database = try AppDatabase(url: nil)
        let event = meetingEvent("Gone", first.addingTimeInterval(-86_400))
        let recording = try note(database, "old-import", event.start)
        let source = MeetingTestSource([event])
        await source.changeDuringRead(remove: true)
        try await MeetingReconciler(source: source, database: database).linkImported(noteID: recording.id, start: recording.date, timeZone: .gmt, disabledIDs: [])
        XCTAssertTrue(try database.meetingSnapshot().links.isEmpty)
        XCTAssertTrue(try database.meetingSnapshot().meetings.isEmpty)
    }
    func testOverlappingReconciliationsJoinAndManualChoiceDuringIOWins() async throws {
        let database = try AppDatabase(url: nil)
        let event = meetingEvent("Auto candidate", now.addingTimeInterval(-7200))
        let manual = meetingEvent("Manual outside window", now.addingTimeInterval(-60 * 86_400))
        let recording = try note(database, "concurrent", event.start)
        let source = MeetingTestSource([event])
        let engine = MeetingReconciler(source: source, database: database)
        await source.pauseRead()
        let firstPass = Task { try await engine.reconcile(context(startup: true)) }
        for _ in 0..<100 { if await source.paused { break }; try await Task.sleep(for: .milliseconds(5)) }
        let paused = await source.paused; XCTAssertTrue(paused)
        let secondPass = Task { try await engine.reconcile(context(disabled: ["a"])) }
        // Give the second caller a turn while the first is suspended at the source.
        for _ in 0..<10 { await Task.yield() }
        try await database.link(noteID: recording.id, to: manual)
        await source.releaseRead()
        _ = try await firstPass.value; _ = try await secondPass.value
        XCTAssertEqual(try database.meetingSnapshot().links, [.init(noteID: recording.id, meetingID: CalendarMeeting(event: manual).id, link: .manual)])
        let reads = await source.reads
        XCTAssertEqual(reads.count, 2)
        let concurrentReads = await source.maxActiveReads
        XCTAssertEqual(concurrentReads, 1)
        XCTAssertEqual(try feed(database).first { $0.id == recording.id }?.title, "Manual outside window")
    }
    func testStartupCatchupCreatesMissingPastMeetingsButNeverBeforeFirstLaunchDay() async throws {
        let database = try AppDatabase(url: nil)
        let catchup = meetingEvent("Catchup", now.addingTimeInterval(-30 * 86_400))
        let tooOld = meetingEvent("Before first launch", first.addingTimeInterval(-86_400))
        let source = MeetingTestSource([catchup, tooOld])
        _ = try await MeetingReconciler(source: source, database: database).reconcile(context(startup: true, last: now.addingTimeInterval(-40 * 86_400)))
        XCTAssertEqual(try feed(database).map(\.title), ["Catchup"])
        let clipped = MeetingRules.readInterval(now: now, firstLaunch: first, lastReconcile: first.addingTimeInterval(-86_400), startup: true, timeZone: .gmt)
        XCTAssertEqual(clipped.start, MeetingRules.calendar(.gmt).startOfDay(for: first))
    }

    func testRecurringMeetingMovedOutsideReadWindowKeepsManualLinkAndLastKnownData() async throws {
        let database = try AppDatabase(url: nil)
        let original = meetingEvent("Recurring manual", now.addingTimeInterval(-7200), occurrence: now.addingTimeInterval(-7200))
        let recording = try note(database, "manual-recurring", original.start)
        try await database.link(noteID: recording.id, to: original)
        let moved = meetingEvent("Recurring manual", now.addingTimeInterval(60 * 86_400), occurrence: original.occurrenceStart)
        let source = MeetingTestSource([moved])
        _ = try await MeetingReconciler(source: source, database: database).reconcile(context())
        XCTAssertEqual(try database.meetingSnapshot().links, [.init(noteID: recording.id, meetingID: CalendarMeeting(event: original).id, link: .manual)])
        XCTAssertEqual(try database.meetingSnapshot().meetings, [CalendarMeeting(event: original)])
        let lookups = await source.lookups
        XCTAssertTrue(lookups.isEmpty)
    }

    func testMaterializedMeetingProjectionRespectsFirstLaunchDayEndAndDisabledCalendar() async throws {
        let database = try AppDatabase(url: nil)
        let firstLaunch = calendarDate("2026-11-09T18:00:00Z")
        try await seed(database, meetingEvent("Before first day", calendarDate("2026-11-08T23:00:00Z")))
        let eligible = meetingEvent("Earlier on first day", calendarDate("2026-11-09T01:00:00Z"))
        try await seed(database, eligible)
        try await seed(database, meetingEvent("Ongoing", now.addingTimeInterval(-600)))
        XCTAssertEqual(try feed(database, first: firstLaunch).map(\.title), ["Earlier on first day"])
        XCTAssertTrue(try feed(database, disabled: ["a"], first: firstLaunch).isEmpty)
        XCTAssertEqual(try database.meetingSnapshot().meetings.count, 3)
    }

    func testMeetingBecomesEmptyOnlyAfterItsLastRecordingMovesAway() async throws {
        let database = try AppDatabase(url: nil)
        let original = meetingEvent("Original meeting", now.addingTimeInterval(-7200))
        let destination = meetingEvent("Destination", now.addingTimeInterval(-14400))
        let first = try note(database, "first recording", original.start)
        let second = try note(database, "second recording", original.start)
        try await database.link(noteID: first.id, to: original)
        try await database.link(noteID: second.id, to: original)
        try await seed(database, destination)
        let destinationID = CalendarMeeting(event: destination).id
        try await database.attach(noteID: first.id, to: destinationID)
        XCTAssertFalse(try feed(database).contains { $0.isEmpty && $0.title == original.title })
        try await database.attach(noteID: second.id, to: destinationID)
        XCTAssertEqual(try feed(database).filter(\.isEmpty).map(\.title), [original.title])
        XCTAssertEqual(try database.noteSummaries().count, 2)
        XCTAssertEqual(Set(try database.meetingSnapshot().links.map(\.link)), [.manual])
    }

    func testEligibleDuplicateCopyDrivesBothEmptyNotesAndImportedLinks() async throws {
        let date = now.addingTimeInterval(-7200)
        for allDay in [false, true] {
            let invalid = meetingEvent("mixed-copy", date, allDay: allDay, declined: !allDay, title: "Invalid copy")
            let eligible = meetingEvent("mixed-copy", date, calendar: "b", title: "Eligible copy")
            for copies in [[invalid, eligible], [eligible, invalid]] {
                let database = try AppDatabase(url: nil)
                let source = MeetingTestSource(copies)
                let engine = MeetingReconciler(source: source, database: database)
                let id = CalendarMeeting(event: eligible).id
                _ = try await engine.reconcile(context())
                XCTAssertEqual(try database.meetingSnapshot().meetings.map(\.calendarID), ["b"])
                XCTAssertEqual(try feed(database).map(\.id), [id])
                XCTAssertEqual(try feed(database).map(\.title), ["Eligible copy"])
                let recording = try note(database, "mixed-recording", date.addingTimeInterval(1260))
                try await engine.linkImported(noteID: recording.id, start: recording.date, timeZone: .gmt, disabledIDs: [])
                let expectedLink = NoteMeeting(noteID: recording.id, meetingID: id, link: .auto)
                XCTAssertEqual(try database.meetingSnapshot().links, [expectedLink])
                _ = try await engine.reconcile(context())
                XCTAssertEqual(try database.meetingSnapshot().links, [expectedLink])
                XCTAssertEqual(try database.meetingSnapshot().meetings.map(\.calendarID), ["b"])
                XCTAssertEqual(try feed(database).map(\.id), [recording.id])
                XCTAssertEqual(try feed(database).map(\.title), ["Eligible copy"])
                let before = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
                _ = try await engine.reconcile(context())
                let after = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
                XCTAssertEqual(after, before)
            }
            XCTAssertTrue(MeetingRules.candidates([invalid, eligible], enabledIDs: ["a"]).isEmpty,
                "An eligible copy in a disabled calendar must not become a candidate")
        }
    }

    func testEligibleDuplicateLookupCopyUpdatesDistantManualMeeting() async throws {
        let date = now.addingTimeInterval(-7200)
        for allDay in [false, true] {
            let database = try AppDatabase(url: nil)
            let original = meetingEvent("lookup-copy", date)
            let recording = try note(database, "manual-copy", date)
            try await database.link(noteID: recording.id, to: original)
            let movedDate = now.addingTimeInterval(60 * 86_400)
            let invalid = meetingEvent("lookup-copy", movedDate, allDay: allDay, declined: !allDay, title: "Invalid distant copy")
            let eligible = meetingEvent("lookup-copy", movedDate, calendar: "b", title: "Eligible distant copy")
            let source = MeetingTestSource([invalid, eligible])
            _ = try await MeetingReconciler(source: source, database: database).reconcile(context())
            XCTAssertEqual(try database.meetingSnapshot().meetings, [CalendarMeeting(event: eligible)])
            XCTAssertEqual(try database.meetingSnapshot().links, [.init(noteID: recording.id, meetingID: CalendarMeeting(event: original).id, link: .manual)])
            let lookups = await source.lookups
            XCTAssertEqual(lookups, ["lookup-copy"])
        }
    }

    func testAllInvalidDuplicateCopiesKeepExistingManualAndDeletionWindowRules() async throws {
        for allDay in [false, true] {
            for manual in [false, true] {
                for outsideWindow in [false, true] {
                    let database = try AppDatabase(url: nil)
                    let date = now.addingTimeInterval(outsideWindow ? -30 * 86_400 : -7200)
                    let original = meetingEvent("invalid-copies", date)
                    if manual {
                        let recording = try note(database, "manual-invalid-copies", date)
                        try await database.link(noteID: recording.id, to: original)
                    } else { try await seed(database, original) }
                    let copies = ["a", "b"].map { meetingEvent("invalid-copies", date, calendar: $0, allDay: allDay, declined: !allDay) }
                    let source = MeetingTestSource(copies)
                    _ = try await MeetingReconciler(source: source, database: database).reconcile(
                        context(startup: true, last: now.addingTimeInterval(-40 * 86_400)))
                    let snapshot = try database.meetingSnapshot()
                    XCTAssertEqual(snapshot.meetings.map(\.id), manual || outsideWindow ? [CalendarMeeting(event: original).id] : [])
                    XCTAssertEqual(snapshot.links.map(\.link), manual ? [.manual] : [])
                }
            }
        }
    }

}

extension MeetingReconciliationTests {
    func testNewRecordingUsesNearestStartIncludingEarlierTieAndRejectsOwnerOnlyEvents() async throws {
        let start = calendarDate("2026-11-10T14:00:00Z")
        func time(_ minute: Int) -> Date { start.addingTimeInterval(Double(minute * 60)) }
        func group(_ name: String, _ minute: Int, calendar: String = "a", allDay: Bool = false, declined: Bool = false) -> CalendarEvent {
            // The source omits the owner from guest lists.
            CalendarEvent(calendarItemExternalID: name, calendarID: calendar, title: name, start: time(minute),
                          end: time(minute + 5), isAllDay: allDay, isDeclined: declined, attendees: ["Reed", "Sky"],
                          participants: [person("reed@example.test", "Reed"), person("sky@example.test", "Sky")])
        }
        let first = group("Harbor", 0), second = group("Coast", 20)
        let personal = CalendarEvent(calendarItemExternalID: "solo", calendarID: "a", title: "Focus",
                                     start: time(50), end: time(60), ownerEmails: ["owner@example.test"])
        // EventKit may include the room name in attendees even without another person.
        let room = CalendarEvent(calendarItemExternalID: "room", calendarID: "a", title: "Focus in Cove",
                                 start: time(50), end: time(60), attendees: ["Cove"], ownerEmails: ["owner@example.test"])
        let source = MeetingTestSource([second, first, personal, room,
            group("Hidden", 50, calendar: "b"), group("Declined", 50, declined: true), group("All day", 50, allDay: true)])
        let reconciler = MeetingReconciler(source: source, database: try AppDatabase(url: nil))
        // From 5 minutes before a start to 15 after it.
        let cases: [(Int, UUID?)] = [(7, first.meetingID), (10, first.meetingID), (12, first.meetingID), (50, nil),
                                     (-5, first.meetingID), (-6, nil), (14, first.meetingID), (15, second.meetingID),
                                     (35, second.meetingID), (36, nil)]
        for (minute, expected) in cases {
            let chosen = await reconciler.recordingMeeting(at: time(minute), timeZone: .gmt, disabledIDs: ["b"])
            XCTAssertEqual(chosen?.id, expected, "Minute offset: \(minute)")
        }
        let pair = CalendarEvent(calendarItemExternalID: "pair", calendarID: "a", title: "Pair",
                                 start: time(0), end: time(1), participants: [.init(email: "sky@example.test")])
        await source.update([pair])
        let match = await reconciler.recordingMeeting(at: start, timeZone: .gmt, disabledIDs: [])
        XCTAssertEqual(match?.id, pair.meetingID)
        await source.setAccess(.denied)
        let denied = await reconciler.recordingMeeting(at: start, timeZone: .gmt, disabledIDs: [])
        XCTAssertNil(denied)
        await source.setAccess(.fullAccess)
        await source.setFailure(true)
        let failed = await reconciler.recordingMeeting(at: start, timeZone: .gmt, disabledIDs: [])
        XCTAssertNil(failed)
    }

    func testRecordingJoinsAMeetingFromFiveMinutesBeforeToFifteenAfterItsStart() async throws {
        let start = calendarDate("2026-11-10T14:00:00Z")
        let meeting = CalendarEvent(calendarItemExternalID: "harbor", calendarID: "a", title: "Harbor",
                                    start: start, end: start.addingTimeInterval(1800),
                                    participants: [person("reed@example.test", "Reed")])
        let reconciler = MeetingReconciler(source: MeetingTestSource([meeting]), database: try AppDatabase(url: nil))
        for (minute, joins) in [(-6, false), (-5, true), (15, true), (16, false)] {
            let chosen = await reconciler.recordingMeeting(at: start.addingTimeInterval(Double(minute * 60)), timeZone: .gmt, disabledIDs: [])
            XCTAssertEqual(chosen?.id, joins ? meeting.meetingID : nil, "Minute offset: \(minute)")
        }
    }
}
