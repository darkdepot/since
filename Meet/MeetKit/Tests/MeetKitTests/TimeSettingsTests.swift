import XCTest
import AppKit
import SwiftUI
@testable import MeetKit

@MainActor final class TimeSettingsTests: XCTestCase {
    func testHomeTimeColumnFitsLongestTwelveHourValue() throws {
        let time = Text("11:59 PM").meetText(.body).monospacedDigit().lineLimit(1).fixedSize()
        let image = try XCTUnwrap(ImageRenderer(content: time).cgImage)
        // Person, company and space pages draw the same row and time column.
        XCTAssertGreaterThanOrEqual(MeetSize.noteTime, CGFloat(image.width))
    }

    func testSettingsPersistAndInvalidStoredValuesUsePreviousDefaults() {
        let defaults = defaults()
        let settings = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        XCTAssertEqual(settings.timeFormat, .twentyFourHour)
        XCTAssertEqual(settings.timeZoneIdentifier, "")
        XCTAssertEqual(settings.timeZoneDetail, "Times and days follow the Mac’s time zone")
        settings.timeFormat = .twelveHour
        settings.timeZoneIdentifier = "America/Los_Angeles"
        let reopened = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        XCTAssertEqual(reopened.timeFormat, .twelveHour)
        XCTAssertEqual(reopened.timeZoneIdentifier, "America/Los_Angeles")
        XCTAssertEqual(reopened.timeZoneDetail, "Times and days follow the selected time zone")
        defaults.set("invalid", forKey: "meetTimeFormat")
        defaults.set("invalid", forKey: "meetTimeZone")
        let fallback = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        XCTAssertEqual(fallback.timeFormat, .twentyFourHour)
        XCTAssertEqual(fallback.timeZoneIdentifier, "")
    }

    func testExistingFormattingCallsChangeImmediatelyAndRefreshNeverResetsChoice() throws {
        let now = calendarDate("2026-11-04T23:59:00Z")
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = try model(now)
        model.configureTimeSettings(settings)
        XCTAssertEqual(model.formatted(now, "HH:mm"), "23:59")
        settings.timeFormat = .twelveHour
        XCTAssertEqual(model.formatted(now, "HH:mm"), "11:59 PM")
        XCTAssertEqual(model.formatted(now, "MMM d · HH:mm"), "Nov 4 · 11:59 PM")
        XCTAssertEqual(model.formatted(now, "yyyy-MM-dd"), "2026-11-04")
        settings.timeZoneIdentifier = "Asia/Tokyo"
        XCTAssertEqual(model.formatted(now, "MMM d · HH:mm"), "Nov 5 · 8:59 AM")
        model.refreshFeed(now: now, timeZone: TimeZone(identifier: "Etc/GMT-8")!)
        XCTAssertEqual(model.displayTimeZone.identifier, "Asia/Tokyo")
        XCTAssertEqual(model.timeZone.identifier, "Etc/GMT-8")
        XCTAssertEqual(model.formatted(now, "HH:mm"), "8:59 AM")
        settings.timeZoneIdentifier = ""
        XCTAssertEqual(model.formatted(now, "HH:mm"), "7:59 AM")
        settings.timeFormat = .twentyFourHour
        XCTAssertEqual(model.formatted(now, "HH:mm"), "07:59")
        model.refreshFeed(now: now, timeZone: .gmt)
        XCTAssertEqual(model.formatted(now, "HH:mm"), "23:59")
    }

