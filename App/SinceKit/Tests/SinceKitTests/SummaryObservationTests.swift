import XCTest
import Combine
import GRDB
@testable import SinceKit

@MainActor final class SummaryObservationTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    func model(_ db: AppDatabase) -> AppModel {
        AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), timeZone: .gmt, now: { self.now })
    }
    func eventually(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    func testObservationDeliversExistingImmediatelyThenAppWriteAndReplacementWithoutDuplicates() async throws {
        let db = try AppDatabase(url: nil)
        let record = try syntheticRecord("summary-observer", "2026-11-10T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
        var values: [NoteSummary?] = []
        let observer = db.observeSummary(for: note.id, onError: { XCTFail("\($0)") }, onChange: { values.append($0) })
        XCTAssertEqual(values.count, 1); XCTAssertNil(values[0])
        let first = try await db.setSummary(id: note.id, markdown: "# First")
        await eventually { values.last??.body == first.body }
        let second = try await db.setSummary(id: note.id, markdown: "# Second")
        await eventually { values.last??.body == second.body }
        XCTAssertNotEqual(first.writtenAt, second.writtenAt)
        XCTAssertEqual(values, [nil, first, second])
        try db.rename(note.id, to: "Unrelated write")
        await Task.yield()
        XCTAssertEqual(values.count, 3)
        var immediate: NoteSummary?
        let loaded = db.observeSummary(for: note.id, onError: { XCTFail("\($0)") }, onChange: { immediate = $0 })
        XCTAssertEqual(immediate, second)
        XCTAssertNotNil(second.writtenDate)
        XCTAssertEqual(Set([first, second]).count, 2)
        withExtendedLifetime((observer, loaded)) {}
    }
    func testInitialTabOnOpeningAndReselectionButNotOnSummaryArrivalOrClockTick() async throws {
        let db = try AppDatabase(url: nil)
        let a = try XCTUnwrap(db.save(recording: syntheticRecord("summary-a", "2026-11-10T08:00:00"), transcript: "A"))
        let b = try XCTUnwrap(db.save(recording: syntheticRecord("summary-b", "2026-11-10T09:00:00"), transcript: "B"))
        _ = try await db.setSummary(id: a.id, markdown: "A summary")
        let model = model(db)
        model.selectedID = a.id
        XCTAssertEqual(model.selectedTab, .summary); XCTAssertEqual(model.selectedSummary?.body, "A summary")
        model.selectedTab = .transcript
        _ = try await db.setSummary(id: a.id, markdown: "Replacement")
        await eventually { model.selectedSummary?.body == "Replacement" }
        model.refreshFeed(now: now.addingTimeInterval(7200), timeZone: .gmt)
        XCTAssertEqual(model.selectedTab, .transcript)
        model.selectedID = b.id
        XCTAssertNil(model.selectedSummary); XCTAssertEqual(model.selectedTab, .transcript)
        _ = try await db.setSummary(id: a.id, markdown: "Stale card")
        _ = try await db.setSummary(id: b.id, markdown: "Arrived while open")
        await eventually { model.selectedSummary?.body == "Arrived while open" }
        XCTAssertEqual(model.selectedTab, .transcript)
        model.selectedID = a.id
        XCTAssertEqual(model.selectedSummary?.body, "Stale card"); XCTAssertEqual(model.selectedTab, .summary)
        model.selectedID = nil; model.selectedID = b.id
        XCTAssertEqual(model.selectedTab, .summary)
    }
    func testLocalRecordingKeepsOpenCalendarSummaryUntilFeedFollowsTheNewNote() async throws {
        let db = try AppDatabase(url: nil)
        let meeting = CalendarMeeting(event: meetingEvent("Lake", now.addingTimeInterval(-7200)))
        let recording = UUID(), note = RecordingNote.id(recording)
        try await db.beginRecording(recording, for: meeting, at: now)
        _ = try await db.setSummary(id: meeting.id, markdown: "Blue harbor")
        let model = model(db)
        model.selectedID = meeting.id
        XCTAssertEqual(model.selectedSummary?.body, "Blue harbor")
        let watch = ObservedValues { model.selectedSummary }
        try await db.attachRecording(recording)
        await eventually { model.selectedID == note && model.selectedSummary?.id == note }
        XCTAssertEqual(model.selectedSummary?.body, "Blue harbor")
        XCTAssertFalse(watch.values.contains { $0?.hasContent != true })
        XCTAssertNil(try db.summary(meeting.id))
        model.selectedID = nil
        XCTAssertNil(model.selectedSummary)
    }

    func testCalendarSummaryFollowsOnlyOneRecordingAndStillReflectsRemoval() async throws {
        let db = try AppDatabase(url: nil)
        let meeting = CalendarMeeting(event: meetingEvent("Harbor", now))
        let first = UUID(), second = UUID()
        try await db.beginRecording(first, for: meeting, at: now)
        try await db.attachRecording(first)
        let note = RecordingNote.id(first)
        let summary = try await db.setSummary(id: note, markdown: "West pier")
        var seen: [NoteSummary?] = []
        let observer = db.observeSummary(for: meeting.id, followMeeting: true, onError: { XCTFail("\($0)") },
                                         onChange: { seen.append($0) })
        XCTAssertEqual(seen, [summary])
        try await db.writer.write {
            try $0.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [note.uuidString])
        }
        await eventually { seen == [summary, nil] }
        let updated = try await db.setSummary(id: note, markdown: "East pier")
        await eventually { seen.last??.id == note }
        try await db.beginRecording(second, for: meeting, at: now.addingTimeInterval(60))
        try await db.attachRecording(second)
        await eventually { seen == [summary, nil, updated, nil] }
        XCTAssertEqual(try db.summary(note), updated)
        withExtendedLifetime(observer) {}
    }

    func testRefreshFeedAndAttachRecordingRetainOpenSummaryAtMigratedCardID() async throws {
        for usePicker in [false, true] {
            let db = try AppDatabase(url: nil)
            let record = try syntheticRecord("attached-\(usePicker)", "2026-11-10T08:00:00")
            let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
            let event = meetingEvent("Meeting", now.addingTimeInterval(-7200))
            // Materialize the same empty meeting that the MCP/card path uses.
            try await db.link(noteID: note.id, to: event)
            let other = meetingEvent("Other", now.addingTimeInterval(-14400))
            try await db.link(noteID: note.id, to: other)
            let meetingID = CalendarMeeting(event: event).id
            _ = try await db.setSummary(id: meetingID, markdown: "Kept summary")
            let model = model(db)
            model.selectedID = meetingID
            XCTAssertEqual(model.selectedTab, .summary)
            XCTAssertEqual(model.selectedSummary?.body, "Kept summary")
            let watch = ObservedValues { model.selectedSummary }
            if usePicker {
                model.openRecordingPicker()
                await model.attachRecording(note.id)
            } else {
                try await db.attach(noteID: note.id, to: meetingID)
            }
            await eventually { model.selectedID == note.id && model.selectedSummary?.body == "Kept summary" }
            model.refreshFeed(now: now, timeZone: .gmt)
            XCTAssertEqual(model.selectedTab, .summary)
            XCTAssertFalse(watch.values.contains { $0?.hasContent != true }, "No transient empty state while summary moves to recording id")
            XCTAssertNil(try db.summary(meetingID))
            XCTAssertEqual(model.selectedSummary?.id, note.id)
            withExtendedLifetime(watch) {}
        }
    }
    func testSummaryReadFailureIsVisibleAndRetryRecoversExistingValue() async throws {
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("read-failure", "2026-11-10T08:00:00"), transcript: "T"))
        let saved = try await db.setSummary(id: note.id, markdown: "Retained")
        let model = model(db); model.selectedID = note.id
        try await db.writer.write { db in
            try db.execute(sql: "DELETE FROM noteSummaries")
            try db.execute(sql: "DROP TABLE noteSummaries")
            try db.notifyChanges(in: DatabaseRegion.fullDatabase)
        }
        await eventually { model.summaryError != nil }
        XCTAssertTrue(model.canRetryDatabaseObservation)
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TABLE noteSummaries(id TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL, writtenAt TEXT NOT NULL)")
            try AppDatabase.store(saved, in: db)
        }
        model.retryDatabaseObservation()
        XCTAssertNil(model.summaryError); XCTAssertEqual(model.selectedSummary?.body, "Retained")
        XCTAssertEqual(model.selectedTab, .summary)
    }
    func testMeetingEndCrossingDoesNotResetTheUserSelectedTabOnAnOpenRecordedCard() async throws {
        let db = try AppDatabase(url: nil)
        let recording = try syntheticRecord("ongoing-recorded", "2026-11-10T11:30:00")
        let note = try XCTUnwrap(db.save(recording: recording, transcript: "Transcript"))
        let event = meetingEvent("Ongoing with recording", now.addingTimeInterval(-1800))
        try await db.link(noteID: note.id, to: event)
        _ = try await db.setSummary(id: note.id, markdown: "Summary")
        let model = model(db); model.selectedID = note.id
        XCTAssertEqual(model.selectedTab, .notes, "Ongoing cards open on Notes even when a recording is already linked")
        model.selectedTab = .transcript
        model.refreshFeed(now: event.end, timeZone: .gmt)
        XCTAssertEqual(model.selectedTab, .transcript)
        model.refreshFeed(now: event.end.addingTimeInterval(1), timeZone: .gmt)
        XCTAssertEqual(model.selectedTab, .transcript)
        XCTAssertEqual(model.selectedSummary?.body, "Summary")
    }

}
