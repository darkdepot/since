import XCTest
import GRDB
import ImageIO
import UniformTypeIdentifiers
import Combine
@testable import MeetKit

func person(_ email: String, _ name: String = "", declined: Bool = false, organizer: Bool = false) -> CalendarParticipant {
    CalendarParticipant(email: email, name: name, declined: declined, organizer: organizer)
}
func peopleEvent(_ id: String, _ start: Date, calendar: String = "a", title: String? = nil, participants: [CalendarParticipant],
                 owner: [String] = ["robin@silverline.test"], declined: Bool = false) -> CalendarEvent {
    CalendarEvent(calendarItemExternalID: id, calendarID: calendar, calendarTitle: "Work", title: title ?? id, start: start,
                  end: start.addingTimeInterval(1800), isDeclined: declined, attendees: participants.map(\.name),
                  participants: participants, ownerEmails: owner)
}
func pngImage(width: Int, height: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return output as Data
}
func pixelSize(_ data: Data) -> (Int, Int, String) {
    let source = CGImageSourceCreateWithData(data as CFData, nil)!
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    return (properties[kCGImagePropertyPixelWidth] as! Int, properties[kCGImagePropertyPixelHeight] as! Int, CGImageSourceGetType(source)! as String)
}

/// Meet People data layer: storage, calendar participants, reconcile, writes, photos.
@MainActor final class PeopleTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    func context() -> ReconcileContext {
        .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: [])
    }
    func reconcile(_ db: MeetDatabase, _ events: [CalendarEvent]) async throws {
        _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(context())
    }
    nonisolated func strings(_ db: MeetDatabase, _ sql: String) throws -> [String] {
        try db.writer.read { try String.fetchAll($0, sql: sql) }
    }
    func count(_ db: MeetDatabase, _ table: String) throws -> Int {
        try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)")! }
    }

    func testEmailNormalizationAndUUIDv5() throws {
        XCTAssertEqual(PersonEmail.normalize("  MAILTO:Vs@Trellis.EXAMPLE?subject=Hi "), "vs@trellis.example")
        XCTAssertEqual(PersonEmail.normalize("mailto:a%2Bb@x.io"), "a+b@x.io")
        XCTAssertTrue(PersonEmail.isValid("vs@trellis.example"))
        for bad in ["", "vs", "@x.io", "vs@", "vs@x", "v s@x.io", "a@b@c.io"] { XCTAssertFalse(PersonEmail.isValid(bad), bad) }
        XCTAssertFalse(PersonEmail.isPerson("c_188@resource.calendar.google.com"))
        XCTAssertFalse(PersonEmail.isPerson("team@group.calendar.google.com"))
        XCTAssertFalse(PersonEmail.isPerson("unknownorganizer@calendar.google.com"), "Google's placeholder organizer (seen on Meet Dev)")
        XCTAssertTrue(PersonEmail.isPerson("toby@silverline.test"))
        let id = MeetDatabase.personID(for: "Vs@Trellis.example")
        XCTAssertEqual(id, MeetDatabase.personID(for: "mailto:vs@trellis.example?x=1"))
        XCTAssertEqual(id, MeetDatabase.personID(for: "vs@trellis.example"))
        XCTAssertNotEqual(id, MeetDatabase.noteID(for: "vs@trellis.example"), "people use their own namespace")
        XCTAssertEqual(id.uuidString.dropFirst(14).first, "5", "UUID version 5")
        // Stable across releases: the id is derived, never stored elsewhere.
        XCTAssertEqual(id, MeetDatabase.uuidV5(namespace: MeetDatabase.personNamespace, name: "vs@trellis.example"))
        XCTAssertEqual(PersonEmail.calendarName("vs@trellis.example", email: "vs@trellis.example"), "")
        XCTAssertEqual(PersonEmail.calendarName("Someone <x@y.z>", email: "vs@trellis.example"), "")
        XCTAssertEqual(PersonEmail.calendarName("  Victor S. ", email: "vs@trellis.example"), "Victor S.")
        XCTAssertEqual(CalendarParticipant(email: "MAILTO:VS@trellis.example", name: "VS@TRELLIS.EXAMPLE").name, "")
    }

    func testMigrationCreatesPeopleTablesAndMeetingDeletionDropsLinks() throws {
        let db = try MeetDatabase(url: nil)
        XCTAssertTrue(MeetDatabase.migrator.migrations.contains("v11-people"))
        for table in ["people", "personPhotos", "meetingPeople", "ownerEmails"] {
            XCTAssertTrue(try db.writer.read { try $0.tableExists(table) }, table)
        }
        let meeting = MeetMeeting(event: peopleEvent("m", now.addingTimeInterval(-7200), participants: [person("vs@trellis.example")]))
        try db.writer.write { try MeetDatabase.store(meeting, in: $0, profileColor: .gray) }
        XCTAssertEqual(try count(db, "meetingPeople"), 1)
        try db.writer.write { try $0.execute(sql: "DELETE FROM meetings") }
        XCTAssertEqual(try count(db, "meetingPeople"), 0)
        XCTAssertEqual(try count(db, "people"), 1, "people outlive meetings")
    }

    func testReconcileCreatesPeopleNotOwnerRoomsOrGroupsAndSecondPassCreatesNothing() async throws {
        let db = try MeetDatabase(url: nil)
        let past = peopleEvent("brightmark", now.addingTimeInterval(-5 * 86_400), title: "Созвон: Brightmark <> SL", participants: [
            person("toby@silverline.test", "toby@silverline.test"), person("VS@trellis.example", "Victor", organizer: true),
            person("c_1@resource.calendar.google.com", "Room 5"), person("all@group.calendar.google.com", "All"),
            person("robin.second@gmail.com")
        ], owner: ["robin@silverline.test", "robin.second@gmail.com"])
        let future = peopleEvent("future", now.addingTimeInterval(3 * 86_400), participants: [person("new@client.test", "New Client")])
        let declinedByOwner = peopleEvent("skip", now.addingTimeInterval(-86_400), participants: [person("x@skip.com")], declined: true)
        let outside = peopleEvent("old", now.addingTimeInterval(-60 * 86_400), participants: [person("old@past.com")])
        try await reconcile(db, [past, future, declinedByOwner, outside])

        let emails = Set(try db.people(now: now).map(\.person.email))
        XCTAssertEqual(emails, ["toby@silverline.test", "vs@trellis.example", "new@client.test"])
        XCTAssertEqual(try db.person(email: "vs@trellis.example")?.name, "Victor")
        XCTAssertEqual(try db.person(email: "toby@silverline.test")?.name, "", "an address is not a name")
        XCTAssertEqual(Set(try strings(db, "SELECT email FROM ownerEmails")),
                       ["robin@silverline.test", "robin.second@gmail.com"])
        let card = try XCTUnwrap(db.meetingSnapshot().meetings.first { $0.title == "Созвон: Brightmark <> SL" })
        let participants = try db.meetingParticipants(forCard: card.id)
        XCTAssertEqual(participants.map(\.email), ["vs@trellis.example", "toby@silverline.test"], "organizer first; AE4: no room, group or owner")
        XCTAssertEqual(participants.first?.organizer, true)
        XCTAssertEqual(try db.people(now: now).first { $0.person.email == "new@client.test" }?.meetingsCount, 0, "future invite: person, no meeting")

        let before = try strings(db, "SELECT id || email || name || createdAt || updatedAt FROM people ORDER BY id")
        let links = try count(db, "meetingPeople")
        try await reconcile(db, [past, future, declinedByOwner, outside])
        XCTAssertEqual(try strings(db, "SELECT id || email || name || createdAt || updatedAt FROM people ORDER BY id"), before, "second pass creates and changes nothing")
        XCTAssertEqual(try count(db, "meetingPeople"), links)
    }

    func testCalendarNameFillsOnlyEmptyNameAndClearingRefills() async throws {
        let db = try MeetDatabase(url: nil)
        let event = peopleEvent("m", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example", "Will Calendar")])
        try await reconcile(db, [event])
        let id = MeetDatabase.personID(for: "vs@trellis.example")
        XCTAssertEqual(try db.person(id)?.name, "Will Calendar")
        try db.updatePerson(id, PersonChanges(name: "Wesley Stone"))
        try await reconcile(db, [event])
        XCTAssertEqual(try db.person(id)?.name, "Wesley Stone", "the calendar never overwrites an edit")
        try db.updatePerson(id, PersonChanges(name: ""))
        XCTAssertEqual(try db.person(id)?.name, "")
        XCTAssertEqual(try db.person(id)?.displayName, "vs@trellis.example")
        try await reconcile(db, [event])
        XCTAssertEqual(try db.person(id)?.name, "Will Calendar", "a cleared name is filled again by the calendar")
    }

    func testPersonBeforeMeetingGetsTheMeetingWithoutDuplicate() async throws {
        let db = try MeetDatabase(url: nil)
        let created = try db.savePerson(email: " VS@Trellis.example ", PersonChanges(name: "Victor", label: .named("Partner")))
        XCTAssertTrue(created.created)
        XCTAssertEqual(created.person.email, "vs@trellis.example")
        XCTAssertEqual(created.person.labelID, CompaniesPreview.partner)
        XCTAssertEqual(try db.people(now: now).first?.meetingsCount, 0)
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example", "V. S.")])])
        let all = try db.people(now: now)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].person.id, created.person.id)
        XCTAssertEqual(all[0].person.name, "Victor")
        XCTAssertEqual(all[0].meetingsCount, 1)
        XCTAssertEqual(all[0].lastMeetingAt, MeetDatabase.timestamp(now.addingTimeInterval(-86_400)))
        XCTAssertFalse(try db.savePerson(email: "vs@trellis.example").created)
    }

    func testLastWriteWinsPerFieldAndEmailNeverChanges() throws {
        let db = try MeetDatabase(url: nil)
        let id = try db.savePerson(email: "vs@trellis.example", PersonChanges(role: "CEO", company: .named("Trellis")), at: now).person.id
        let owner = try db.updatePerson(id, PersonChanges(role: "Founder"), at: now.addingTimeInterval(10))
        XCTAssertEqual(owner.role, "Founder")
        let agent = try db.savePerson(email: "vs@trellis.example", PersonChanges(role: "Head of Partnerships"), at: now.addingTimeInterval(20)).person
        XCTAssertEqual(agent.role, "Head of Partnerships")
        XCTAssertEqual(try db.company(XCTUnwrap(agent.companyID))?.name, "Trellis", "omitted fields stay")
        XCTAssertTrue(agent.companyManual)
        XCTAssertEqual(agent.email, "vs@trellis.example")
        XCTAssertEqual(agent.updatedAt, MeetDatabase.timestamp(now.addingTimeInterval(20)))
        let cleared = try db.updatePerson(id, PersonChanges(label: PersonLabelChange.none, company: PersonCompanyChange.none))
        XCTAssertNil(cleared.companyID); XCTAssertNil(cleared.labelID); XCTAssertTrue(cleared.companyManual, "a manual removal stays")
        XCTAssertThrowsError(try db.updatePerson(id, PersonChanges(label: .named("vendor")))) { XCTAssertEqual(($0 as? CompanyError)?.code, "label_not_found") }
        XCTAssertThrowsError(try db.updatePerson(id, PersonChanges(about: "two\nlines"))) { XCTAssertEqual(($0 as? PersonError)?.code, "invalid_request") }
        XCTAssertThrowsError(try db.updatePerson(UUID(), PersonChanges(role: "x"))) { XCTAssertEqual(($0 as? PersonError)?.code, "person_not_found") }
        XCTAssertEqual(try db.updatePerson(id, PersonChanges(label: .named("CLIENT"))).labelID, CompaniesPreview.client)
    }

    func testOwnerAddressesAreNeverPeopleAndEmptyOwnerRowsAreRemoved() async throws {
        let db = try MeetDatabase(url: nil)
        // The second owner address once arrived as an ordinary guest.
        let early = peopleEvent("early", now.addingTimeInterval(-3 * 86_400), participants: [person("robin.second@gmail.com"), person("vs@trellis.example")], owner: [])
        try await reconcile(db, [early])
        XCTAssertNotNil(try db.person(email: "robin.second@gmail.com"))
        let later = peopleEvent("later", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example")], owner: ["robin.second@gmail.com"])
        try await reconcile(db, [early, later])
        XCTAssertNil(try db.person(email: "robin.second@gmail.com"), "learned owner address: empty row and its links are removed")
        XCTAssertEqual(try count(db, "meetingPeople"), 2, "vs on both meetings; the owner is not linked again")
        XCTAssertThrowsError(try db.savePerson(email: "ROBIN.second@gmail.com")) { XCTAssertEqual(($0 as? PersonError)?.code, "invalid_request") }
        XCTAssertThrowsError(try db.savePerson(email: "c_1@resource.calendar.google.com")) { XCTAssertEqual(($0 as? PersonError)?.code, "invalid_request") }
    }

    /// Regression: after midnight the Nov 5 meeting left the read window and the
    /// next launch showed it without participants. Links of a past meeting survive
    /// leaving the window and events that arrive without a guest list.
    func testPastMeetingKeepsLinksOutsideTheWindowAndWithoutParticipants() async throws {
        let start = calendarDate("2026-11-05T09:00:00Z")
        let firstLaunch = calendarDate("2026-10-01T00:00:00Z")
        func run(_ db: MeetDatabase, _ events: [CalendarEvent], at date: Date, last: Date?) async throws {
            let context = ReconcileContext(now: date, timeZone: .gmt, firstLaunch: firstLaunch, lastReconcile: last, startup: true, disabledIDs: [])
            _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(context)
        }
        func event(_ participants: [CalendarParticipant], recurring: Bool) -> CalendarEvent {
            CalendarEvent(calendarItemExternalID: "fdb", occurrenceStart: recurring ? start : nil, calendarID: "a", calendarTitle: "Work",
                          title: "ФДБ", start: start, end: start.addingTimeInterval(1800), hasRecurrenceRules: recurring,
                          attendees: participants.map(\.name), participants: participants, ownerEmails: ["robin@silverline.test"])
        }
        let guests = [person("vs@trellis.example", "Victor", organizer: true), person("toby@silverline.test")]
        let evening = calendarDate("2026-11-20T20:00:00Z"), afterMidnight = calendarDate("2026-11-21T00:30:00Z")
        for recurring in [false, true] {
            let db = try MeetDatabase(url: nil)
            try await run(db, [event(guests, recurring: recurring)], at: evening, last: nil)
            let id = try XCTUnwrap(db.meetingSnapshot().meetings.first?.id)
            XCTAssertEqual(try db.meetingParticipants(forCard: id).map(\.email), ["vs@trellis.example", "toby@silverline.test"])
            // Next launch after midnight: Nov 5 is outside the read window (the source filters it out).
            try await run(db, [event(guests, recurring: recurring)], at: afterMidnight, last: evening)
            XCTAssertEqual(try db.meetingParticipants(forCard: id).count, 2, "recurring \(recurring): leaving the window keeps links")
            XCTAssertEqual(try db.people(now: afterMidnight).first { $0.person.email == "vs@trellis.example" }?.meetingsCount, 1)
            // Inside the window again, but EventKit returns the event without guests or with only the owner and a room.
            try await run(db, [event([], recurring: recurring)], at: evening, last: evening)
            XCTAssertEqual(try db.meetingParticipants(forCard: id).count, 2, "recurring \(recurring): no guest list keeps links")
            try await run(db, [event([person("c_1@resource.calendar.google.com", "Room"), person("robin@silverline.test")], recurring: recurring)],
                          at: evening, last: evening)
            XCTAssertEqual(try db.meetingParticipants(forCard: id).count, 2, "recurring \(recurring): owner and rooms are no guest list")
            // A real list still rebuilds: toby removed from the invite.
            try await run(db, [event([guests[0]], recurring: recurring)], at: evening, last: evening)
            XCTAssertEqual(try db.meetingParticipants(forCard: id).map(\.email), ["vs@trellis.example"])
        }
    }

    func testDeleteOnlyWithoutMeetingsAndDeclinedDoesNotCount() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example"), person("no@thanks.com", declined: true)])])
        let vs = MeetDatabase.personID(for: "vs@trellis.example"), declined = MeetDatabase.personID(for: "no@thanks.com")
        XCTAssertThrowsError(try db.deletePerson(vs)) { XCTAssertEqual(($0 as? PersonError)?.code, "has_meetings") }
        let summaries = Dictionary(uniqueKeysWithValues: try db.people(now: now).map { ($0.id, $0) })
        XCTAssertEqual(summaries[vs]?.meetingsCount, 1)
        XCTAssertEqual(summaries[declined]?.meetingsCount, 0, "a declined meeting is not the person's meeting")
        XCTAssertEqual(try db.personMeetings(declined, now: now), [])
        XCTAssertThrowsError(try db.deletePerson(declined)) { XCTAssertEqual(($0 as? PersonError)?.code, "has_meetings") }
        let lonely = try db.savePerson(email: "lonely@x.io", PersonChanges(photo: .set(try PersonPhoto.jpeg(pngImage(width: 10, height: 10))))).person
        XCTAssertTrue(lonely.hasPhoto)
        try db.deletePerson(lonely.id)
        XCTAssertNil(try db.person(lonely.id))
        XCTAssertEqual(try count(db, "personPhotos"), 0)
        XCTAssertThrowsError(try db.deletePerson(lonely.id)) { XCTAssertEqual(($0 as? PersonError)?.code, "person_not_found") }
    }

    func testCountingUnitIsTheFeedCardWithRecordingsAndDisabledCalendars() async throws {
        let db = try MeetDatabase(url: nil)
        let linked = peopleEvent("linked", now.addingTimeInterval(-2 * 86_400), participants: [person("vs@trellis.example")])
        let other = peopleEvent("other", now.addingTimeInterval(-86_400), calendar: "b", participants: [person("vs@trellis.example")])
        try await reconcile(db, [linked, other])
        let recording = try XCTUnwrap(db.save(recording: PlaudRecording(id: "rec", name: "Recording", start: linked.start.addingTimeInterval(60), duration: 600), transcript: "t"))
        try await db.link(noteID: recording.id, to: linked)
        let id = MeetDatabase.personID(for: "vs@trellis.example")
        let cards = try db.personMeetings(id, now: now)
        XCTAssertEqual(cards.map(\.id), [MeetMeeting(event: other).id, recording.id], "the recording card stands for its meeting")
        XCTAssertEqual(try db.meetingParticipants(forCard: recording.id).map(\.email), ["vs@trellis.example"])
        XCTAssertEqual(try db.personMeetings(id, now: now, disabledIDs: ["b"]).map(\.id), [recording.id])
        XCTAssertEqual(try db.people(now: now, disabledIDs: ["b"]).first?.meetingsCount, 1)
    }

    func testDeleteLocalDataKeepsPeople() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example")])])
        try await db.deleteLocalData()
        XCTAssertEqual(try count(db, "people"), 1)
        XCTAssertEqual(try count(db, "meetingPeople"), 0)
    }

    func testObservationFollowsWrites() async throws {
        let db = try MeetDatabase(url: nil)
        final class Box: @unchecked Sendable { var seen: [[PersonSummary]] = [] }
        let box = Box()
        let token = db.observePeople(now: { [now] in now }, onError: { XCTFail("\($0)") }) { box.seen.append($0) }
        try db.savePerson(email: "vs@trellis.example", PersonChanges(name: "Victor"))
        for _ in 0..<50 where box.seen.last?.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(box.seen.last?.first?.person.name, "Victor")
        token.cancel()
    }

    // MARK: Database store (screens over the data layer)

    func testDatabaseStoreReadsCountsLinksAndSeesOwnerAndAgentEdits() async throws {
        let db = try MeetDatabase(url: nil)
        let past = peopleEvent("brightmark", now.addingTimeInterval(-2 * 86_400), title: "Созвон: Brightmark <> SL",
                               participants: [person("vs@trellis.example", "Victor", organizer: true), person("toby@silverline.test", "Toby")])
        try await reconcile(db, [past])
        let store = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt), now: { [now] in now })
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        }
        let vs = try XCTUnwrap(store.person(email: "VS@trellis.example"))
        XCTAssertEqual(vs.displayName, "Victor")
        XCTAssertEqual(Set(store.allPeople().map(\.email)), ["vs@trellis.example", "toby@silverline.test"])
        // Counts and First/Last come from PersonMeetings.cards; Next from the live calendar.
        XCTAssertEqual(store.listStats(personID: vs.id, now: now).count, 1)
        let upcoming = peopleEvent("next", now.addingTimeInterval(3 * 86_400), participants: [person("vs@trellis.example")])
        store.updateUpcoming([upcoming])
        let model = PeopleModel(store: store, timeZone: .gmt, now: { [now] in now })
        // What a screen reads: the store (any change or edit), navigation and the revision.
        let subscription = ObservedValues { _ = model.store; _ = model.selectedPersonID; return model.revision }
        model.open(vs.id)
        let stats = model.stats(for: vs.id)
        XCTAssertEqual(stats.total, 1)
        XCTAssertEqual(stats.last, now.addingTimeInterval(-2 * 86_400))
        XCTAssertEqual(stats.next, now.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(model.days(for: vs.id).first?.meetings.first?.title, "Созвон: Brightmark <> SL")
        // The meeting page opens people through meetingPeople, organizer first; live events by email.
        let card = try XCTUnwrap(db.meetingSnapshot().meetings.first { $0.title == "Созвон: Brightmark <> SL" })
        try await wait { !store.participants(forCard: card.id).isEmpty }
        XCTAssertEqual(store.participants(forCard: card.id).map(\.email), ["vs@trellis.example", "toby@silverline.test"])
        XCTAssertEqual(store.participants(forCard: upcoming.meetingID).map(\.id), [vs.id])
        // Owner edit through the store and agent edit through the same write layer meet in observation.
        model.setRole("Partner manager", for: vs.id)
        XCTAssertEqual(try db.person(vs.id)?.role, "Partner manager")
        model.setLabel(CompaniesPreview.partner, for: vs.id)
        XCTAssertEqual(try db.person(vs.id)?.labelID, CompaniesPreview.partner)
        let trellis = try db.updatePerson(vs.id, PersonChanges(company: .named("Trellis"))).companyID
        try await wait { store.person(id: vs.id)?.companyID == trellis }
        XCTAssertEqual(store.person(id: vs.id)?.role, "Partner manager")
        XCTAssertEqual(store.person(id: vs.id)?.labelID, CompaniesPreview.partner)
        model.setRole("", for: vs.id)
        try await wait { store.person(id: vs.id)?.role == nil }
        XCTAssertNil(store.person(id: vs.id)?.role)
        // Photo through PersonPhoto: any image becomes the stored 256 px JPEG.
        model.setPhoto(pngImage(width: 600, height: 300), for: vs.id)
        try await wait { store.person(id: vs.id)?.photo != nil }
        XCTAssertEqual(pixelSize(try XCTUnwrap(store.person(id: vs.id)?.photo)).0, 256)
        model.setPhoto(Data([1, 2, 3]), for: vs.id)
        XCTAssertNotNil(model.editError, "not an image")
        model.setPhoto(nil, for: vs.id)
        try await wait { store.person(id: vs.id)?.photo == nil }
        XCTAssertNil(store.person(id: vs.id)?.photo)
        model.setRole("x", for: UUID())
        XCTAssertEqual(model.editError, PeopleStoreError.personNotFound.errorDescription)
        XCTAssertGreaterThan(subscription.changeCount, 3, "store changes reach the screens")
    }

    /// Regression: an agent deleted the open person (the window went back to the list), then
    /// re-created the same email; the old page opened again by itself over the list.
    func testDeletedOpenPersonLeavesThePageForGood() async throws {
        let db = try MeetDatabase(url: nil)
        let saved = try db.savePerson(email: "qa@example.com", PersonChanges(name: "QA")).person
        let store = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt), now: { [now] in now })
        let model = PeopleModel(store: store, timeZone: .gmt, now: { [now] in now })
        model.open(saved.id)
        XCTAssertEqual(model.selectedPerson?.id, saved.id)
        // Regression: an agent rename left the feed avatars on the old name until navigation;
        // the revision changes the participant link so the rows redraw.
        let revision = model.revision
        try db.updatePerson(saved.id, PersonChanges(name: "QA renamed"))
        for _ in 0..<100 where model.revision == revision { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(model.revision, revision)
        try db.deletePerson(saved.id)
        for _ in 0..<100 where model.selectedPersonID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.selectedPersonID)
        XCTAssertTrue(model.isActive, "The People list stays")
        _ = try db.savePerson(email: "qa@example.com", PersonChanges(name: "QA again"))
        for _ in 0..<100 where store.person(id: saved.id) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.selectedPersonID, "Re-creating the email does not reopen the page")
    }

    /// Regression: a 240-character name showed a Russian agent error on the English page.
    func testOwnerEditErrorsAreEnglishAndKeepTheValue() async throws {
        let db = try MeetDatabase(url: nil)
        let saved = try db.savePerson(email: "toby@silverline.test", PersonChanges(name: "Toby")).person
        let store = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt), now: { [now] in now })
        let model = PeopleModel(store: store, timeZone: .gmt, now: { [now] in now })
        model.setName(String(repeating: "Длинное имя ", count: 20), for: saved.id)
        XCTAssertEqual(model.editError, "Not saved: use one line of at most 200 characters.")
        XCTAssertEqual(try db.person(saved.id)?.name, "Toby")
        model.setAbout(String(repeating: "x", count: 501), for: saved.id)
        XCTAssertEqual(model.editError, "Not saved: use one line of at most 500 characters.")
        model.setPhoto(Data([1, 2, 3]), for: saved.id)
        XCTAssertEqual(model.editError, "This file can't be used as a photo. Choose a JPEG, PNG, HEIC, GIF or WebP image.")
        model.setName("Энтони 🙂", for: saved.id)
        XCTAssertNil(model.editError)
        XCTAssertEqual(try db.person(saved.id)?.name, "Энтони 🙂")
    }

    /// Regression: the calendar answered before the database store was attached and «Next» stayed empty.
    func testAppModelKeepsUpcomingEventsUntilTheDatabaseStoreAttaches() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("past", now.addingTimeInterval(-86_400), participants: [person("toby@silverline.test", "Toby")])])
        let model = PeopleModel.app()
        let next = peopleEvent("payments", Date().addingTimeInterval(2 * 86_400), participants: [person("toby@silverline.test")])
        model.syncUpcoming([next])
        model.syncContext(disabledIDs: [], firstLaunch: nil, timeZone: .gmt)
        model.attachDatabase(db)
        XCTAssertTrue(model.store is DatabasePeopleStore)
        let toby = try XCTUnwrap(model.store.person(email: "toby@silverline.test"))
        XCTAssertEqual(model.stats(for: toby.id).next, next.start)
        model.attachDatabase(db)
        XCTAssertEqual(model.stats(for: toby.id).next, next.start, "attaching twice keeps the same store")
    }

    /// Regression: attaching the database left `revision` at 0 because initial reads ran
    /// before `onChange` was wired, so `MeetParticipantLink` kept the initial empty store.
    func testAttachDatabaseAdvancesRevisionOnceAndExposesPeopleToParticipantLink() throws {
        let db = try MeetDatabase(url: nil)
        let toby = try db.savePerson(email: "toby@silverline.test", PersonChanges(name: "Toby")).person
        _ = try db.savePerson(email: "vs@trellis.example", PersonChanges(name: "Victor"))
        let model = PeopleModel.app()
        func link() -> MeetParticipantLink {
            MeetParticipantLink(participants: { model.participants(forCard: $0) }, directory: model.store, revision: model.revision) { _ in }
        }
        let initialRevision = model.revision
        let before = link()
        XCTAssertTrue(before.directory?.allPeople().isEmpty == true)
        let subscription = ObservedValues { model.revision }

        model.attachDatabase(db)

        XCTAssertEqual(model.revision, initialRevision + 1)
        XCTAssertEqual(subscription.changeCount, 1)
        XCTAssertEqual(Set(model.store.allPeople().map(\.email)), ["toby@silverline.test", "vs@trellis.example"])
        let after = link()
        XCTAssertNotEqual(before, after, "participant link changes so transcript screens switch off the empty store")
        XCTAssertEqual(Set(after.directory?.allPeople().map(\.email) ?? []), ["toby@silverline.test", "vs@trellis.example"])
        XCTAssertEqual(SpeakerMenu.choices(participants: [], people: after.directory?.allPeople() ?? [], query: "").map(\.displayName), ["Toby", "Victor"])
        XCTAssertEqual(after.directory?.person(id: toby.id)?.displayName, "Toby")

        model.attachDatabase(db)

        XCTAssertEqual(model.revision, initialRevision + 1, "attaching twice does not bump revision")
        XCTAssertEqual(subscription.changeCount, 1)
    }

    // MARK: Photos

    func testPhotoScalesToJPEG256AndRejectsNonImages() throws {
        let jpeg = try PersonPhoto.jpeg(pngImage(width: 1024, height: 512))
        let (w, h, type) = pixelSize(jpeg)
        XCTAssertEqual(max(w, h), 256); XCTAssertEqual(min(w, h), 128); XCTAssertEqual(type, UTType.jpeg.identifier)
        XCTAssertThrowsError(try PersonPhoto.jpeg(Data("<html>".utf8))) { XCTAssertEqual(($0 as? PersonError)?.code, "invalid_photo") }
    }

    func testPhotoSourcesFileAndHTTPSChecks() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID()).png")
        try pngImage(width: 300, height: 300).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let local = try await PersonPhoto.load(file.path)
        XCTAssertEqual(pixelSize(local).0, 256)
        await assertPhotoError { try await PersonPhoto.load("/no/such/file.png") }
        for bad in ["http://example.com/a.png", "https://localhost/a.png", "https://10.0.0.1/a.png", "https://user:pw@example.com/a.png",
                    "https://example.com:8443/a.png", "relative/path.png", "ftp://example.com/a.png"] {
            await assertPhotoError(bad) { try await PersonPhoto.load(bad, transport: PhotoTransport { _ in XCTFail("no request"); return .init(status: 500) }) }
        }
        let image = pngImage(width: 64, height: 64)
        let ok = PhotoTransport { url in
            if url.path == "/redirect" { return FaviconResponse(status: 302, location: "https://cdn.example.org/p.png", remoteAddresses: ["93.184.216.34"]) }
            return FaviconResponse(status: 200, data: image, remoteAddresses: ["93.184.216.34"])
        }
        let web = try await PersonPhoto.load("https://example.com/redirect", transport: ok)
        XCTAssertEqual(pixelSize(web).0, 64)
        let privateAddress = PhotoTransport { _ in FaviconResponse(status: 200, data: image, remoteAddresses: ["192.168.1.5"]) }
        await assertPhotoError { try await PersonPhoto.load("https://example.com/p.png", transport: privateAddress) }
        let redirectHome = PhotoTransport { _ in FaviconResponse(status: 302, location: "http://example.com/p.png", remoteAddresses: ["93.184.216.34"]) }
        await assertPhotoError { try await PersonPhoto.load("https://example.com/p.png", transport: redirectHome) }
        let missing = PhotoTransport { _ in FaviconResponse(status: 404, remoteAddresses: ["93.184.216.34"]) }
        await assertPhotoError { try await PersonPhoto.load("https://example.com/p.png", transport: missing) }
        var buffer = FaviconBuffer(body: .photo)
        XCTAssertThrowsError(try buffer.append(Data(count: PersonPhoto.urlLimit + 1)))
    }
    private func assertPhotoError(_ label: String = "", file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Data) async {
        do { _ = try await body(); XCTFail("expected invalid_photo \(label)", file: file, line: line) }
        catch { XCTAssertEqual((error as? PersonError)?.code, "invalid_photo", "\(label): \(error)", file: file, line: line) }
    }
}

struct PhotoTransport: FaviconTransport {
    let respond: @Sendable (URL) throws -> FaviconResponse
    init(_ respond: @escaping @Sendable (URL) throws -> FaviconResponse) { self.respond = respond }
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse { try respond(url) }
}
