import XCTest
import Combine
@testable import SinceKit

@MainActor final class MeetingModelTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    func setup(_ db: AppDatabase, _ source: MeetingTestSource, plaud: ImportSource? = nil, clock: FakeCalendarClock? = nil) -> (AppModel, CalendarModel) {
        let clock = clock ?? FakeCalendarClock(now)
        let defaults = UserDefaults(suiteName: "test-meeting-model-" + UUID().uuidString)!
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-90 * 86_400))
        preferences.automaticSync = false
        let model = AppModel(source: plaud ?? ImportSource([[]]), database: db, preferences: preferences, timeZone: .gmt, now: { clock.now })
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: clock)
        model.configureMeetings(calendars)
        return (model,calendars)
    }
    func save(_ db: AppDatabase, _ id: String, _ date: Date) throws -> NoteRecord {
        try XCTUnwrap(db.save(recording: PlaudRecording(id:id,name:id,start:date,duration:1200),transcript:"Body for " + id))
    }
    func eventually(timeout: Duration = .seconds(5), _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }
    func testEmptyAndRecordingUUIDRoutesFollowObservationAndAttachOpensRecording() async throws {
        let db = try AppDatabase(url:nil)
        let event = meetingEvent("Meeting title",now.addingTimeInterval(-7200))
        let other = meetingEvent("Other meeting",now.addingTimeInterval(-14400))
        let source = MeetingTestSource([event,other]);let (model,_) = setup(db,source)
        // Keep CalendarModel alive; it carries enabled preferences for the projection.
        let calendars = CalendarModel(source:source,preferences:CalendarPreferences(defaults:UserDefaults(suiteName:UUID().uuidString)!),clock:FakeCalendarClock(now))
        model.configureMeetings(calendars)
        await model.reconcileMeetings(startup:true)
        await eventually { model.feedItems.count == 2 }
        let emptyID = CalendarMeeting(event:event).id
        model.selectedID = emptyID
        XCTAssertEqual(model.selectedNote?.id,emptyID);XCTAssertEqual(model.selectedTranscript,.noRecording)
        let nav = SidebarCoordinator(route:.home){true};nav.navigate(to:.note(emptyID.uuidString));XCTAssertEqual(nav.route,.note(emptyID.uuidString))
        let note = try save(db,"Recording title",other.start)
        try await db.link(noteID:note.id,to:other)
        await eventually { model.notes.count == 1 && model.feedItems.first { $0.id == note.id }?.title == "Other meeting" }
        model.openRecordingPicker()
        XCTAssertEqual(model.recordingOptions.map(\.id),[note.id])
        await model.attachRecording(note.id)
        await eventually { model.selectedNote?.meeting?.id == emptyID && model.selectedTranscript == .ready("Body for Recording title") }
        XCTAssertEqual(model.selectedID,note.id); XCTAssertFalse(model.feedItems.contains { $0.id == emptyID })
        XCTAssertTrue(model.feedItems.contains { $0.id == CalendarMeeting(event:other).id && $0.isEmpty })
        XCTAssertEqual(model.noteCount,1)
        try await db.delete(note)
        await eventually { model.selectedID == nil && model.feedItems.count == 2 }
    }
    func testCalendarDisableHidesOpenEmptyAndRestoresSameUUIDWhileManualRecordingStays() async throws {
        let db=try AppDatabase(url:nil);let event=meetingEvent("Empty",now.addingTimeInterval(-7200))
        let source=MeetingTestSource([event]);let(model,calendars)=setup(db,source)
        await model.reconcileMeetings();await eventually{model.feedItems.count==1}
        let id=CalendarMeeting(event:event).id;model.selectedID=id
        await calendars.setEnabled(false,id:"a")
        // A stored card stays open outside the feed (search opens disabled-calendar meetings).
        XCTAssertEqual(model.selectedID,id);XCTAssertTrue(model.feedItems.isEmpty);XCTAssertEqual(try db.meetingSnapshot().meetings.count,1)
        await calendars.setEnabled(true,id:"a");XCTAssertEqual(model.feedItems.first?.id,id)
        let n=try save(db,"manual",event.start);try await db.link(noteID:n.id,to:event)
        await eventually{model.feedItems.count==1 && model.feedItems.first?.id==n.id}
        model.selectedID=n.id;await calendars.setEnabled(false,id:"a")
        XCTAssertEqual(model.selectedID,n.id);XCTAssertEqual(try db.meetingSnapshot().links.first?.link,.manual)
    }
    func testClockSignalFinishesMovedMeetingRegroupsZoneAndProjectionWithoutDatabaseWrite() async throws {
        let db=try AppDatabase(url:nil);let clock=FakeCalendarClock(calendarDate("2026-11-10T00:30:00Z"))
        let event=meetingEvent("Ongoing",calendarDate("2026-11-10T00:00:00Z"))
        let n=try save(db,"seed",event.start);try await db.link(noteID:n.id,to:event);try await db.delete(n)
        let source=MeetingTestSource([event]);let(model,calendars)=setup(db,source,clock:clock)
        let run=Task{await calendars.run()};defer{run.cancel()}
        await eventually{calendars.access == .fullAccess}
        XCTAssertTrue(model.feedItems.isEmpty)
        clock.tick(calendarDate("2026-11-10T01:01:00Z"))
        await eventually{model.feedItems.count==1}
        XCTAssertEqual(model.days.first?.date,calendarDate("2026-11-10T00:00:00Z"))
        clock.tick(clock.now,timeZone:TimeZone(identifier:"America/Los_Angeles")!)
        await eventually{model.timeZone.identifier == "America/Los_Angeles"}
        XCTAssertEqual(model.days.first?.date,calendarDate("2026-11-09T08:00:00Z"))
        XCTAssertEqual(model.formatted(event.start,"HH:mm"),"16:00")
        run.cancel();await run.value
    }
    func testMeetingPickerUsesSourceDayProximitySearchAndSignalsThenWritesManual() async throws {
        let db=try AppDatabase(url:nil);let date=now.addingTimeInterval(-7200)
        let n=try save(db,"AE2",date.addingTimeInterval(-2280))
        let daily=meetingEvent("Утренняя планёрка",date),near=meetingEvent("Near",date.addingTimeInterval(-1800))
        let outside=meetingEvent("Outside",date.addingTimeInterval(-3 * 86_400))
        let future=meetingEvent("Tomorrow",date.addingTimeInterval(86_400))
        let source=MeetingTestSource([daily,near,outside,future]);let(model,calendars)=setup(db,source)
        calendars.changeDebounce = .zero
        let run=Task{await calendars.run()};defer{run.cancel()}
        await eventually { calendars.access == .fullAccess }
        model.selectedID=n.id
        await eventually { model.selectedNote?.id == n.id }
        model.openMeetingPicker();await eventually { model.filteredMeetingOptions.count == 3 && !model.pickerLoading }
        XCTAssertEqual(model.filteredMeetingOptions.map(\.title),["Near","Утренняя планёрка","Tomorrow"])
        model.pickerQuery="утрен";XCTAssertEqual(model.filteredMeetingOptions.map(\.title),["Утренняя планёрка"])
        await model.chooseMeeting(daily)
        await eventually{model.selectedNote?.meeting?.title=="Утренняя планёрка"}
        XCTAssertEqual(model.selectedID,n.id);XCTAssertEqual(try db.meetingSnapshot().links.first?.link,.manual)
        model.openMeetingPicker()
        await eventually { model.pickerEvents.count == 3 && !model.pickerLoading }
        await source.update([meetingEvent("Renamed Daily",date)])
        await eventually{model.pickerEvents.map(\.title)==["Renamed Daily"]}
        run.cancel();await run.value
    }
    func testAttachPickerUpdatesAfterDatabaseImportAndFiltersNearbyDaysAndTitle() async throws {
        let db=try AppDatabase(url:nil);let event=meetingEvent("Empty",now.addingTimeInterval(-7200))
        let source=MeetingTestSource([event]);let(model,calendars)=setup(db,source)
        await model.reconcileMeetings();await eventually{model.feedItems.count==1}
        model.selectedID=CalendarMeeting(event:event).id;model.openRecordingPicker()
        XCTAssertTrue(model.recordingOptions.isEmpty)
        let close=try save(db,"Close title",event.start.addingTimeInterval(600))
        let far=try save(db,"Yesterday",event.start.addingTimeInterval(-86_400))
        _=try save(db,"Outside",event.start.addingTimeInterval(3 * 86_400))
        await eventually{model.notes.count==3}
        XCTAssertEqual(model.recordingOptions.map(\.id),[close.id,far.id])
        model.pickerQuery="close";XCTAssertEqual(model.recordingOptions.map(\.id),[close.id])
        withExtendedLifetime(calendars){}
    }
    func testCalendarStartupAndPostFailedPlaudSyncStillReconcileWithAutomaticSyncOff() async throws {
        let db=try AppDatabase(url:nil);let event=meetingEvent("Before",now.addingTimeInterval(-7200))
        let source=MeetingTestSource([event]);let plaud=ImportSource([[]]);await plaud.setFailure(.network)
        let(model,calendars)=setup(db,source,plaud:plaud)
        await model.start();await eventually{model.feedItems.first?.title=="Before"}
        XCTAssertFalse(model.automaticSync);XCTAssertNotNil(calendars.preferences.lastReconcile)
        await source.update([meetingEvent("After",event.start)])
        await model.sync(manual:true);await eventually{model.feedItems.contains{$0.title=="After"}}
        XCTAssertNotNil(model.syncError)
    }
    func testImportedOldRecordingIsLinkedThroughNormalImporterAndManualSurvivesResync() async throws {
        let db=try AppDatabase(url:nil);let date=now.addingTimeInterval(-120 * 86_400)
        let record=try PlaudRecording(id:"history",name:"Plaud title",start:date.addingTimeInterval(1260),duration:1200)
        let event=meetingEvent("Calendar title",date)
        let source=MeetingTestSource([event]);let plaud=ImportSource([[record]])
        await plaud.setTranscript(record.id,[syntheticTranscript()])
        let(model,calendars)=setup(db,source,plaud:plaud)
        await model.performImport(from:date,through:date)
        await eventually{model.feedItems.first?.title=="Calendar title"}
        let id=AppDatabase.noteID(for:record.id);XCTAssertEqual(try db.meetingSnapshot().links.first?.link,.auto)
        let manual=meetingEvent("Manual",date.addingTimeInterval(7200));try await db.link(noteID:id,to:manual)
        await model.performImport(from:date,through:date)
        XCTAssertEqual(try db.meetingSnapshot().links.first?.link,.manual)
        XCTAssertEqual(try db.meetingSnapshot().links.first?.meetingID,CalendarMeeting(event:manual).id)
        XCTAssertEqual(try db.notes().first?.title,"Plaud title")
        withExtendedLifetime(calendars){}
    }
}
