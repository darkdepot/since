import XCTest
import GRDB
@testable import MeetKit

/// People MCP tools: list_people and get_person read from the database even while the app is closed;
/// the socket connection is only needed for writes and deletes.
@MainActor final class AgentPeopleTests: XCTestCase {
    private let now = calendarDate("2026-11-10T12:00:00Z")

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase, events: [CalendarEvent] = []) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(events),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pp-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }
    private func seed(_ db: MeetDatabase, _ events: [CalendarEvent]) async throws {
        _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(
            .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: []))
    }
    nonisolated private func owner(_ db: MeetDatabase, _ email: String) throws {
        try db.writer.write { try $0.execute(sql: "INSERT INTO ownerEmails(email) VALUES (?)", arguments: [email]) }
    }
    private var brightmark: CalendarEvent {
        peopleEvent("brightmark", calendarDate("2026-11-05T10:00:00Z"), title: "Созвон: Brightmark <> SL", participants: [
            person("toby@silverline.test", "toby@silverline.test"), person("vs@trellis.example", "vs@trellis.example"),
            person("c_1@resource.calendar.google.com", "Room")])
    }

    func testToolsAreListedWithWriteAnnotations() {
        let tools = Dictionary(uniqueKeysWithValues: MeetMCPServer.tools.map { ($0["name"] as! String, $0) })
        for name in ["list_people", "get_person"] {
            XCTAssertEqual((tools[name]?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true, name)
        }
        for name in ["save_person", "delete_person"] {
            XCTAssertEqual((tools[name]?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, false, name)
            XCTAssertTrue(AgentChannel.isWrite(["operation": name]))
        }
        XCTAssertNotNil(((tools["list_meetings"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["person"])
        XCTAssertTrue(MeetMCPServer.instructions.contains("save_person"))
    }

    func testAgentTypeAppearsInPersonAndMeetingParticipants() async throws {
        let db = try MeetDatabase(url: nil)
        try await seed(db, [brightmark])
        let rig = try rig(db); defer { rig.stop() }

        let saved = try await call(rig, "save_person", ["email": "VS@trellis.example", "label": "partner", "role": "CEO",
                                                         "about": "Основатель Trellis, делает нам сайт", "name": "Victor"])
        XCTAssertEqual(saved["created"] as? Bool, false, "the calendar already created this person")
        XCTAssertEqual(saved["label"] as? String, "Partner", "labels are matched without case and returned by name")
        let id = try XCTUnwrap(saved["id"] as? String)
        XCTAssertEqual(id, MeetDatabase.personID(for: "vs@trellis.example").uuidString)

        let card = try await call(rig, "get_person", ["person": "vs@trellis.example"])
        XCTAssertEqual(card["label"] as? String, "Partner")
        XCTAssertEqual(card["meetingsCount"] as? Int, 1)
        XCTAssertEqual((card["meetings"] as? [[String: Any]])?.first?["title"] as? String, "Созвон: Brightmark <> SL")
        XCTAssertEqual((card["company"] as? [String: Any])?["name"] as? String, "trellis.example", "Meet linked the work domain; unnamed shows the domain")

        let meeting = try await call(rig, "get_meeting", ["meeting": "Созвон: Brightmark <> SL"])
        let participants = try XCTUnwrap(meeting["participants"] as? [[String: Any]])
        XCTAssertEqual(participants.map { $0["email"] as? String }, ["toby@silverline.test", "vs@trellis.example"], "The room is not a participant")
        let vs = try XCTUnwrap(participants.last)
        XCTAssertEqual(vs["label"] as? String, "Partner"); XCTAssertEqual(vs["role"] as? String, "CEO"); XCTAssertEqual(vs["name"] as? String, "Victor")
        XCTAssertNil(vs["company"], "a participant refers to its company by companyId only")
        XCTAssertEqual(Set(participants[0].keys), ["id", "email", "companyId"], "only filled fields")
        let companies = try XCTUnwrap(meeting["companies"] as? [[String: Any]])
        XCTAssertEqual(companies.map { $0["name"] as? String }, ["silverline.test", "trellis.example"], "each participant company once")
        XCTAssertEqual(vs["companyId"] as? String, companies[1]["id"] as? String)
        XCTAssertEqual(meeting["attendees"] as? [String], ["Room"], "attendees keep their own rules")

        let list = try await call(rig, "list_meetings", ["person": "vs@trellis.example"])
        let row = try XCTUnwrap((list["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual((row["participants"] as? [[String: Any]])?.last?["label"] as? String, "Partner")
        XCTAssertEqual((row["companies"] as? [[String: Any]])?.count, 2)
        let projected = try await call(rig, "list_meetings", ["person": "toby@silverline.test", "fields": ["id", "participants"]])
        XCTAssertEqual(Set(((projected["meetings"] as? [[String: Any]])?.first ?? [:]).keys), ["id", "participants"])
    }

    func testCreateByEmailThenInvitationLinksSamePerson() async throws {
        let db = try MeetDatabase(url: nil)
        let rig = try rig(db); defer { rig.stop() }
        let created = try await call(rig, "save_person", ["email": "new@client.test", "company": "Client Co"])
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual(created["email"] as? String, "new@client.test")
        let again = try await call(rig, "save_person", ["email": "NEW@client.test"])
        XCTAssertEqual(again["created"] as? Bool, false)
        XCTAssertEqual((again["company"] as? [String: Any])?["name"] as? String, "Client Co")
        try await seed(db, [peopleEvent("intro", now.addingTimeInterval(-3600), participants: [person("new@client.test", "Nina")])])
        let people = try await call(rig, "list_people", [:])
        let rows = try XCTUnwrap(people["people"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"] as? String, created["id"] as? String)
        XCTAssertEqual(rows[0]["meetingsCount"] as? Int, 1)
        XCTAssertEqual(rows[0]["name"] as? String, "Nina", "the calendar filled the empty name")
    }

    func testOwnerThenAgentLastWriteWins() async throws {
        let db = try MeetDatabase(url: nil)
        let id = try db.savePerson(email: "vs@trellis.example", PersonChanges(role: "CEO")).person.id
        let rig = try rig(db); defer { rig.stop() }
        try db.updatePerson(id, PersonChanges(role: "Founder"))
        let saved = try await call(rig, "save_person", ["id": id.uuidString, "role": "Head of Partnerships"])
        XCTAssertEqual(saved["role"] as? String, "Head of Partnerships")
        XCTAssertEqual(try db.person(id)?.role, "Head of Partnerships")
        try db.updatePerson(id, PersonChanges(role: "Founder"))
        let reread = try await call(rig, "get_person", ["person": id.uuidString])
        XCTAssertEqual(reread["role"] as? String, "Founder")
    }

    func testSavePersonValidationAndPhotoErrorRejectsWholeCall() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin@silverline.test")
        let id = try db.savePerson(email: "vs@trellis.example", PersonChanges(role: "CEO")).person.id
        let rig = try rig(db); defer { rig.stop() }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["email": "vs@trellis.example", "id": id.uuidString]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["role": "x"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["id": id.uuidString]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["id": id.uuidString, "role": NSNull()]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["id": id.uuidString, "type": "partner"]) }
        await assertCode("label_not_found") { try await self.call(rig, "save_person", ["id": id.uuidString, "label": "vendor"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["email": "not-an-email"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["email": "robin@silverline.test"]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_person", ["email": "c_1@resource.calendar.google.com"]) }
        await assertCode("person_not_found") { try await self.call(rig, "save_person", ["id": UUID().uuidString, "role": "x"]) }
        await assertCode("invalid_photo") { try await self.call(rig, "save_person", ["id": id.uuidString, "role": "Changed", "photo": "http://example.com/a.png"]) }
        await assertCode("invalid_photo") { try await self.call(rig, "save_person", ["id": id.uuidString, "role": "Changed", "photo": "/no/such/photo.png"]) }
        XCTAssertEqual(try db.person(id)?.role, "CEO", "a photo error rejects every field")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID()).png")
        try pngImage(width: 400, height: 400).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let withPhoto = try await call(rig, "save_person", ["id": id.uuidString, "photo": file.path, "about": "  Partner  "])
        XCTAssertEqual(withPhoto["hasPhoto"] as? Bool, true); XCTAssertEqual(withPhoto["about"] as? String, "Partner")
        XCTAssertEqual(pixelSize(try XCTUnwrap(db.personPhoto(id))).0, 256)
        let removed = try await call(rig, "save_person", ["id": id.uuidString, "photo": ""])
        XCTAssertNil(removed["hasPhoto"])
        XCTAssertNil(try db.personPhoto(id))
    }

    func testDeletePersonOnlyWithoutMeetings() async throws {
        let db = try MeetDatabase(url: nil)
        try await seed(db, [brightmark])
        let lonely = try db.savePerson(email: "lonely@x.io").person.id
        let rig = try rig(db); defer { rig.stop() }
        let vs = MeetDatabase.personID(for: "vs@trellis.example")
        await assertCode("has_meetings") { try await self.call(rig, "delete_person", ["id": vs.uuidString]) }
        XCTAssertNotNil(try db.person(vs))
        let deleted = try await call(rig, "delete_person", ["id": lonely.uuidString])
        XCTAssertEqual(deleted["deleted"] as? Bool, true)
        XCTAssertNil(try db.person(lonely))
        await assertCode("person_not_found") { try await self.call(rig, "delete_person", ["id": lonely.uuidString]) }
        await assertCode("person_not_found") { try await self.call(rig, "get_person", ["person": lonely.uuidString]) }
    }

    func testListPeopleQueryTypePagingAndAmbiguousNames() async throws {
        let db = try MeetDatabase(url: nil)
        for (email, name, type, company) in [("a@x.io", "Anna Porter", "client", "Acme"), ("b@x.io", "Boris", "", "Trellis"),
                                             ("c@y.io", "Anna Porter", "team", ""), ("d@z.io", "", "partner", "")] {
            try db.savePerson(email: email, PersonChanges(name: name, label: type.isEmpty ? nil : .named(type),
                                                          company: company.isEmpty ? nil : .named(company)))
        }
        let rig = try rig(db); defer { rig.stop() }
        var collected: [String] = []
        var cursor: String?
        repeat {
            var args: [String: Any] = ["limit": 1]; args["cursor"] = cursor
            let page = try await call(rig, "list_people", args)
            collected += (page["people"] as? [[String: Any]] ?? []).map { $0["email"] as! String }
            cursor = page["cursor"] as? String
            XCTAssertEqual(page["hasNextPage"] as? Bool, cursor != nil)
        } while cursor != nil
        XCTAssertEqual(collected.count, 4)
        XCTAssertEqual(collected.last, "d@z.io", "an unnamed person sorts by email")
        XCTAssertEqual(Set(collected.prefix(2)), ["a@x.io", "c@y.io"])
        let trellis = try await call(rig, "list_people", ["query": "trel"])
        XCTAssertEqual((trellis["people"] as? [[String: Any]])?.map { $0["email"] as? String }, ["b@x.io"])
        let typed = try await call(rig, "list_people", ["label": "CLIENT"])
        XCTAssertEqual((typed["people"] as? [[String: Any]])?.map { $0["email"] as? String }, ["a@x.io"])
        let byMail = try await call(rig, "list_people", ["query": "z.io"])
        XCTAssertEqual((byMail["people"] as? [[String: Any]])?.count, 1)
        do { _ = try await call(rig, "get_person", ["person": "anna porter"]); XCTFail("ambiguous") }
        catch {
            let failure = AgentChannel.failure(error)
            XCTAssertEqual(failure["code"] as? String, "ambiguous")
            XCTAssertEqual(Set((failure["candidates"] as? [[String: Any]])?.compactMap { $0["email"] as? String } ?? []), ["a@x.io", "c@y.io"])
        }
        let boris = try await call(rig, "get_person", ["person": "Boris"])
        XCTAssertEqual(boris["email"] as? String, "b@x.io")
    }

    /// Regression: the People screen showed no meetings for a person whose meetings predate the
    /// first launch, while list_people/get_person counted 2. Both now follow the app's settings.
    func testHelperCountsFollowTheAppsDisabledCalendarsAndFirstLaunch() async throws {
        let db = try MeetDatabase(url: nil)
        try await seed(db, [
            peopleEvent("early", now.addingTimeInterval(-20 * 86_400), title: "Before first launch", participants: [person("vs@trellis.example")]),
            peopleEvent("work", now.addingTimeInterval(-2 * 86_400), title: "Work sync", participants: [person("vs@trellis.example")]),
            peopleEvent("home", now.addingTimeInterval(-86_400), calendar: "b", title: "Home sync", participants: [person("vs@trellis.example")])])
        let suite = "people-feed-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["b"], forKey: "meetDisabledCalendarIDs")
        defaults.set(now.addingTimeInterval(-5 * 86_400), forKey: "meetFirstLaunch")
        XCTAssertEqual(PersonFeedSettings(defaults: defaults), PersonFeedSettings(disabledIDs: ["b"], firstLaunch: now.addingTimeInterval(-5 * 86_400)))
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, feed: { PersonFeedSettings(defaults: defaults) })
        let listed = try await Task.detached { try server.call("list_people", [:]) }.value
        XCTAssertEqual((listed["people"] as? [[String: Any]])?.first?["meetingsCount"] as? Int, 1)
        let card = try await Task.detached { try server.call("get_person", ["person": "vs@trellis.example"]) }.value
        XCTAssertEqual(card["meetingsCount"] as? Int, 1)
        XCTAssertEqual((card["meetings"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Work sync"])
        let meetings = try await Task.detached { try server.call("list_meetings", ["person": "vs@trellis.example"]) }.value
        XCTAssertEqual((meetings["meetings"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Work sync"])
        // The People screen counts the same.
        XCTAssertEqual(try db.people(now: now, disabledIDs: ["b"], firstLaunch: now.addingTimeInterval(-5 * 86_400), timeZone: .gmt).first?.meetingsCount, 1)
        XCTAssertEqual(MeetApplication.bundleIdentifier(forExecutable: URL(fileURLWithPath: "/nowhere/since-mcp")), nil)
    }

    func testListMeetingsPersonFilterBeforePagingWithCursor() async throws {
        let db = try MeetDatabase(url: nil)
        let events = (0..<5).map { index in
            peopleEvent("m\(index)", now.addingTimeInterval(-Double(index + 1) * 86_400), title: "Sync \(index)",
                        participants: index == 2 ? [person("other@x.io")] : [person("vs@trellis.example"), person("other@x.io")])
        }
        try await seed(db, events)
        // Calendar-only meetings appear in plain list_meetings only with text; the person filter lists them all.
        let rig = try rig(db); defer { rig.stop() }
        var titles: [String] = []
        var cursor: String?
        repeat {
            var args: [String: Any] = ["person": "vs@trellis.example", "limit": 2]; args["cursor"] = cursor
            let page = try await call(rig, "list_meetings", args)
            titles += (page["meetings"] as? [[String: Any]] ?? []).map { $0["title"] as! String }
            cursor = page["cursor"] as? String
        } while cursor != nil
        XCTAssertEqual(titles, ["Sync 0", "Sync 1", "Sync 3", "Sync 4"])
        let counted = try await call(rig, "get_person", ["person": "vs@trellis.example"])
        XCTAssertEqual(counted["meetingsCount"] as? Int, 4, "same unit as list_meetings(person)")
        let first = try await call(rig, "list_meetings", ["person": "vs@trellis.example", "limit": 2])
        await assertCode("invalid_request") {
            try await self.call(rig, "list_meetings", ["person": "other@x.io", "limit": 2, "cursor": first["cursor"] as! String])
        }
        let filtered = try await call(rig, "list_meetings", ["person": MeetDatabase.personID(for: "vs@trellis.example").uuidString, "query": "sync", "from": "2026-11-07"])
        XCTAssertEqual((filtered["meetings"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Sync 0", "Sync 1"])
        await assertCode("person_not_found") { try await self.call(rig, "list_meetings", ["person": "ghost@x.io"]) }
    }

    func testUpcomingRowsCarryLiveParticipantsAndPersonFilter() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin.second@gmail.com")
        try db.savePerson(email: "vs@trellis.example", PersonChanges(label: .named("partner")))
        let soon = peopleEvent("soon", now.addingTimeInterval(3600), title: "Partner call",
                               participants: [person("vs@trellis.example", "Victor"), person("fresh@new.io", "Fresh"), person("robin.second@gmail.com")])
        let other = peopleEvent("other", now.addingTimeInterval(7200), title: "Internal", participants: [person("toby@silverline.test")])
        let rig = try rig(db, events: [soon, other]); defer { rig.stop() }
        let all = try await call(rig, "list_meetings", ["when": "upcoming"])
        let rows = try XCTUnwrap(all["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        let partners = try XCTUnwrap(rows.first { $0["title"] as? String == "Partner call" }?["participants"] as? [[String: Any]])
        XCTAssertEqual(partners.map { $0["email"] as? String }, ["fresh@new.io", "vs@trellis.example"], "the owner's second address is not a participant")
        XCTAssertEqual(partners[0]["name"] as? String, "Fresh"); XCTAssertNil(partners[0]["id"], "no person yet: email and name only")
        XCTAssertEqual(partners[1]["label"] as? String, "Partner"); XCTAssertEqual(partners[1]["name"] as? String, "Victor")
        XCTAssertNil(partners[0]["companyId"], "reads never create a company for an email without a card")
        XCTAssertNotNil(partners[1]["companyId"])
        let filtered = try await call(rig, "list_meetings", ["when": "upcoming", "person": "vs@trellis.example"])
        XCTAssertEqual((filtered["meetings"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Partner call"])
    }
}

extension AgentPeopleTests {
    func testNameOnlySpeakerEditConfirmsTheWriteThroughMCP() async throws {
        let db = try MeetDatabase(url: nil)
        let speaker = try db.createSpeaker(named: "Aster Vale")
        let rig = try rig(db)
        defer { rig.stop() }
        let id = speaker.id.uuidString
        let edited = try await call(rig, "save_person", ["id": id, "role": "Pilot"])
        XCTAssertEqual(edited["id"] as? String, id)
        XCTAssertEqual(edited["created"] as? Bool, false)
        XCTAssertNil(edited["email"])
        XCTAssertEqual(edited["role"] as? String, "Pilot")
        XCTAssertEqual(try db.person(speaker.id)?.role, "Pilot")
        await assertCode("invalid_request") {
            try await self.call(rig, "save_person", ["email": speaker.email, "role": "Navigator"])
        }
        XCTAssertEqual(try db.person(speaker.id)?.role, "Pilot")
    }

    func testNameOnlySpeakerIsVisibleWithoutAddressOrAutomaticCompanyEvenInPromises() async throws {
        let db = try MeetDatabase(url: nil)
        let speaker = try db.createSpeaker(named: "Aster Vale")
        XCTAssertNil(speaker.companyID)
        XCTAssertEqual(try db.people().map(\.person), [speaker])
        XCTAssertNil(CompanyDomain.work(email: speaker.email))
        XCTAssertThrowsError(try db.updatePerson(speaker.id, PersonChanges(name: " ")))
        let rig = try rig(db)
        defer { rig.stop() }
        let id = speaker.id.uuidString
        let card = try await call(rig, "get_person", ["person": id])
        XCTAssertEqual(card["name"] as? String, "Aster Vale")
        XCTAssertNil(card["email"])
        let list = try await call(rig, "list_people", ["query": "Aster"])
        let row = try XCTUnwrap((list["people"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["id"] as? String, id)
        XCTAssertNil(row["email"])
        let hidden = try await call(rig, "list_people", ["query": "voice.invalid"])
        XCTAssertEqual((hidden["people"] as? [[String: Any]])?.count, 0)
        let promise = try await call(rig, "save_promise", ["title": "Send the map", "direction": "owed", "person": id])
        let party = try XCTUnwrap(promise["person"] as? [String: Any])
        XCTAssertEqual(party["id"] as? String, id)
        XCTAssertNil(party["email"])
        try db.deletePerson(speaker.id)
        let preserved = try XCTUnwrap(db.promises().first?.promise)
        XCTAssertNil(preserved.personID)
        XCTAssertEqual(preserved.personName, "Aster Vale")
    }
}