    func testHomeRegroupsDaysAndTodayLabelWithoutChangingSavedDatesOrTranscript() async throws {
        let now = calendarDate("2026-11-04T10:00:00Z")
        let store = try MeetDatabase(url: nil)
        _ = try store.save(recording: syntheticRecord("before-midnight", "2026-11-03T23:30:00"), transcript: "**Speaker 1** · 2:15\nHello\n")
        _ = try store.save(recording: syntheticRecord("after-midnight", "2026-11-04T00:30:00"), transcript: "Hello")
        let saved = try store.notes().map(\.date)
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = MeetModel(source: ImportSource([[]]), database: store, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        model.configureTimeSettings(settings)
        XCTAssertEqual(model.days.count, 2)
        XCTAssertEqual(model.searchDay(model.days[0].date), "Today")
        settings.timeZoneIdentifier = "America/Los_Angeles"
        settings.timeFormat = .twelveHour
        XCTAssertEqual(model.days.count, 1)
        XCTAssertEqual(model.searchDay(model.days[0].date), "Tue, Nov 3")
        XCTAssertEqual(model.days[0].notes.count, 2)
        let item = try XCTUnwrap(model.notes.first { $0.plaudID == "before-midnight" })
        model.selectedID = item.id
        await model.waitForTranscript(.ready(try XCTUnwrap(store.note(item.id)).transcript))
        XCTAssertEqual(model.selectedUtterances?.first?.timecode, "2:15")
        XCTAssertEqual(try store.notes().map(\.date), saved)
        XCTAssertEqual(model.timeZone, .gmt)
    }

    func testUpcomingRegroupsSynchronouslyAndClockConfigureKeepExplicitZone() async throws {
        let now = calendarDate("2026-11-04T20:00:00Z")
        let event = calendarEvent("Evening", "2026-11-04T23:30:00Z", "2026-11-05T00:30:00Z")
        let clock = FakeCalendarClock(now)
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]), preferences: CalendarPreferences(defaults: defaults()), clock: clock)
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = try model(now)
        model.configureTimeSettings(settings)
        calendars.configureTimeSettings(settings)
        await calendars.refresh()
        XCTAssertEqual(calendars.days.first?.date, calendarDate("2026-11-04T00:00:00Z"))
        settings.timeZoneIdentifier = "Asia/Tokyo"
        settings.timeFormat = .twelveHour
        XCTAssertEqual(calendars.days.first?.date, calendarDate("2026-11-04T15:00:00Z"))
        XCTAssertEqual(MeetUpcomingMeetingRow(event: event, timeZone: calendars.displayTimeZone, timeFormat: calendars.timeFormat).timeRange, "8:30 AM – 9:30 AM")
        clock.timeZone = TimeZone(identifier: "Etc/GMT-8")!
        await calendars.refresh()
        model.configureMeetings(calendars)
        model.configureMeetings(calendars, force: true)
        XCTAssertEqual(model.timeZone, clock.timeZone)
        XCTAssertEqual(calendars.timeZone, clock.timeZone)
        XCTAssertEqual(model.displayTimeZone.identifier, "Asia/Tokyo")
        XCTAssertEqual(calendars.displayTimeZone.identifier, "Asia/Tokyo")
        XCTAssertEqual(model.formatted(event.start, "HH:mm"), "8:30 AM")
        settings.timeZoneIdentifier = ""
        XCTAssertEqual(calendars.displayTimeZone, clock.timeZone)
        XCTAssertEqual(model.displayTimeZone, clock.timeZone)
        clock.timeZone = .gmt
        await calendars.refresh()
        XCTAssertEqual(model.formatted(event.start, "HH:mm"), "11:30 PM")
        XCTAssertEqual(calendars.displayTimeZone, .gmt)
    }

    func testImportAndReconciliationKeepSystemDayBoundariesWithDisplayOverride() async throws {
        let now = calendarDate("2026-11-04T23:59:00Z")
        let systemZone = TimeZone(identifier: "Etc/GMT-8")!
        let included = try syntheticRecord("system-day", "2026-11-04T20:00:00")
        let excluded = try syntheticRecord("display-day-only", "2026-11-04T10:00:00")
        let source = ImportSource([[included, excluded]])
        await source.setTranscript(included.id, [syntheticTranscript()])
        let calendarSource = FakeCalendarSource()
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-86400))
        let store = try MeetDatabase(url: nil)
        let model = MeetModel(source: source, database: store, preferences: preferences, timeZone: systemZone, now: { now })
        let calendars = CalendarModel(source: calendarSource, preferences: CalendarPreferences(defaults: defaults()), clock: FakeCalendarClock(now, timeZone: systemZone))
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        model.configureTimeSettings(settings)
        model.configureMeetings(calendars)
        settings.timeZoneIdentifier = "America/Los_Angeles"
        settings.timeFormat = .twelveHour
        await model.performImport(from: now, through: now)
        XCTAssertEqual(model.timeZone, systemZone)
        let interval = await calendarSource.requestedInterval
        XCTAssertEqual(interval, MeetingRules.readInterval(now: now, firstLaunch: preferences.firstLaunch, lastReconcile: nil, startup: false, timeZone: systemZone))
        let requests = await source.requests
        XCTAssertEqual(requests.count, 1)
        // Import pads query dates around the system-local day, not the display-local day.
        XCTAssertEqual(requests[0].dateFrom, "2026-11-04")
        XCTAssertEqual(requests[0].dateTo, "2026-11-06")
        XCTAssertEqual(model.displayTimeZone.identifier, "America/Los_Angeles")
        XCTAssertEqual(try store.notes().map(\.plaudID), [included.id])
        XCTAssertEqual(try store.notes().first?.date, included.start)
    }

    func testTimezoneOptionsContainAllSystemIdentifiersAndCurrentUTCOffsets() throws {
        let options = MeetTimeZoneOption.options(at: calendarDate("2026-11-04T12:00:00Z"))
        XCTAssertEqual(options.first?.title, "Same as this Mac")
        XCTAssertEqual(Set(options.dropFirst().map(\.id)), Set(TimeZone.knownTimeZoneIdentifiers))
        XCTAssertEqual(options.first { $0.id == "Asia/Kathmandu" }?.title, "Kathmandu (UTC+05:45)")
        XCTAssertEqual(options.first { $0.id == "America/Los_Angeles" }?.title, "Los Angeles (UTC−08:00)")
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        settings.refreshTimeZoneOptions(at: calendarDate("2026-07-04T12:00:00Z"))
        XCTAssertEqual(settings.timeZoneOptions.first { $0.id == "America/Los_Angeles" }?.title, "Los Angeles (UTC−07:00)")
        settings.refreshTimeZoneOptions(at: calendarDate("2026-11-04T12:00:00Z"))
        XCTAssertEqual(settings.timeZoneOptions.first { $0.id == "America/Los_Angeles" }?.title, "Los Angeles (UTC−08:00)")
    }

    func testSummaryUsesSelectedTimezoneForYearAndSharedHourFormat() throws {
        let now = calendarDate("2027-01-01T02:00:00Z")
        let settings = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = try model(now)
        model.configureTimeSettings(settings)
        let summary = NoteSummary(id: UUID(), body: "Summary", writtenAt: "2026-12-31T23:59:00Z")
        XCTAssertEqual(model.summarySignature(summary), "Written by your agent via MCP · Dec 31, 2026, 23:59")
        settings.timeZoneIdentifier = "America/Los_Angeles"
        settings.timeFormat = .twelveHour
        XCTAssertEqual(model.summarySignature(summary), "Written by your agent via MCP · Dec 31, 3:59 PM")
    }

    func testSectionModelsFormatTimesInSelectedFormat() {
        let date = calendarDate("2025-11-20T14:32:00Z")
        let editedComment = PromiseComment(
            promiseID: UUID(), author: .owner, body: "Updated",
            createdAt: "2025-11-20T09:05:00Z", updatedAt: "2025-11-20T14:32:00Z"
        )
        let people = PeoplePreview.model()
        let companies = CompaniesPreview.model()
        let spaces = SpacesPreview.model()
        let promises = PromisesPreview.model()
        let cases: [(name: String, apply: (MeetTimeFormat) -> Void, read: () -> String, twentyFour: String, twelve: String)] = [
            ("PeopleModel.time", { people.timeFormat = $0 }, { people.time(date) }, "14:32", "2:32 PM"),
            ("CompaniesModel.time", { companies.timeFormat = $0 }, { companies.time(date) }, "14:32", "2:32 PM"),
            ("SpacesModel.time", { spaces.timeFormat = $0 }, { spaces.time(date) }, "14:32", "2:32 PM"),
            ("SpacesModel.dateTime", { spaces.timeFormat = $0 }, { spaces.dateTime(date) }, "Thu, Nov 20 · 14:32", "Thu, Nov 20 · 2:32 PM"),
            ("PromisesModel.exactTime", { promises.timeFormat = $0 }, { promises.exactTime(date) }, "Nov 20, 2025 at 14:32", "Nov 20, 2025 at 2:32 PM"),
            ("PromisesModel.commentExactTime", { promises.timeFormat = $0 }, { promises.commentExactTime(editedComment) },
             "Nov 20, 2025 at 09:05 · edited Nov 20, 2025 at 14:32",
             "Nov 20, 2025 at 9:05 AM · edited Nov 20, 2025 at 2:32 PM"),
        ]
        for entry in cases {
            XCTAssertEqual(entry.read(), entry.twentyFour, "\(entry.name) default 24-hour")
            entry.apply(.twelveHour)
            XCTAssertEqual(entry.read(), entry.twelve, "\(entry.name) 12-hour")
            entry.apply(.twentyFourHour)
            XCTAssertEqual(entry.read(), entry.twentyFour, "\(entry.name) back to 24-hour")
        }
    }

    func testMeetViewPropagatesTimeFormatAndNotifiesObservation() throws {
        let now = calendarDate("2025-11-20T14:32:00Z")
        let general = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = try model(now)
        let people = PeoplePreview.model()
        let companies = CompaniesPreview.model(people: people)
        let spaces = SpacesPreview.model(people: people)
        let promises = PromisesPreview.model()
        let (window, _) = MeetUITestHelpers.mount(
            MeetView(model: model, general: general, people: people, promises: promises, companies: companies, spaces: spaces),
            width: 960, height: 640
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }

        let watchedPeopleTime = ObservedValues { people.time(now) }
        defer { watchedPeopleTime.cancel() }

        general.timeFormat = .twelveHour
        wait(for: [observedExpectation("all models switch to 12-hour") {
            people.timeFormat == .twelveHour
                && companies.timeFormat == .twelveHour
                && spaces.timeFormat == .twelveHour
                && promises.timeFormat == .twelveHour
        }], timeout: 5)
        XCTAssertEqual(people.time(now), "2:32 PM")
        XCTAssertEqual(companies.time(now), "2:32 PM")
        XCTAssertEqual(spaces.time(now), "2:32 PM")
        XCTAssertEqual(spaces.dateTime(now), "Thu, Nov 20 · 2:32 PM")
        XCTAssertEqual(promises.exactTime(now), "Nov 20, 2025 at 2:32 PM")

        general.timeFormat = .twentyFourHour
        wait(for: [observedExpectation("all models switch back to 24-hour") {
            people.timeFormat == .twentyFourHour
                && companies.timeFormat == .twentyFourHour
                && spaces.timeFormat == .twentyFourHour
                && promises.timeFormat == .twentyFourHour
        }], timeout: 5)
        XCTAssertEqual(watchedPeopleTime.values, ["2:32 PM", "14:32"])
    }

    func testSectionModelsFollowSelectedTimeZone() throws {
        let now = calendarDate("2025-11-20T23:30:00Z"), earlier = calendarDate("2025-11-20T14:00:00Z")
        let late = calendarDate("2025-11-20T15:30:00Z"), upcoming = calendarDate("2025-11-21T14:00:00Z")
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let person = Person(email: "nolan@quarry-lane.test", name: "Nolan Vance")
        let meetings = [
            PersonMeeting(id: UUID(), title: "Earlier", start: earlier, end: earlier.addingTimeInterval(1800), attendees: [person.email]),
            PersonMeeting(id: UUID(), title: "Late", start: late, end: late.addingTimeInterval(1800), attendees: [person.email]),
            PersonMeeting(id: UUID(), title: "Next", start: upcoming, end: upcoming.addingTimeInterval(1800), attendees: [person.email]),
        ]
        let people = PeopleModel(store: InMemoryPeopleStore(people: [person], meetings: meetings), timeZone: .gmt, now: { now })
        let company = CompanyRecord(id: UUID(), name: "Quarry Lane", description: "", auto: false, domains: ["quarry-lane.test"], createdAt: "", updatedAt: "")
        var directory = PeopleDirectory(); directory.companies[company.id] = company
        let summary = CompanySummary(company: company, own: false, people: [], meetingsCount: 2, lastMeetingAt: "2025-11-20T15:30:00Z")
        let companies = CompaniesModel(store: InMemoryCompaniesStore(directory: directory, summaries: [summary], pages: [company.id: meetings]),
                                       people: people, timeZone: .gmt, now: { now })
        let promises = PromisesPreview.model(now: now)
        let promiseMeeting = PromiseMeeting(id: UUID(), title: "Late", date: late)
        let editedComment = PromiseComment(promiseID: UUID(), author: .owner, body: "Updated",
                                           createdAt: "2025-11-20T15:30:00Z", updatedAt: "2025-11-20T16:00:00Z")
        let cases: [(name: String, apply: (TimeZone) -> Void, read: () -> String, gmt: String, tokyo: String)] = [
            ("PeopleModel.time", { people.timeZone = $0 }, { people.time(late) }, "15:30", "00:30"),
            ("PeopleModel.dayLabel", { people.timeZone = $0 }, { people.dayLabel(earlier) }, "Today", "Thu, Nov 20"),
            ("PeopleModel.shortDate", { people.timeZone = $0 }, { people.shortDate(earlier) }, "Today", "Yesterday"),
            ("PeopleModel.nextLabel", { people.timeZone = $0 }, { people.nextLabel(upcoming) }, "Tomorrow", "Today"),
            ("PeopleModel.relative", { people.timeZone = $0 }, { people.relative(earlier) }, "Today", "Yesterday"),
            ("PeopleModel.days", { people.timeZone = $0 }, { people.days(for: person.id).map { people.dayLabel($0.date) }.joined(separator: ",") },
             "Today", "Today,Thu, Nov 20"),
            ("CompaniesModel.time", { companies.timeZone = $0 }, { companies.time(late) }, "15:30", "00:30"),
            ("CompaniesModel.dayLabel", { companies.timeZone = $0 }, { companies.dayLabel(earlier) }, "Today", "Thu, Nov 20"),
            ("CompaniesModel.relative", { companies.timeZone = $0 }, { companies.relative(earlier) }, "Today", "Yesterday"),
            ("CompaniesModel.exactDate", { companies.timeZone = $0 }, { companies.exactDate(late) }, "Thu, Nov 20, 2025", "Fri, Nov 21, 2025"),
            ("CompaniesModel.days", { companies.timeZone = $0 }, { companies.days(for: company.id).map { companies.dayLabel($0.date) }.joined(separator: ",") },
             "Today", "Today,Thu, Nov 20"),
            ("PromisesModel.meetingDate", { promises.timeZone = $0 }, { promises.meetingDate(promiseMeeting) }, "Thu, Nov 20", "Fri, Nov 21"),
            ("PromisesModel.commentExactTime", { promises.timeZone = $0 }, { promises.commentExactTime(editedComment) },
             "Nov 20, 2025 at 15:30 · edited Nov 20, 2025 at 16:00",
             "Nov 21, 2025 at 00:30 · edited Nov 21, 2025 at 01:00"),
        ]
        for entry in cases {
            XCTAssertEqual(entry.read(), entry.gmt, "\(entry.name) GMT")
            entry.apply(tokyo); XCTAssertEqual(entry.read(), entry.tokyo, "\(entry.name) Tokyo")
            entry.apply(.gmt); XCTAssertEqual(entry.read(), entry.gmt, "\(entry.name) back to GMT")
        }
    }

    func testPromiseDueDateStaysStableAcrossTimeZonesAndDuePicker() throws {
        let now = calendarDate("2025-11-20T18:00:00Z")
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let dueToday = Promise(title: "Send draft", status: .todo, direction: .owe, personName: "Nolan", dueDate: "2025-11-20", createdAt: now)
        let dueLater = Promise(title: "Review notes", status: .todo, direction: .owe, personName: "Nolan", dueDate: "2025-11-23", createdAt: now)
        let store = InMemoryPromisesStore(promises: [dueToday, dueLater], now: { now })
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { now })
        for (zone, todayPreset, todayUrgency, laterUrgency) in [
            (TimeZone.gmt, "2025-11-20", PromiseDueUrgency.soon, PromiseDueUrgency.later),
            (tokyo, "2025-11-21", .overdue, .soon),
            (losAngeles, "2025-11-20", .soon, .later),
        ] {
            promises.timeZone = zone
            XCTAssertEqual(store.promise(id: dueToday.id)?.dueDate, "2025-11-20", zone.identifier)
            XCTAssertEqual(promises.dueChip(dueToday), "Nov 20", zone.identifier)
            XCTAssertEqual(promises.dueLong(dueToday), "Thu, Nov 20", zone.identifier)
            XCTAssertEqual(promises.urgency(dueToday), todayUrgency, zone.identifier)
            XCTAssertEqual(promises.urgency(dueLater), laterUrgency, zone.identifier)
            XCTAssertEqual(promises.dayString(try XCTUnwrap(promises.duePresets().first { $0.title == "Today" }?.date)), todayPreset, zone.identifier)
        }

        var baseCalendar = Calendar(identifier: .gregorian); baseCalendar.firstWeekday = 2
        for zone in [tokyo, losAngeles] {
            let promise = Promise(title: "Send draft", status: .todo, direction: .owe, personName: "Nolan", dueDate: "2025-11-20", createdAt: now)
            let pickerStore = InMemoryPromisesStore(promises: [promise], now: { now })
            let pickerModel = PromisesModel(store: pickerStore, timeZone: zone, now: { now })
            let (window, host) = MeetUITestHelpers.mount(
                PromiseDuePicker(promises: pickerModel, current: promise.dueDate.flatMap(pickerModel.day)) { pickerModel.setDue($0, for: promise.id) }
                    .environment(\.calendar, baseCalendar),
                width: 320, height: 520
            )
            defer { MeetUITestHelpers.tearDownWindow(window) }
            let picker = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSDatePicker.self, in: host), zone.identifier)
            let pickerCalendar = try XCTUnwrap(picker.calendar, zone.identifier)
            XCTAssertEqual(picker.timeZone, zone, zone.identifier)
            XCTAssertEqual(pickerCalendar.timeZone, zone, zone.identifier)
            XCTAssertEqual(pickerCalendar.firstWeekday, 2, zone.identifier)
            let shown = pickerCalendar.dateComponents([.year, .month, .day], from: picker.dateValue)
            XCTAssertEqual([shown.year, shown.month, shown.day], [2025, 11, 20], zone.identifier)
            picker.dateValue = try XCTUnwrap(pickerCalendar.date(from: DateComponents(timeZone: zone, year: 2025, month: 11, day: 25)))
            _ = picker.sendAction(picker.action, to: picker.target)
            wait(for: [observedExpectation("due picker saves chosen day") { pickerModel.store.promise(id: promise.id)?.dueDate == "2025-11-25" }], timeout: 5)
        }
    }

    func testMeetViewPropagatesTimeZoneAndNotifiesObservation() throws {
        let now = calendarDate("2025-11-20T23:30:00Z"), earlier = calendarDate("2025-11-20T14:00:00Z"), late = calendarDate("2025-11-20T15:30:00Z")
        let general = GeneralSettingsModel(defaults: defaults(), login: FakeLoginController())
        let model = try model(now)
        let person = Person(email: "nolan@quarry-lane.test", name: "Nolan Vance")
        let people = PeopleModel(store: InMemoryPeopleStore(people: [person], meetings: [
            PersonMeeting(id: UUID(), title: "Earlier", start: earlier, end: earlier.addingTimeInterval(1800), attendees: [person.email]),
            PersonMeeting(id: UUID(), title: "Late", start: late, end: late.addingTimeInterval(1800), attendees: [person.email]),
        ]), timeZone: .gmt, now: { now })
        let companies = CompaniesPreview.model(people: people)
        let promises = PromisesPreview.model(now: now)
        let (window, _) = MeetUITestHelpers.mount(
            MeetView(model: model, general: general, people: people, promises: promises, companies: companies),
            width: 960, height: 640
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }

        let watchedPeopleDays = ObservedValues { people.days(for: person.id).count }
        let watchedCompanyTime = ObservedValues { companies.time(late) }
        let watchedPromiseTime = ObservedValues { promises.exactTime(late) }
        let watchedSpaceTime = ObservedValues { model.spaces.time(late) }
        defer { watchedPeopleDays.cancel(); watchedCompanyTime.cancel(); watchedPromiseTime.cancel(); watchedSpaceTime.cancel() }

        general.timeZoneIdentifier = "Asia/Tokyo"
        wait(for: [observedExpectation("all models switch to Tokyo") {
            people.timeZone.identifier == "Asia/Tokyo" && companies.timeZone.identifier == "Asia/Tokyo"
                && promises.timeZone.identifier == "Asia/Tokyo" && model.spaces.timeZone.identifier == "Asia/Tokyo"
        }], timeout: 5)
        XCTAssertEqual(watchedPeopleDays.values, [2])
        XCTAssertEqual(watchedCompanyTime.values, ["00:30"])
        XCTAssertEqual(watchedPromiseTime.values, ["Nov 21, 2025 at 00:30"])
        XCTAssertEqual(watchedSpaceTime.values, ["00:30"])

        general.timeZoneIdentifier = ""
        wait(for: [observedExpectation("all models return to Mac zone") {
            people.timeZone == .gmt && companies.timeZone == .gmt && promises.timeZone == .gmt && model.spaces.timeZone == .gmt
        }], timeout: 5)
        XCTAssertEqual(watchedPeopleDays.values, [2, 1])
        XCTAssertEqual(watchedCompanyTime.values, ["00:30", "15:30"])
        XCTAssertEqual(watchedPromiseTime.values, ["Nov 21, 2025 at 00:30", "Nov 20, 2025 at 15:30"])
        XCTAssertEqual(watchedSpaceTime.values, ["00:30", "15:30"])
    }

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "test-time-settings-" + UUID().uuidString)! }
    private func model(_ now: Date) throws -> MeetModel {
        MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
    }
}
