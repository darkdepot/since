import XCTest
import GRDB
@testable import MeetKit

/// Regression guard for the Meetings feed at 2,000 cards (Debug build). Before the
/// fix one resolve took seconds here (1.9 s at 500): every `date` read created an ISO8601DateFormatter.
/// Limits are generous (10x the measured cost) so a loaded machine stays green.
@MainActor final class FeedPerformanceTests: XCTestCase {
    static let recordings = 1_600, calendarOnly = 400

    /// Notes, linked and calendar-only meetings, people and links, as the app stores them.
    static func fixture() throws -> (MeetDatabase, now: Date) {
        let db = try MeetDatabase(url: nil)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-20T18:00:00Z"))
        try db.writer.write { db in
            for index in 0..<20 {
                try db.execute(sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')",
                               arguments: [MeetDatabase.noteID(for: "person-\(index)").uuidString, "p\(index)@x.io", "Person \(index)"])
            }
            for index in 0..<(recordings + calendarOnly) {
                let start = now.addingTimeInterval(-Double(index) * 5 * 3600)
                let meeting = MeetDatabase.noteID(for: "meeting-\(index)").uuidString
                try db.execute(sql: "INSERT INTO meetings(id, calendarItemExternalID, calendarID, calendarTitle, title, start, end, attendees) VALUES (?, ?, 'cal', 'Work', ?, ?, ?, ?)",
                               arguments: [meeting, "event-\(index)", "Meeting \(index)", MeetDatabase.timestamp(start),
                                           MeetDatabase.timestamp(start.addingTimeInterval(1800)), "[\"Person \(index % 20)\",\"Person \((index + 1) % 20)\"]"])
                for offset in 0..<2 {
                    try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID) VALUES (?, ?)",
                                   arguments: [meeting, MeetDatabase.noteID(for: "person-\((index + offset) % 20)").uuidString])
                }
                guard index < recordings else { continue }
                let note = MeetDatabase.noteID(for: "plaud-\(index)").uuidString
                try db.execute(sql: "INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript) VALUES (?, ?, ?, ?, 1800, 'ready', 'Text')",
                               arguments: [note, "plaud-\(index)", "Recording \(index)", MeetDatabase.timestamp(start.addingTimeInterval(60))])
                try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'auto')", arguments: [note, meeting])
            }
        }
        return (db, now)
    }

    func testFeedStaysFastAtTwoThousandCards() async throws {
        let (db, now) = try Self.fixture()
        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(MeetingCardResolver(snapshot: snapshot).cards.count, Self.recordings + Self.calendarOnly)
        // Background part of one database change: resolve, index and title the cards.
        let resolve = try best(of: 3) { _ = ResolvedMeetings(snapshot: snapshot) }
        XCTAssertLessThan(resolve, 400, "Resolving 2,000 cards took \(resolve) ms")

        // Main-actor part of one change and of the minute tick.
        let clock = FakeCalendarClock(now)
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-3 * 365 * 86_400)); preferences.automaticSync = false
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: preferences, timeZone: .gmt, now: { clock.now })
        let calendars = CalendarModel(source: FakeCalendarSource(events: []), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "feed-perf-" + UUID().uuidString)!), clock: clock)
        model.configureMeetings(calendars)
        for _ in 0..<2000 where model.feedItems.count < 2000 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.feedItems.count, Self.recordings + Self.calendarOnly)
        let tick = try best(of: 3) { model.refreshFeed(now: now, timeZone: .gmt) }
        XCTAssertLessThan(tick, 250, "refreshFeed on the main actor took \(tick) ms")

        // People counts and feed avatars follow every write too.
        let people = try best(of: 3) { _ = try db.writer.read { try MeetDatabase.peopleSummaries(in: $0, now: now, timeZone: .gmt) } }
        XCTAssertLessThan(people, 800, "People counts took \(people) ms")
        withExtendedLifetime(calendars) {}
    }

    /// Meeting counts resolve every card; they are observed only while the People list reads them.
    func testPeopleCountsAreObservedOnlyWhileTheListReadsThem() throws {
        let (db, now) = try Self.fixture()
        let model = PeopleModel(store: InMemoryPeopleStore(), timeZone: .gmt, now: { now }, followsDatabase: true)
        model.attachDatabase(db)
        let store = try XCTUnwrap(model.store as? DatabasePeopleStore)
        XCTAssertEqual(store.allPeople().count, 20, "Cards for avatars and pickers are always there")
        XCTAssertFalse(store.observesCounts, "Meetings open: no recount on each write")
        model.showList()
        XCTAssertEqual(model.rows.first?.meetingCount, 200, "The list reads counts synchronously on first use")
        XCTAssertTrue(store.observesCounts)
        model.leave()
        XCTAssertFalse(store.observesCounts, "Leaving People stops the counts observation")
    }

    /// `N7`: the counts are read once off the main thread after launch and kept between
    /// visits, so opening People shows them at once and never counts on the main thread.
    func testPeopleCountsArePrefetchedAndKeptBetweenVisits() async throws {
        let (db, now) = try Self.fixture()
        let model = PeopleModel(store: InMemoryPeopleStore(), timeZone: .gmt, now: { now }, followsDatabase: true)
        model.attachDatabase(db)
        let store = try XCTUnwrap(model.store as? DatabasePeopleStore)
        for _ in 0..<400 where store.knownCounts == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.knownCounts, 20, "counts arrive without a list read")
        XCTAssertFalse(store.observesCounts)
        model.showList()
        XCTAssertEqual(model.rows.first?.meetingCount, 200, "the list shows the prefetched counts at once")
        XCTAssertTrue(store.observesCounts)
        model.leave()
        XCTAssertFalse(store.observesCounts)
        XCTAssertEqual(store.knownCounts, 20, "kept for the next visit")
        model.showList()
        XCTAssertEqual(model.rows.first?.meetingCount, 200)
    }

    /// The minute tick with nothing new must not republish the feed (it re-renders every row).
    func testUnchangedFeedIsNotRepublishedOnTheClockTick() async throws {
        let (db, now) = try Self.fixture()
        let clock = FakeCalendarClock(now)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-3 * 365 * 86_400)),
                              timeZone: .gmt, now: { clock.now })
        let calendars = CalendarModel(source: FakeCalendarSource(events: []), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "feed-perf-" + UUID().uuidString)!), clock: clock)
        model.configureMeetings(calendars)
        for _ in 0..<2000 where model.feedItems.count < 2000 { try await Task.sleep(for: .milliseconds(5)) }
        // The feed list observes `feedState`; other views read `days` and `feedItems`.
        var publishes = 0
        let sink = model.feedState.objectWillChange.sink { _ in publishes += 1 }
        let days = ObservedValues { model.days }
        let feed = ObservedValues { model.feedItems }
        model.refreshFeed(now: now.addingTimeInterval(60), timeZone: .gmt)
        XCTAssertEqual(publishes, 0, "Same cards, same day")
        XCTAssertEqual(days.changeCount, 0, "Same cards, same day")
        XCTAssertEqual(feed.changeCount, 0, "Same cards: views reading the feed stay as they are")
        model.refreshFeed(now: now.addingTimeInterval(86_400), timeZone: .gmt)
        XCTAssertEqual(publishes, 1, "A new day relabels «Today»")
        XCTAssertEqual(feed.changeCount, 0, "Same cards on the new day")
        withExtendedLifetime(sink) {}
        withExtendedLifetime(calendars) {}
    }

    /// Coming up shows a stored meeting under its recording's title (first link), else its own custom title.
    func testCardTitlesForComingUpFollowTheFirstLinkedRecording() throws {
        let meeting = MeetMeeting(id: UUID(), calendarItemExternalID: "e", occurrenceStart: "", calendarID: "c", calendarTitle: "W",
                                  title: "Calendar", start: "2026-11-20T10:00:00.000Z", end: "2026-11-20T11:00:00.000Z", attendees: [])
        let other = MeetMeeting(id: UUID(), calendarItemExternalID: "f", occurrenceStart: "", calendarID: "c", calendarTitle: "W",
                                title: "Other", start: "2026-11-20T12:00:00.000Z", end: "2026-11-20T13:00:00.000Z", attendees: [])
        let first = MeetNoteSummary(id: UUID(), plaudID: "a", title: "Renamed", plaudTitle: "a", manualTitle: "Renamed", start: "2026-11-20T10:01:00.000Z",
                                    durationSeconds: 60, transcriptStatus: .ready)
        let second = MeetNoteSummary(id: UUID(), plaudID: "b", title: "Second", plaudTitle: "b", manualTitle: "Second", start: "2026-11-20T10:02:00.000Z",
                                     durationSeconds: 60, transcriptStatus: .ready)
        let snapshot = MeetingSnapshot(notes: [first, second], meetings: [meeting, other],
                                       links: [NoteMeeting(noteID: first.id, meetingID: meeting.id, link: .auto),
                                               NoteMeeting(noteID: second.id, meetingID: meeting.id, link: .manual)],
                                       titles: [other.id: "Custom", UUID(): ""])
        let resolved = ResolvedMeetings(snapshot: snapshot)
        XCTAssertEqual(resolved.titlesByMeeting, [meeting.id: "Renamed", other.id: "Custom"])
        XCTAssertEqual(resolved.cardsByID[first.id]?.meeting?.id, meeting.id)
        XCTAssertEqual(resolved.cards.map(\.id), MeetingCardResolver(snapshot: snapshot).cards.map(\.id))
    }

    /// The formatter-free path must return exactly what ISO8601DateFormatter returns.
    func testFastTimestampParsingMatchesTheFormatter() throws {
        var generator = SystemRandomNumberGenerator()
        var samples = ["2026-11-09T08:09:43.203Z", "2026-11-09T08:09:43Z", "2026-11-09T08:09:43", "2024-02-29T23:59:59.999Z",
                       "2000-01-01T00:00:00.000Z", "1970-01-01T00:00:00Z", "1969-12-31T23:59:59.001Z", "2100-12-31T12:00:00.500"]
        for _ in 0..<5_000 {
            let date = Date(timeIntervalSince1970: Double(Int64.random(in: -2_000_000_000...4_000_000_000, using: &generator)) + Double(Int.random(in: 0...999)) / 1000)
            samples.append(MeetDatabase.timestamp(date))
        }
        for text in samples {
            let fast = try XCTUnwrap(PlaudTime.fastUTC(text), text)
            XCTAssertEqual(fast, PlaudTime.formatterUTC(text), text)
        }
        for text in ["2026-02-30T00:00:00Z", "2026-13-01T00:00:00Z", "2026-11-09T24:00:00Z", "2026-11-09 08:09:43Z",
                     "2026-11-09T08:09:43.2Z", "2026-11-09T08:09:43+08:00", "not-a-date"] {
            XCTAssertNil(PlaudTime.fastUTC(text), text)
        }
        XCTAssertEqual(PlaudTime.parseUTC("2026-11-09T16:09:43+08:00"), PlaudTime.parseUTC("2026-11-09T08:09:43Z"))
    }

    private func best(of runs: Int, _ body: () throws -> Void) throws -> Double {
        var result = Double.infinity
        for _ in 0..<runs {
            let start = CFAbsoluteTimeGetCurrent(); try body()
            result = min(result, (CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        return result
    }
}
