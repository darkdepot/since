import XCTest
import GRDB
@testable import SinceKit

/// Heavy observations declare their tables (so GRDB fetches after a commit on a
/// reader, not inside the write), the Promises store reads history per promise, the
/// Inbox sorts once per change, and a space page reads only its own rows.
private final class RegionBox: @unchecked Sendable { var region: DatabaseRegion? }

@MainActor final class ObservationCostTests: XCTestCase {
    private let now = calendarDate("2026-11-22T09:00:00Z")

    private func waitUntil(_ description: String, _ condition: @escaping @MainActor () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let ready = observedExpectation(description, until: condition)
        await fulfillment(of: [ready], timeout: 30)
        XCTAssertTrue(condition(), "Timed out waiting for \(description)", file: file, line: line)
    }

    private func meeting(_ id: UUID, _ title: String, at start: Date) -> CalendarMeeting {
        CalendarMeeting(id: id, calendarItemExternalID: id.uuidString, occurrenceStart: "", calendarID: "cal", calendarTitle: "Work", title: title,
                    start: AppDatabase.timestamp(start), end: AppDatabase.timestamp(start.addingTimeInterval(600)), attendees: [])
    }

    /// Every table a fetch can read has at least one row, so no branch skips a query.
    private struct Seed { let space: UUID; let company: UUID; let person: UUID; let meeting: UUID; let note: UUID; let promise: UUID }
    private func seed(_ db: AppDatabase) throws -> Seed {
        let ids = Seed(space: UUID(), company: UUID(), person: UUID(), meeting: UUID(), note: UUID(), promise: UUID())
        let stamp = "2026-11-01T10:00:00.000Z", end = "2026-11-01T10:45:00.000Z"
        try db.writer.write { d in
            try d.execute(sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, 'Acme', '', 1, ?, ?)",
                          arguments: [ids.company.uuidString, stamp, stamp])
            try d.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('acme.example', ?)", arguments: [ids.company.uuidString])
            try d.execute(sql: "INSERT INTO companyLogos(companyID, image, updatedAt) VALUES (?, x'00', ?)", arguments: [ids.company.uuidString, stamp])
            try d.execute(sql: "INSERT INTO ownerEmails(email) VALUES ('me@own.example')")
            try d.execute(sql: "INSERT INTO labels(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, 'Observed label', 'star', 'blue', 9, ?, ?)",
                          arguments: [UUID().uuidString, stamp, stamp])
            try d.execute(sql: "INSERT INTO people(id, email, name, createdAt, updatedAt, companyID) VALUES (?, 'ann@acme.example', 'Ann', ?, ?, ?)",
                          arguments: [ids.person.uuidString, stamp, stamp, ids.company.uuidString])
            try d.execute(sql: "INSERT INTO personPhotos(personID, image, updatedAt) VALUES (?, x'00', ?)", arguments: [ids.person.uuidString, stamp])
            try d.execute(sql: "INSERT INTO spaces(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, 'Sales', 'folder', 'blue', 1, ?, ?)",
                          arguments: [ids.space.uuidString, stamp, stamp])
            try d.execute(sql: "INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position) VALUES (?, ?, 'https://a.example', 'a.example', '', 0)",
                          arguments: [UUID().uuidString, ids.space.uuidString])
            try d.execute(sql: "INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees) VALUES (?, 'x@example', ?, 'cal', 'Work', 'Pipeline', ?, ?, '[]')",
                          arguments: [ids.meeting.uuidString, stamp, stamp, end])
            try d.execute(sql: "INSERT INTO meetingPeople(meetingID, personID) VALUES (?, ?)", arguments: [ids.meeting.uuidString, ids.person.uuidString])
            try d.execute(sql: "INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256) VALUES (?, 'p-1', 'Pipeline call', ?, 600, 'ready', '', 'h')",
                          arguments: [ids.note.uuidString, stamp])
            try d.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'auto')", arguments: [ids.note.uuidString, ids.meeting.uuidString])
            try d.execute(sql: "INSERT INTO noteTitles(id, title) VALUES (?, 'Pipeline review')", arguments: [ids.note.uuidString])
            try d.execute(sql: "INSERT INTO noteProfiles(id, tileColor) VALUES (?, 'blue')", arguments: [ids.note.uuidString])
            try d.execute(sql: "INSERT INTO deletedPlaudIDs(id, plaudID, deletedAt) VALUES ('gone', 'p-0', ?)", arguments: [stamp])
            try d.execute(sql: "INSERT INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES (?, ?, 'owner', ?)",
                          arguments: [ids.note.uuidString, ids.space.uuidString, stamp])
            try d.execute(sql: "INSERT INTO cardSpaceProposals(cardID, spaceID, createdAt) VALUES (?, ?, ?)", arguments: [UUID().uuidString, ids.space.uuidString, stamp])
            try d.execute(sql: "INSERT INTO calendarSpaces(calendarID, spaceID) VALUES ('cal', ?)", arguments: [ids.space.uuidString])
            try d.execute(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)", arguments: [ids.person.uuidString, ids.space.uuidString])
            try d.execute(sql: "INSERT INTO promises(id, title, description, status, direction, personID, personName, dueDate, cardID, createdAt, updatedAt) VALUES (?, 'Send deck', '', 'new', 'owe', ?, '', '', ?, ?, ?)",
                          arguments: [ids.promise.uuidString, ids.person.uuidString, ids.note.uuidString, stamp, stamp])
            try d.execute(sql: "INSERT INTO promiseLinks(id, promiseID, url, urlKey, createdAt) VALUES (?, ?, 'https://l.example', 'l.example', ?)",
                          arguments: [UUID().uuidString, ids.promise.uuidString, stamp])
            try d.execute(sql: "INSERT INTO promiseEvents(promiseID, kind, newValue, cardID, createdAt) VALUES (?, 'created', 'new', ?, ?)",
                          arguments: [ids.promise.uuidString, ids.note.uuidString, stamp])
        }
        return ids
    }

    /// The region GRDB records while running `fetch` must be inside the declared tables.
    private func assertCovered<T: Sendable>(_ region: ObservedRegion.Region, _ db: AppDatabase, _ name: String,
                                            file: StaticString = #filePath, line: UInt = #line,
                                            _ fetch: @escaping @Sendable (Database) throws -> T) throws {
        let box = RegionBox()
        let cancellable = ValueObservation.tracking(fetch).handleEvents(willTrackRegion: { box.region = $0 })
            .start(in: db.writer, scheduling: .immediate, onError: { XCTFail("\(name): \($0)", file: file, line: line) }, onChange: { _ in })
        cancellable.cancel()
        let recorded = try XCTUnwrap(box.region, name, file: file, line: line)
        let declared = try db.writer.read { d in try region.reduce(DatabaseRegion()) { $0.union(try $1.databaseRegion(d)) } }
        XCTAssertEqual(declared.union(recorded), declared, "\(name) reads outside its region: \(recorded)", file: file, line: line)
    }

    func testEveryHeavyObservationDeclaresWhatItReads() throws {
        let db = try AppDatabase(url: nil)
        let ids = try seed(db)
        let feed = PersonFeedSettings(disabledIDs: [], firstLaunch: nil)
        let now = self.now
        try assertCovered(ObservedRegion.cards, db, "meeting snapshot") { try AppDatabase.fetchMeetingSnapshot($0) }
        try assertCovered(ObservedRegion.promisesStore, db, "promises store") { try DatabasePromisesStore.fetch($0) }
        try assertCovered(ObservedRegion.inboxPromises, db, "inbox promises") { try AppDatabase.inboxPromiseItems(in: $0) }
        try assertCovered(ObservedRegion.spacePage, db, "space page") { try AppDatabase.spacePage(ids.space, in: $0, feed: feed, now: now, timeZone: .gmt) }
        try assertCovered(ObservedRegion.derivedPersonSpaces, db, "derived person spaces") { try AppDatabase.derivedPersonSpaces(in: $0) }
        try assertCovered(ObservedRegion.spaces, db, "space directory") { try SpaceDirectory.load(in: $0) }
        try assertCovered(ObservedRegion.directory, db, "people directory") { try PeopleDirectory.load(in: $0) }
        try assertCovered(ObservedRegion.companyCounts, db, "company summaries") { try AppDatabase.companySummaries(in: $0, now: now) }
        try assertCovered(ObservedRegion.companyCounts, db, "company page") { try AppDatabase.companyPage(ids.company, in: $0, now: now) }
        try assertCovered(ObservedRegion.peopleCounts, db, "people summaries") { try AppDatabase.peopleSummaries(in: $0, now: now) }
        try assertCovered(ObservedRegion.peopleCounts, db, "person meetings") { try AppDatabase.personCards(ids.person, in: $0, now: now) }
        try assertCovered(ObservedRegion.participants, db, "participants") { try AppDatabase.allCardParticipants(in: $0) }
        try assertCovered(ObservedRegion.people, db, "people") { try AppDatabase.allPeople(in: $0) }
        // The seed reaches the branches the check relies on.
        let page = try XCTUnwrap(try db.writer.read { try AppDatabase.spacePage(ids.space, in: $0, feed: feed, now: now, timeZone: .gmt) })
        XCTAssertEqual(page.cards.map(\.id), [ids.note]); XCTAssertEqual(page.promises.map(\.id), [ids.promise])
        XCTAssertEqual(page.people.map(\.meetingsCount), [1])
        XCTAssertEqual(try db.writer.read(AppDatabase.inboxPromiseItems).first?.meetingTitle, "Pipeline review")
    }

    /// A space page reads promises on its own cards only.
    func testPromiseQueryByCardsAndSpacePageKeepOtherSpacesOut() throws {
        let db = try AppDatabase(url: nil)
        let ids = try seed(db)
        let other = try db.createPromise(PromiseDraft(title: "Not here", direction: .owed, personName: "Bob")).promise
        let mine = try db.writer.read { try AppDatabase.promiseItems(PromiseQuery(cardIDs: [ids.note]), in: $0) }
        XCTAssertEqual(mine.map(\.id), [ids.promise])
        XCTAssertTrue(try db.writer.read { try AppDatabase.promiseItems(PromiseQuery(cardIDs: []), in: $0) }.isEmpty)
        let page = try XCTUnwrap(try db.writer.read {
            try AppDatabase.spacePage(ids.space, in: $0, feed: PersonFeedSettings(disabledIDs: [], firstLaunch: nil), now: self.now, timeZone: .gmt)
        })
        XCTAssertFalse(page.promises.contains { $0.id == other.id })
    }

    /// The store keeps rows, links and statuses; history is read for the promise
    /// that is open and read again after it changes; chips come from the window's cards.
    func testPromisesStoreReadsHistoryPerPromiseAndChipsFromTheWindowCards() async throws {
        let db = try AppDatabase(url: nil)
        let ids = try seed(db)
        var cardReads = 0
        let card = MeetingCard(recording: nil, meeting: meeting(ids.note, "From the window", at: now))
        let store = DatabasePromisesStore(database: db, card: { id in cardReads += 1; return id == ids.note ? card : nil }, now: { self.now })
        let model = PromisesModel(store: store, ownerName: "Owner", timeZone: .gmt, now: { self.now })
        await waitUntil("initial promise load") { model.store.promise(id: ids.promise) != nil }
        let promise = try XCTUnwrap(store.promise(id: ids.promise))
        XCTAssertEqual(model.meeting(promise)?.title, "From the window")
        XCTAssertGreaterThan(cardReads, 0)
        XCTAssertEqual(store.events(promiseID: ids.promise).map(\.kind), [.created])

        // The owner's status change shows at once and its history line follows.
        model.setStatus(.inProgress, for: ids.promise)
        XCTAssertNil(model.editError)
        XCTAssertEqual(store.promise(id: ids.promise)?.status, .inProgress)
        XCTAssertEqual(store.events(promiseID: ids.promise).count, 2)

        // An agent write elsewhere drops the cached history.
        _ = try db.setPromiseStatus(ids.promise, .todo, by: .agent("Dot"))
        await waitUntil("agent status update") { model.store.promise(id: ids.promise)?.status == .todo }
        XCTAssertEqual(store.events(promiseID: ids.promise).last?.agentName, "Dot")
    }

    /// Promise chips take cards from the feed's resolved cards: a meeting id finds the
    /// recording that shows it, as `MeetingCardResolver.resolve` does in the database.
    func testResolvedCardsFindAMeetingIdLikeTheResolver() throws {
        let db = try AppDatabase(url: nil)
        let ids = try seed(db)
        let resolved = ResolvedMeetings(snapshot: try db.meetingSnapshot())
        for id in [ids.note, ids.meeting] {
            let expected = try db.writer.read { try MeetingCardResolver.resolve(id, in: $0) }
            XCTAssertEqual((resolved.cardsByID[id] ?? resolved.cardsByMeeting[id])?.id, expected.id)
        }
        XCTAssertNil(resolved.cardsByID[ids.meeting], "the meeting's own card is the recording's")
    }

    /// On a database file the first value is fetched off the main thread; until it
    /// arrives the list is loading, not empty.
    func testFileDatabaseDeliversPromisesAfterInitAndListIsNotEmptyMeanwhile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("I313-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try AppDatabase(url: folder.appendingPathComponent("since.sqlite"))
        XCTAssertTrue(db.writer is DatabasePool)
        let promise = try db.createPromise(PromiseDraft(title: "Ship", direction: .owe, personName: "Ann")).promise
        let store = DatabasePromisesStore(database: db, now: { self.now })
        let model = PromisesModel(store: store, ownerName: "Owner", timeZone: .gmt, now: { self.now })
        XCTAssertFalse(store.isLoaded)
        XCTAssertFalse(model.isEmpty, "a loading list shows no empty state")
        await waitUntil("file database initial load") { (model.store as? DatabasePromisesStore)?.isLoaded == true }
        XCTAssertEqual(store.promise(id: promise.id)?.title, "Ship")
        XCTAssertFalse(model.isEmpty)

        // A status change returns without the store's fetch running inside the write.
        let observationDelivered = expectation(description: "off-main observation delivers status change")
        var deliveredOnce = false
        var deliveryError: String?
        let previousOnChange = store.onChange
        store.onChange = {
            previousOnChange?()
            if !deliveredOnce {
                deliveredOnce = true
                deliveryError = store.observationError
                observationDelivered.fulfill()
            }
        }
        defer { store.onChange = previousOnChange }
        model.setStatus(.done, for: promise.id)
        XCTAssertEqual(store.promise(id: promise.id)?.status, .done)
        XCTAssertFalse(deliveredOnce, "store fetch must not deliver synchronously inside the owner write")
        await fulfillment(of: [observationDelivered], timeout: 30)
        XCTAssertNil(deliveryError, "observation delivered an error instead of the updated snapshot")
        XCTAssertNil(store.observationError, "observation must stay healthy after status delivery")
        XCTAssertEqual(store.promise(id: promise.id)?.status, .done)
    }

    /// The Inbox filters and sorts once per change, not on every read.
    func testInboxItemsAreBuiltOncePerChange() throws {
        let cards = (0..<5).map { index in
            NoteFeedItem(recording: nil, meeting: meeting(UUID(), "Meeting \(index)", at: now.addingTimeInterval(Double(5 - index) * 3600)))
        }
        var feed = Array(cards.prefix(3))
        var feedReads = 0
        let spaces = SpacesModel(store: InMemorySpacesStore())
        spaces.useFeed { feedReads += 1; return feed }
        let reads = feedReads
        let first = spaces.inboxItems
        XCTAssertEqual(first.map(\.title), ["Meeting 0", "Meeting 1", "Meeting 2"], "newest first")
        for _ in 0..<10 { _ = spaces.inboxItems; _ = spaces.selectedInboxItem; _ = spaces.allInboxItems }
        XCTAssertEqual(feedReads, reads + 1, "one pass over the feed for eleven reads")

        spaces.inboxNewestFirst = false
        XCTAssertEqual(spaces.inboxItems.map(\.title), ["Meeting 2", "Meeting 1", "Meeting 0"])
        XCTAssertEqual(feedReads, reads + 1, "the order and filter reuse the sorted items")

        feed = cards
        spaces.refreshInboxCount()
        XCTAssertEqual(spaces.inboxItems.count, 5)
    }
}
