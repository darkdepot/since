import XCTest
import AppKit
@testable import SinceKit

actor FakeCalendarSource: CalendarSource {
    var access: CalendarAccess
    var available: [SourceCalendar]
    var items: [CalendarEvent]
    var failure: Bool = false
    var requests = 0
    var reads = 0
    var requestedIDs: Set<String> = []
    var requestedInterval: DateInterval?
    let stream: AsyncStream<Void>
    let continuation: AsyncStream<Void>.Continuation
    init(access: CalendarAccess = .fullAccess, calendars: [SourceCalendar] = [.init(id: "a", title: "Work", account: "Account")], events: [CalendarEvent] = []) {
        self.access = access; available = calendars; items = events
        (stream, continuation) = AsyncStream.makeStream()
    }
    func accessStatus() -> CalendarAccess { access }
    func requestAccess() throws { requests += 1; if failure { throw CalendarTestError.failed }; access = .fullAccess }
    func calendars() throws -> [SourceCalendar] { if failure { throw CalendarTestError.failed }; return available }
    func events(in interval: DateInterval, calendarIDs: Set<String>) throws -> [CalendarEvent] {
        reads += 1; requestedIDs = calendarIDs; requestedInterval = interval
        if failure { throw CalendarTestError.failed }; return items
    }
    func calendarItems(withExternalIdentifier identifier: String) throws -> [CalendarEvent] { [] }
    func changes() -> AsyncStream<Void> { stream }
    func setAccess(_ value: CalendarAccess) { access = value }
    func setFailure(_ value: Bool) { failure = value }
    func setEvents(_ value: [CalendarEvent]) { items = value; continuation.yield(()) }
}
enum CalendarTestError: LocalizedError {
    case failed
    var errorDescription: String? { "Registration failed" }
}
actor SuspendedAccessCalendarSource: CalendarSource {
    let access: CalendarAccess
    var available: [SourceCalendar]
    var items: [CalendarEvent]
    var failure: Bool
    private(set) var requestStarted = false
    private(set) var refreshStarted = false
    private(set) var eventsStarted = false
    private(set) var statusReads = 0
    private var requestGate: CheckedContinuation<Void, Never>?
    private var refreshGate: CheckedContinuation<Void, Never>?
    private var eventsGate: CheckedContinuation<Void, Never>?
    private var holdNextRefresh = false
    private var holdNextEvents = false
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init(access: CalendarAccess, calendars: [SourceCalendar] = [], events: [CalendarEvent] = [],
         holdAccess: Bool = false, holdEvents: Bool = false, failure: Bool = false) {
        self.access = access; self.available = calendars; self.items = events; self.failure = failure
        self.holdNextRefresh = holdAccess; self.holdNextEvents = holdEvents
        (stream, continuation) = AsyncStream.makeStream()
    }
    func accessStatus() async -> CalendarAccess {
        statusReads += 1
        if holdNextRefresh {
            holdNextRefresh = false
            await withCheckedContinuation { refreshGate = $0; refreshStarted = true }
        }
        return access
    }
    func requestAccess() async throws {
        await withCheckedContinuation { requestGate = $0; requestStarted = true }
        throw CalendarTestError.failed
    }
    func calendars() throws -> [SourceCalendar] { if failure { throw CalendarTestError.failed }; return available }
    func events(in interval: DateInterval, calendarIDs: Set<String>) async throws -> [CalendarEvent] {
        if holdNextEvents {
            holdNextEvents = false
            await withCheckedContinuation { eventsGate = $0; eventsStarted = true }
        }
        if failure { throw CalendarTestError.failed }
        return items
    }
    func calendarItems(withExternalIdentifier identifier: String) throws -> [CalendarEvent] { [] }
    func changes() -> AsyncStream<Void> { stream }
    func signalHeldRefresh() { holdNextRefresh = true; continuation.yield(()) }
    func holdNextEventsRead() { eventsStarted = false; holdNextEvents = true }
    func failRequest() { requestGate?.resume(); requestGate = nil }
    func finishRefresh() { refreshGate?.resume(); refreshGate = nil }
    func finishEvents() { eventsGate?.resume(); eventsGate = nil }
}
@MainActor final class FakeCalendarClock: CalendarClock {
    var now: Date
    var timeZone: TimeZone
    let stream: AsyncStream<Void>
    let continuation: AsyncStream<Void>.Continuation
    init(_ now: Date, timeZone: TimeZone = .gmt) {
        self.now = now; self.timeZone = timeZone
        (stream, continuation) = AsyncStream.makeStream()
    }
    func updates() -> AsyncStream<Void> { stream }
    func tick(_ date: Date, timeZone: TimeZone? = nil) {
        now = date; if let timeZone { self.timeZone = timeZone }; continuation.yield(())
    }
}
@MainActor final class FakeLoginController: LoginItemController {
    var status: LoginItemStatus = .disabled
    var approval = false
    var fails = false
    var writes: [Bool] = []
    func setEnabled(_ enabled: Bool) async throws {
        writes.append(enabled)
        if fails { throw CalendarTestError.failed }
        status = enabled ? (approval ? .requiresApproval : .enabled) : .disabled
    }
}
func calendarDate(_ value: String) -> Date { PlaudTime.parseUTC(value)! }
func calendarEvent(_ id: String, _ start: String, _ end: String, calendar: String = "a", occurrence: String? = nil,
                   allDay: Bool = false, declined: Bool = false) -> CalendarEvent {
    .init(calendarItemExternalID: id, occurrenceStart: occurrence.map(calendarDate), calendarID: calendar,
          calendarTitle: "Work", title: id, start: calendarDate(start), end: calendarDate(end), isAllDay: allDay,
          isDeclined: declined, hasRecurrenceRules: occurrence != nil)
}

@MainActor final class CalendarTests: XCTestCase {
    private var suites: [String] = []
    override func tearDown() { for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }; super.tearDown() }
    func defaults() -> UserDefaults {
        let suite = "test-calendar-" + UUID().uuidString; suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }
    func make(_ source: FakeCalendarSource, clock: FakeCalendarClock? = nil) -> CalendarModel {
        CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults()),
                      clock: clock ?? FakeCalendarClock(calendarDate("2026-11-09T10:00:00Z")))
    }
    func testTodayAndTomorrowUseFourteenDayReadWindowAndFilterNonMeetings() async throws {
        let events = [
            calendarEvent("ongoing", "2026-11-09T09:00:00Z", "2026-11-09T11:00:00Z"),
            calendarEvent("finished", "2026-11-09T08:00:00Z", "2026-11-09T10:00:00Z"),
            calendarEvent("tomorrow", "2026-11-10T09:00:00Z", "2026-11-10T10:00:00Z"),
            calendarEvent("skip-day", "2026-11-12T09:00:00Z", "2026-11-12T10:00:00Z"),
            calendarEvent("third", "2026-11-15T09:00:00Z", "2026-11-15T10:00:00Z"),
            calendarEvent("fourth", "2026-11-16T09:00:00Z", "2026-11-16T10:00:00Z"),
            calendarEvent("outside", "2026-11-23T00:00:00Z", "2026-11-23T01:00:00Z"),
            calendarEvent("all-day", "2026-11-09T00:00:00Z", "2026-11-10T00:00:00Z", allDay: true),
            calendarEvent("declined", "2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z", declined: true),
            calendarEvent("disabled", "2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z", calendar: "off"),
            calendarEvent("invalid", "2026-11-09T12:00:00Z", "2026-11-09T11:00:00Z")]
        let source = FakeCalendarSource(events: events)
        let model = make(source); await model.refresh()
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["ongoing", "tomorrow"])
        let interval = await source.requestedInterval
        XCTAssertEqual(interval?.start, calendarDate("2026-11-09T00:00:00Z"))
        XCTAssertEqual(interval?.end, calendarDate("2026-11-23T00:00:00Z"))
        await source.setEvents([events[6]]); await model.refresh()
        XCTAssertEqual(model.homeState, .upcoming([]))
    }
    func testComingUpExcludesDayAfterTomorrowEvenWhenTomorrowIsEmpty() async {
        let today = calendarEvent("today", "2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z")
        let later = calendarEvent("later", "2026-11-11T00:00:00Z", "2026-11-11T01:00:00Z")
        let source = FakeCalendarSource(events: [later, today])
        let model = make(source); await model.refresh()
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["today"])
        await source.setEvents([later]); await model.refresh()
        XCTAssertEqual(model.homeState, .upcoming([]))
    }
    func testTomorrowOnlyKeepsMultipleMeetingsSortedAndDeduplicated() async {
        let first = calendarEvent("first", "2026-11-10T00:00:00Z", "2026-11-10T01:00:00Z")
        let copy = calendarEvent("first", "2026-11-10T00:00:00Z", "2026-11-10T01:00:00Z", calendar: "b")
        let second = calendarEvent("second", "2026-11-10T12:00:00Z", "2026-11-10T13:00:00Z")
        let model = make(FakeCalendarSource(calendars: [.init(id: "b", title: "Copy", account: "B"), .init(id: "a", title: "Work", account: "A")], events: [second, copy, first]))
        await model.refresh()
        XCTAssertEqual(model.days.count, 1)
        XCTAssertEqual(model.days.first?.date, calendarDate("2026-11-10T00:00:00Z"))
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["first", "second"])
        XCTAssertEqual(model.days.flatMap(\.events).map(\.calendarID), ["a", "a"])
    }
    func testMacMidnightBoundaryAdmitsFormerDayAfterTomorrowOnClockTick() async {
        let clock = FakeCalendarClock(calendarDate("2026-11-09T15:59:00Z"), timeZone: TimeZone(identifier: "Etc/GMT-8")!)
        let ongoing = calendarEvent("overnight", "2026-11-08T15:00:00Z", "2026-11-09T18:00:00Z")
        let tomorrow = calendarEvent("tomorrow midnight", "2026-11-09T16:00:00Z", "2026-11-09T17:00:00Z")
        let later = calendarEvent("next midnight", "2026-11-10T16:00:00Z", "2026-11-10T17:00:00Z")
        let source = FakeCalendarSource(events: [later, tomorrow, ongoing, ongoing])
        let model = make(source, clock: clock)
        let task = Task { await model.run() }; defer { task.cancel() }
        await eventually { model.days.count == 2 }
        XCTAssertEqual(model.days.map(\.date), [calendarDate("2026-11-08T16:00:00Z"), calendarDate("2026-11-09T16:00:00Z")])
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["overnight", "tomorrow midnight"])
        clock.tick(calendarDate("2026-11-09T16:00:00Z"))
        await eventually { model.days.flatMap(\.events).map(\.title) == ["overnight", "tomorrow midnight", "next midnight"] }
        XCTAssertEqual(model.days.map(\.date), [calendarDate("2026-11-09T16:00:00Z"), calendarDate("2026-11-10T16:00:00Z")])
        XCTAssertEqual(model.days.first?.events.filter { $0.title == "overnight" }.count, 1)
        task.cancel(); await task.value
    }
    func testTomorrowStartsAtMidnightAfterTodayStartsAtOneDuringDSTTransition() async {
        let zone = TimeZone(identifier: "America/Santiago")!
        let clock = FakeCalendarClock(calendarDate("2026-09-06T12:00:00Z"), timeZone: zone)
        let source = FakeCalendarSource(events: [
            calendarEvent("today", "2026-09-06T13:00:00Z", "2026-09-06T14:00:00Z"),
            calendarEvent("tomorrow midnight", "2026-09-07T03:00:00Z", "2026-09-07T04:00:00Z"),
            calendarEvent("day after tomorrow", "2026-09-08T03:00:00Z", "2026-09-08T04:00:00Z")])
        let model = make(source, clock: clock); await model.refresh()
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        XCTAssertEqual(calendar.component(.hour, from: calendar.startOfDay(for: clock.now)), 1)
        XCTAssertEqual(model.days.map(\.date), [calendarDate("2026-09-06T04:00:00Z"), calendarDate("2026-09-07T03:00:00Z")])
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["today", "tomorrow midnight"])
    }
    func testDuplicateOccurrenceUsesFirstEnabledCalendarAndDistinctOccurrencesSurvive() async {
        let one = calendarEvent("shared", "2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z", calendar: "b", occurrence: "2026-11-09T11:00:00Z")
        let two = calendarEvent("shared", "2026-11-09T12:00:00Z", "2026-11-09T13:00:00Z", occurrence: "2026-11-09T11:00:00Z")
        let next = calendarEvent("shared", "2026-11-10T12:00:00Z", "2026-11-10T13:00:00Z", occurrence: "2026-11-10T11:00:00Z")
        let source = FakeCalendarSource(calendars: [.init(id: "b", title: "Copy", account: "Other"), .init(id: "a", title: "Work", account: "Account")], events: [one, two, next])
        let model = make(source); await model.refresh()
        XCTAssertEqual(model.days.flatMap(\.events).map(\.calendarID), ["a", "a"])
        XCTAssertEqual(model.days.flatMap(\.events).map(\.occurrenceStart), [two.occurrenceStart, next.occurrenceStart])
        await model.setEnabled(false, id: "a")
        XCTAssertEqual(model.days.flatMap(\.events).map(\.calendarID), ["b"])
        let ids = await source.requestedIDs; XCTAssertEqual(ids, ["b"])
    }
    func testAccessStatesSelectHomeWithoutReadingOrRequestingUntilExplicitAction() async {
        for access in CalendarAccess.allCases {
            let source = FakeCalendarSource(access: access); let model = make(source); await model.refresh()
            XCTAssertEqual(model.access, access)
            XCTAssertEqual(model.homeState, access == .notDetermined ? .connect : access == .fullAccess ? .upcoming([]) : .denied)
            let reads = await source.reads; let requests = await source.requests
            XCTAssertEqual(reads, access == .fullAccess ? 1 : 0); XCTAssertEqual(requests, 0)
        }
        let source = FakeCalendarSource(access: .notDetermined)
        let model = make(source); await model.requestAccess()
        XCTAssertEqual(model.access, .fullAccess); XCTAssertEqual(model.homeState, .upcoming([]))
        let requests = await source.requests; XCTAssertEqual(requests, 1)
        await source.setFailure(true); await model.refresh()
        guard case .failed = model.homeState else { return XCTFail("Read error must not masquerade as no meetings") }
        await source.setAccess(.denied); await model.refresh()
        XCTAssertEqual(model.homeState, .denied); XCTAssertTrue(model.days.isEmpty)
    }
    func testMinuteClockRemovesFinishedMeetingAndRollsDayWithoutSourceSignal() async throws {
        let clock = FakeCalendarClock(calendarDate("2026-11-09T23:58:00Z"))
        let source = FakeCalendarSource(events: [calendarEvent("ends", "2026-11-09T23:00:00Z", "2026-11-09T23:59:00Z"), calendarEvent("next", "2026-11-10T01:00:00Z", "2026-11-10T02:00:00Z")])
        let model = make(source, clock: clock)
        model.changeDebounce = .zero
        let task = Task { await model.run() }; defer { task.cancel() }
        await eventually { model.days.count == 2 }
        clock.tick(calendarDate("2026-11-09T23:59:00Z"))
        await eventually { model.days.flatMap(\.events).map(\.title) == ["next"] }
        clock.tick(calendarDate("2026-11-10T00:00:00Z"))
        await eventually { await source.requestedInterval?.start == calendarDate("2026-11-10T00:00:00Z") }
        XCTAssertEqual(model.displayNow, clock.now)
        let interval = await source.requestedInterval
        XCTAssertEqual(interval?.start, calendarDate("2026-11-10T00:00:00Z"))
        await source.setEvents([])
        await eventually { model.days.isEmpty }
        task.cancel(); await task.value
    }
    func testSystemRefreshSignalsForwardDayTimeZoneWakeAndActivationWithoutReadingCalendars() async {
        let updates = SystemCalendarClock().updates()
        var received = 0
        let task = Task { for await _ in updates { received += 1 } }
        defer { task.cancel() }
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, NSApplication.didBecomeActiveNotification] {
            let expected = received + 1
            NotificationCenter.default.post(name: name, object: nil)
            await eventually { received == expected }
        }
        let expected = received + 1
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await eventually { received == expected }
        task.cancel(); await task.value
    }
    func testMacTimeZoneBoundaryAndChangedZoneUseLocalDayNotUTC() async {
        let clock = FakeCalendarClock(calendarDate("2026-11-09T17:00:00Z"), timeZone: TimeZone(identifier: "Etc/GMT-8")!)
        let source = FakeCalendarSource(events: [calendarEvent("local today", "2026-11-09T18:00:00Z", "2026-11-09T19:00:00Z")])
        let model = make(source, clock: clock); await model.refresh()
        XCTAssertEqual(model.days.first?.date, calendarDate("2026-11-09T16:00:00Z"))
        clock.timeZone = .gmt; await model.refresh()
        XCTAssertEqual(model.days.first?.date, calendarDate("2026-11-09T00:00:00Z"))
    }
    func testCalendarSelectionPersistsByIdentifierAndNewCalendarIsEnabled() async {
        let defaults = defaults(); let preferences = CalendarPreferences(defaults: defaults)
        let source = FakeCalendarSource(calendars: [.init(id: "b", title: "Personal", account: "B"), .init(id: "a", title: "Work", account: "A")])
        let clock = FakeCalendarClock(Date())
        let model = CalendarModel(source: source, preferences: preferences, clock: clock)
        await model.refresh(); XCTAssertEqual(model.accounts.map(\.title), ["A", "B"])
        await model.setEnabled(false, id: "b")
        let recreated = CalendarPreferences(defaults: defaults)
        XCTAssertFalse(recreated.isEnabled("b")); XCTAssertTrue(recreated.isEnabled("new")); XCTAssertTrue(recreated.isEnabled("a"))
        recreated.setEnabled(true, id: "b"); XCTAssertTrue(preferences.disabledIDs.isEmpty)
        XCTAssertEqual(CalendarTone.forIdentifier("a"), .purple) // SHA256(a) starts with ca (202) -> index 2
    }
    func testSameNamedAccountsRemainSeparateAndRequestFailureStaysConnect() async {
        let source = FakeCalendarSource(access: .notDetermined, calendars: [
            .init(id: "a", title: "A", account: "Google", accountID: "account-1"),
            .init(id: "b", title: "B", account: "Google", accountID: "account-2")])
        let model = make(source)
        await source.setFailure(true); await model.requestAccess()
        XCTAssertEqual(model.homeState, .connect); XCTAssertNotNil(model.error); XCTAssertFalse(model.requesting)
        await source.setFailure(false); await model.requestAccess()
        XCTAssertEqual(model.accounts.map(\.id), ["account-1", "account-2"])
        XCTAssertEqual(model.accounts.map(\.title), ["Google", "Google"])
    }
    func testRequestFailureWaitsForConcurrentSignalRefreshAndPreservesError() async {
        for access in [CalendarAccess.notDetermined, .fullAccess] {
            let source = SuspendedAccessCalendarSource(access: access)
            let model = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults()),
                                      clock: FakeCalendarClock(calendarDate("2026-11-09T10:00:00Z")))
            model.changeDebounce = .zero // This test drives the signalled refresh step by step.
            let run = Task { await model.run() }
            for _ in 0..<200 {
                if await source.statusReads > 0 { break }
                await Task.yield()
            }
            var requestFinished = false
            let request = Task { await model.requestAccess(); requestFinished = true }
            for _ in 0..<200 {
                if await source.requestStarted { break }
                await Task.yield()
            }
            let requestStarted = await source.requestStarted
            XCTAssertTrue(requestStarted)
            await source.signalHeldRefresh()
            for _ in 0..<200 {
                if await source.refreshStarted { break }
                await Task.yield()
            }
            let refreshStarted = await source.refreshStarted
            XCTAssertTrue(refreshStarted)
            await source.failRequest()
            // Let the request's MainActor continuation reach the still-held refresh.
            for _ in 0..<100 { await Task.yield() }
            XCTAssertTrue(model.requesting, "Access action stays busy until its pending refresh finishes")
            XCTAssertFalse(requestFinished, "Awaiting refresh must join the in-flight work")
            await source.finishRefresh()
            await request.value
            for _ in 0..<200 {
                if await source.statusReads >= 3 { break }
                await Task.yield()
            }
            run.cancel(); await run.value
            XCTAssertFalse(model.requesting)
            XCTAssertEqual(model.error, "Registration failed", "Concurrent refresh must not erase the request error")
            let reads = await source.statusReads
            XCTAssertGreaterThanOrEqual(reads, 3, "Initial, signalled and coalesced refreshes must finish")
        }
    }
    func testReadWindowStaysFourteenLocalDaysAcrossDSTWhileDisplayOnlyIncludesTomorrow() async {
        let now = calendarDate("2026-10-31T12:00:00Z")
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let clock = FakeCalendarClock(now, timeZone: zone)
        let source = FakeCalendarSource(events: [
            calendarEvent("one", "2026-11-01T18:00:00Z", "2026-11-01T19:00:00Z"),
            calendarEvent("two", "2026-11-02T18:00:00Z", "2026-11-02T19:00:00Z"),
            calendarEvent("three", "2026-11-03T18:00:00Z", "2026-11-03T19:00:00Z"),
            calendarEvent("four", "2026-11-04T18:00:00Z", "2026-11-04T19:00:00Z")])
        let model = make(source, clock: clock); await model.refresh()
        XCTAssertEqual(model.days.flatMap(\.events).map(\.title), ["one"])
        let range = await source.requestedInterval
        XCTAssertEqual(range?.start, calendarDate("2026-10-31T07:00:00Z"))
        XCTAssertEqual(range?.end, calendarDate("2026-11-14T08:00:00Z"))
    }
    func testLoginControllerReportsActualRegistrationApprovalFailureAndDisable() async {
        let controller = FakeLoginController(); let model = GeneralSettingsModel(defaults: defaults(), login: controller)
        XCTAssertFalse(model.loginIsOn)
        await model.setLoginEnabled(true); XCTAssertEqual(model.loginStatus, .enabled)
        await model.setLoginEnabled(false); XCTAssertEqual(model.loginStatus, .disabled)
        controller.approval = true
        await model.setLoginEnabled(true); XCTAssertEqual(model.loginStatus, .requiresApproval); XCTAssertTrue(model.loginIsOn)
        XCTAssertEqual(model.loginDetail, "Waiting for approval in System Settings.")
        controller.fails = true
        await model.setLoginEnabled(false); XCTAssertEqual(model.loginStatus, .requiresApproval); XCTAssertNotNil(model.loginError)
        controller.fails = false
        await model.setLoginEnabled(false); XCTAssertEqual(model.loginStatus, .disabled); XCTAssertNil(model.loginError)
        XCTAssertEqual(controller.writes, [true, false, true, false, false])
    }
    func testAppearanceDefaultsSystemPersistsAndMapsWithoutTouchingNSApp() {
        let defaults = defaults(); var applied: [NSAppearance.Name?] = []
        let model = GeneralSettingsModel(defaults: defaults, login: FakeLoginController()) { applied.append($0) }
        XCTAssertEqual(model.appearance, .system); XCTAssertTrue(applied.isEmpty)
        model.applySavedAppearance(); XCTAssertEqual(applied.count, 1); XCTAssertNil(applied[0]); applied = []
        XCTAssertNil(appearanceName(for: .system)); XCTAssertEqual(appearanceName(for: .light), .aqua); XCTAssertEqual(appearanceName(for: .dark), .darkAqua)
        model.appearance = .light; model.appearance = .dark; model.appearance = .system
        XCTAssertEqual(applied, [.aqua, .darkAqua, nil])
        model.appearance = .dark
        let reopened = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        XCTAssertEqual(reopened.appearance, .dark)
    }
    func testReminderUsesOneShotDeadlinesForEligibleMeetingsAndOverlaps() async throws {
        let clock = FakeCalendarClock(calendarDate("2026-12-18T13:58:27Z"))
        let start = calendarDate("2026-12-18T14:00:00Z")
        let guest = [person("reed@example.test")]
        let first = peopleEvent("Weekly", start, participants: guest)
        let next = peopleEvent("Design", start.addingTimeInterval(120), participants: guest)
        let source = FakeCalendarSource(events: [
            next, first, first, peopleEvent("Solo", clock.now, participants: []),
            peopleEvent("Declined", clock.now, participants: guest, declined: true),
            peopleEvent("Hidden", clock.now, calendar: "off", participants: guest),
            CalendarEvent(calendarItemExternalID: "Day", calendarID: "a", title: "Day", start: clock.now,
                          end: start.addingTimeInterval(86400), isAllDay: true, participants: guest)
        ])
        let model = make(source, clock: clock)
        await model.refresh()
        XCTAssertTrue(model.reminders.isEmpty)
        let timer = try XCTUnwrap(model.reminderTimer)
        XCTAssertEqual(timer.fireDate.timeIntervalSinceNow, 33, accuracy: 1)
        clock.now = start.addingTimeInterval(-60)
        timer.fire()
        XCTAssertFalse(timer.isValid)
        XCTAssertEqual(model.reminders, [first])
        clock.now = start.addingTimeInterval(60)
        model.reminderTimer?.fire()
        XCTAssertEqual(model.reminders, [first, next])
        clock.now = start.addingTimeInterval(299)
        model.reminderTimer?.fire()
        XCTAssertEqual(model.reminders, [first, next])
        clock.now = start.addingTimeInterval(300)
        model.reminderTimer?.fire()
        XCTAssertEqual(model.reminders, [next])
        clock.now = start.addingTimeInterval(420)
        model.reminderTimer?.fire()
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertNil(model.reminderTimer)
        let reads = await source.reads
        XCTAssertEqual(reads, 1)
    }

    func testShortMeetingReminderSurvivesMidnightButDoesNotReappearInComingUp() async {
        let start = calendarDate("2026-12-18T23:58:00Z")
        let short = CalendarEvent(calendarItemExternalID: "Brief", calendarID: "a", title: "Brief",
                                  start: start, end: start.addingTimeInterval(60), participants: [person("reed@example.test")])
        let clock = FakeCalendarClock(start)
        let model = CalendarModel(source: MeetingTestSource([short]), preferences: .init(defaults: defaults()), clock: clock)
        await model.refresh()
        XCTAssertEqual(model.reminders, [short])
        clock.now = calendarDate("2026-12-19T00:02:00Z")
        await model.refresh(clockOnly: true)
        XCTAssertTrue(model.days.isEmpty)
        XCTAssertEqual(model.reminders, [short])
        clock.now = calendarDate("2026-12-19T00:03:00Z")
        model.reminderTimer?.fire()
        XCTAssertTrue(model.reminders.isEmpty)
    }

    func testReminderReschedulesOnSourceChangeWakeAndAccessLoss() async throws {
        let clock = FakeCalendarClock(calendarDate("2026-12-18T13:58:00Z"))
        let guest = [person("reed@example.test")]
        let original = peopleEvent("Review", clock.now.addingTimeInterval(600), participants: guest)
        let moved = peopleEvent("Review", clock.now.addingTimeInterval(120), participants: guest)
        let source = FakeCalendarSource(events: [original])
        let model = make(source, clock: clock)
        model.changeDebounce = .zero
        let work = Task { await model.run() }
        defer { work.cancel() }
        await eventually { model.liveEvents == [original] }
        let old = try XCTUnwrap(model.reminderTimer)
        await source.setEvents([moved])
        await eventually { model.liveEvents == [moved] }
        XCTAssertFalse(old.isValid)
        XCTAssertEqual(try XCTUnwrap(model.reminderTimer).fireDate.timeIntervalSinceNow, 60, accuracy: 1)
        clock.now = moved.start
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await eventually { model.reminders == [moved] }
        await model.setEnabled(false, id: "a")
        XCTAssertTrue(model.reminders.isEmpty)
        await model.setEnabled(true, id: "a")
        XCTAssertEqual(model.reminders, [moved])
        await source.setAccess(.denied)
        await model.refresh()
        XCTAssertTrue(model.reminders.isEmpty)
        XCTAssertNil(model.reminderTimer)
    }

    private func eventually(timeout: Duration = .seconds(5), _ predicate: () async -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let passed = await predicate()
        XCTAssertTrue(passed)
    }
}
