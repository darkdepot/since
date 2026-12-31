import XCTest
import GRDB
@testable import MeetKit

/// Meet Companies data layer and MCP.
@MainActor final class CompaniesTests: XCTestCase {
    private let now = calendarDate("2026-11-21T12:00:00Z")
    private func context() -> ReconcileContext {
        .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86_400), lastReconcile: nil, startup: false, disabledIDs: [])
    }
    private func reconcile(_ db: MeetDatabase, _ events: [CalendarEvent]) async throws {
        _ = try await MeetingReconciler(source: MeetingTestSource(events), database: db).reconcile(context())
    }
    nonisolated private func owner(_ db: MeetDatabase, _ email: String) throws {
        try db.writer.write { try $0.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES (?)", arguments: [email]) }
    }
    private func company(_ db: MeetDatabase, of email: String) throws -> CompanyRecord? {
        try db.person(email: email)?.companyID.flatMap { try db.company($0) }
    }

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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("co-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }

    // MARK: Migration

    func testMigrationMovesCompanyTextAndTypesWithoutLosingText() throws {
        let queue = try DatabaseQueue()
        try MeetDatabase.migrator.migrate(queue, upTo: "v13-lookup-indexes")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO ownerEmails(email) VALUES ('robin@silverline.test')")
            var rows: [(String, String, String)] = (0..<22).map { ("p\($0)@silverline.test", "team", "Silverline Studio") }
            rows += [("blank@silverline.test", "", ""), ("odd@silverline.test", "client", "Other Co"),
                     ("will@gmail.com", "partner", "Trellis"), ("mitch@gmail.com", "personal", ""), ("vs@trellis.example", "", ""),
                     ("x@silverline.test", "", "silverline studio")]
            for (email, type, company) in rows {
                try db.execute(sql: "INSERT INTO people(id, email, type, company, createdAt, updatedAt) VALUES (?, ?, ?, ?, '', '')",
                               arguments: [MeetDatabase.personID(for: email).uuidString, email, type, company])
            }
        }
        try MeetDatabase.migrator.migrate(queue)
        let db = try MeetDatabase(url: nil)
        _ = db
        try queue.read { db in
            let columns = try db.columns(in: "people").map(\.name)
            XCTAssertFalse(columns.contains("type")); XCTAssertFalse(columns.contains("company"))
            XCTAssertEqual(try MeetDatabase.allLabels(in: db).map(\.name), ["Team", "Client", "Partner", "Friend"])
            let companies = try MeetDatabase.allCompanies(in: db)
            let silverline = try XCTUnwrap(companies.first { $0.domains == ["silverline.test"] })
            XCTAssertEqual(silverline.name, "Silverline Studio", "the most frequent text names the domain company")
            let people = try MeetDatabase.allPeople(in: db)
            func record(_ email: String) -> PersonRecord { people.first { $0.email == email }! }
            XCTAssertEqual(record("p3@silverline.test").companyID, silverline.id); XCTAssertFalse(record("p3@silverline.test").companyManual)
            XCTAssertEqual(record("blank@silverline.test").companyID, silverline.id, "empty text follows the domain")
            XCTAssertEqual(record("x@silverline.test").companyID, silverline.id, "the same name without case is no mismatch")
            let other = try XCTUnwrap(companies.first { $0.name == "Other Co" })
            XCTAssertEqual(record("odd@silverline.test").companyID, other.id); XCTAssertTrue(record("odd@silverline.test").companyManual)
            XCTAssertEqual(other.domains, [], "a company by name has no domains")
            let trellisByName = try XCTUnwrap(companies.first { $0.name == "Trellis" })
            XCTAssertEqual(record("will@gmail.com").companyID, trellisByName.id, "a personal address keeps its text as a company")
            XCTAssertNil(record("mitch@gmail.com").companyID)
            XCTAssertEqual(try XCTUnwrap(companies.first { $0.domains == ["trellis.example"] }).name, "", "an unnamed domain company")
            XCTAssertFalse(companies.contains { $0.domains.contains("gmail.com") }, "AE1: personal mail makes no company")
            let team = MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "team")
            XCTAssertEqual(record("p1@silverline.test").labelID, team)
            XCTAssertEqual(record("mitch@gmail.com").labelID, MeetDatabase.uuidV5(namespace: MeetDatabase.labelNamespace, name: "personal"))
            XCTAssertNil(record("vs@trellis.example").labelID)
        }
        XCTAssertTrue(MeetDatabase.migrator.migrations.contains("v15-company-logos"))
    }

    func testPersonalDomainListHasTheRequiredMailboxes() {
        for domain in ["yandex.ru", "ya.ru", "mail.ru", "bk.ru", "list.ru", "inbox.ru", "rambler.ru", "gmail.com", "icloud.com", "outlook.com"] {
            XCTAssertTrue(CompanyDomain.isPersonal(domain), domain)
        }
        XCTAssertFalse(CompanyDomain.isPersonal("silverline.test"))
        XCTAssertGreaterThan(CompanyDomain.personal.count, 30_000)
        XCTAssertEqual(CompanyDomain.work(email: "VS@Trellis.example"), "trellis.example")
        XCTAssertEqual(CompanyDomain.work(email: "a@eu.acme.com"), "eu.acme.com", "subdomains are not folded")
        XCTAssertNil(CompanyDomain.work(email: "x@gmail.com"))
        XCTAssertNil(CompanyDomain.work(email: "c_1@resource.calendar.google.com"))
        XCTAssertEqual(CompanyDomain.normalize("https://www.Acme.com/about"), "acme.com")
        XCTAssertEqual(CompanyDomain.normalize("@trellis.test"), "trellis.test")
        XCTAssertNil(CompanyDomain.normalize("not a domain"))
        XCTAssertNil(CompanyDomain.normalize("acme"))
    }

    // MARK: Automatic linking

    func testWorkDomainCreatesAndJoinsCompanyPersonalMailDoesNot() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-3600), participants: [
            person("a@silverline.test", "Ana"), person("e@silverline.test", "Ellen"), person("vs@trellis.example"), person("will@gmail.com", "Victor")])])
        let silverline = try XCTUnwrap(company(db, of: "a@silverline.test"))
        XCTAssertEqual(try company(db, of: "e@silverline.test")?.id, silverline.id, "one company per domain")
        XCTAssertEqual(silverline.name, ""); XCTAssertTrue(silverline.auto)
        XCTAssertEqual(try company(db, of: "vs@trellis.example")?.domains, ["trellis.example"])
        XCTAssertNil(try db.person(email: "will@gmail.com")?.companyID, "AE1: personal mail stays without a company")
        let summaries = try db.companySummaries(now: now)
        XCTAssertTrue(try XCTUnwrap(summaries.first { $0.id == silverline.id }).own, "the owner's domain is the own company")
        XCTAssertFalse(try XCTUnwrap(summaries.first { $0.company.domains == ["trellis.example"] }).own)
        // A person created by an agent joins too.
        let created = try db.savePerson(email: "nina@trellis.example").person
        XCTAssertEqual(created.companyID, try company(db, of: "vs@trellis.example")?.id)
    }

    func testManualChoiceAndRemovalSurviveReconcile() async throws {
        let db = try MeetDatabase(url: nil)
        let events = [peopleEvent("m", now.addingTimeInterval(-3600), participants: [person("vs@trellis.example"), person("will@gmail.com")])]
        try await reconcile(db, events)
        let trellis = try XCTUnwrap(company(db, of: "vs@trellis.example"))
        let vlad = try XCTUnwrap(db.person(email: "will@gmail.com"))
        try db.updatePerson(vlad.id, PersonChanges(company: .id(trellis.id)))
        let vs = try XCTUnwrap(db.person(email: "vs@trellis.example"))
        try db.updatePerson(vs.id, PersonChanges(company: PersonCompanyChange.none))
        try await reconcile(db, events)
        XCTAssertEqual(try db.person(vlad.id)?.companyID, trellis.id, "AE1: the owner's choice stays after the calendar")
        XCTAssertNil(try db.person(vs.id)?.companyID, "AE2: a manual removal stays")
        XCTAssertTrue(try XCTUnwrap(db.person(vs.id)).companyManual)
        XCTAssertNotNil(try db.company(trellis.id), "the company keeps its manually linked person")
    }

    func testRemovingADomainKeepsPeopleAndNamesakesAreAmbiguous() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-3600), participants: [person("vs@trellis.example")])])
        let trellis = try XCTUnwrap(company(db, of: "vs@trellis.example"))
        try db.updateCompany(trellis.id, CompanyChanges(name: "Trellis", removeDomains: ["trellis.example"]))
        XCTAssertEqual(try company(db, of: "vs@trellis.example")?.id, trellis.id, "removing a domain does not unlink people")
        XCTAssertFalse(try XCTUnwrap(db.company(trellis.id)).auto)
        // Names are unique for new writes; a namesake from older data is still ambiguous.
        XCTAssertThrowsError(try db.createCompany(name: "trellis")) { XCTAssertEqual(($0 as? CompanyError)?.code, "company_name_taken") }
        try insertNamesake(db, "trellis")
        let nina = try db.savePerson(email: "nina@trellis.example").person
        XCTAssertNotEqual(nina.companyID, trellis.id, "the domain no longer belongs to Trellis: a new automatic company")
        XCTAssertThrowsError(try db.updatePerson(nina.id, PersonChanges(company: .named("TRELLIS")))) {
            guard case .ambiguous(let candidates)? = $0 as? CompanyError else { return XCTFail("\($0)") }
            XCTAssertEqual(candidates.count, 2)
        }
        XCTAssertThrowsError(try db.createCompany(name: "Again", domains: ["trellis.example"])) {
            XCTAssertEqual(($0 as? CompanyError)?.code, "domain_taken")
        }
        XCTAssertThrowsError(try db.createCompany(name: "Mail", domains: ["gmail.com"])) { XCTAssertEqual(($0 as? CompanyError)?.code, "invalid_request") }
    }

    func testOwnersSecondAddressAsGuestLeavesNoCompany() async throws {
        let db = try MeetDatabase(url: nil)
        let early = peopleEvent("early", now.addingTimeInterval(-3 * 86_400), participants: [person("robin@second.dev"), person("vs@trellis.example")], owner: [])
        try await reconcile(db, [early])
        XCTAssertNotNil(try company(db, of: "robin@second.dev"), "a guest with a work domain first gets a company")
        let later = peopleEvent("later", now.addingTimeInterval(-86_400), participants: [person("vs@trellis.example")],
                                owner: ["robin@silverline.test", "robin@second.dev"])
        try await reconcile(db, [early, later])
        XCTAssertNil(try db.person(email: "robin@second.dev"), "an owner card with only an automatic company is removed")
        XCTAssertFalse(try db.companies().contains { $0.domains.contains("second.dev") }, "its automatic company goes too")
    }

    func testMeetingCountsEachMeetingOnceAndMergeMovesEverything() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin@silverline.test")
        try await reconcile(db, [
            peopleEvent("internal", now.addingTimeInterval(-7200), participants: [person("a@silverline.test"), person("b@silverline.test"), person("c@silverline.test")]),
            peopleEvent("ext", now.addingTimeInterval(-3600), participants: [person("a@silverline.test"), person("vs@trellis.example")]),
            peopleEvent("io", now.addingTimeInterval(-1800), participants: [person("kim@trellis.test")])
        ])
        let summaries = try db.companySummaries(now: now)
        let silverline = try XCTUnwrap(summaries.first { $0.company.domains == ["silverline.test"] })
        XCTAssertEqual(silverline.meetingsCount, 2, "three people at one meeting count once")
        XCTAssertEqual(silverline.people.reduce(0) { $0 + $1.meetingsCount }, 4)
        XCTAssertEqual(silverline.people.first?.person.email, "a@silverline.test", "most meetings first")
        let com = try XCTUnwrap(company(db, of: "vs@trellis.example")), io = try XCTUnwrap(company(db, of: "kim@trellis.test"))
        try db.updateCompany(io.id, CompanyChanges(description: "Ad network"))
        let merged = try db.mergeCompanies(into: com.id, from: io.id)
        XCTAssertEqual(merged.domains, ["trellis.example", "trellis.test"])
        XCTAssertEqual(merged.description, "Ad network", "empty fields come from the merged company")
        XCTAssertNil(try db.company(io.id))
        XCTAssertEqual(try company(db, of: "kim@trellis.test")?.id, com.id)
        XCTAssertEqual(try db.savePerson(email: "new@trellis.test").person.companyID, com.id, "AE3: a new trellis.test person joins")
        XCTAssertThrowsError(try db.deleteCompany(com.id)) { XCTAssertEqual(($0 as? CompanyError)?.code, "has_people") }
        let empty = try db.createCompany(name: "Empty Co")
        try db.deleteCompany(empty.id)
        XCTAssertNil(try db.company(empty.id))
    }

    func testLabelsDeleteClearsPeopleAndNamesAreUnique() throws {
        let db = try MeetDatabase(url: nil)
        let label = try db.createLabel(name: "Investor", icon: "star", color: "yellow")
        XCTAssertThrowsError(try db.createLabel(name: "investor")) { XCTAssertEqual(($0 as? CompanyError)?.code, "label_taken") }
        XCTAssertThrowsError(try db.createLabel(name: "Bad", icon: "no-such-icon")) { XCTAssertEqual(($0 as? CompanyError)?.code, "invalid_request") }
        let id = try db.savePerson(email: "vc@fund.com", PersonChanges(label: .named("INVESTOR"))).person.id
        XCTAssertEqual(try db.person(id)?.labelID, label.id)
        let renamed = try db.updateLabel(label.id, name: "Investors", color: "#e78f41")
        XCTAssertEqual(renamed.color, "#e78f41"); XCTAssertEqual(renamed.position, 4)
        try db.deleteLabel(label.id)
        XCTAssertNil(try db.person(id)?.labelID, "a deleted label leaves its people")
        XCTAssertEqual(try db.labels().map(\.name), ["Team", "Client", "Partner", "Friend"])
    }

    // MARK: App store (DatabaseCompaniesStore)

    func testDatabaseStoreCountsOnlyWhileListedAndFollowsAgentWrites() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin@silverline.test")
        try await reconcile(db, [peopleEvent("m", now.addingTimeInterval(-3600), participants: [person("a@silverline.test", "Ana"), person("vs@trellis.example", "Victor")])])
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        }
        let people = PeopleModel(store: DatabasePeopleStore(database: db, now: { self.now }), timeZone: .gmt, now: { self.now })
        let store = DatabaseCompaniesStore(database: db, now: { self.now })
        let companies = CompaniesModel(store: store, people: people, timeZone: .gmt, now: { self.now })
        XCTAssertEqual(companies.directory.companies.count, 2, "the directory is read at once")
        XCTAssertFalse(store.observesSummaries)
        companies.showList()
        XCTAssertTrue(companies.rows.isEmpty); XCTAssertFalse(companies.rowsLoaded, "counting runs off the main thread")
        try await wait { companies.rowsLoaded }
        XCTAssertEqual(companies.rows.map(\.company.displayName).sorted(), ["silverline.test", "trellis.example"])
        XCTAssertTrue(store.observesSummaries)
        let trellis = try XCTUnwrap(companies.rows.first { $0.company.displayName == "trellis.example" }?.id)
        companies.open(trellis)
        try await wait { companies.isLoaded(trellis) }
        XCTAssertEqual(companies.peopleRows(trellis).map(\.person.displayName), ["Victor"])
        XCTAssertEqual(companies.days(for: trellis).count, 1)
        try db.updateCompany(trellis, CompanyChanges(name: "Trellis"))
        try await wait { companies.company(trellis)?.name == "Trellis" }
        companies.setDomain("trellis.test", for: trellis)
        XCTAssertNil(companies.editError)
        try await wait { companies.company(trellis)?.domains == ["trellis.test"] }
        XCTAssertEqual(companies.company(trellis)?.domains, ["trellis.test"], "the directory observation delivers the write")
        // The person page picker writes through the People layer: a new company by name, manual.
        let ana = try XCTUnwrap(db.person(email: "a@silverline.test"))
        companies.setCompany(.create("Side Project"), for: ana.id)
        let side = try XCTUnwrap(db.person(ana.id)?.companyID)
        XCTAssertEqual(try db.company(side)?.name, "Side Project")
        XCTAssertTrue(try XCTUnwrap(db.person(ana.id)).companyManual)
        companies.leave()
        XCTAssertFalse(store.observesSummaries, "leaving the section stops counting")
    }

    // MARK: MCP

    func testMeetingAnswerCarriesEachCompanyOnce() async throws {
        let db = try MeetDatabase(url: nil)
        try await reconcile(db, [peopleEvent("daily", now.addingTimeInterval(-3600), title: "Утренняя планёрка", participants: [
            person("natalie@silverline.test", "Натали"), person("ellen@silverline.test", "Эллен"), person("emma@silverline.test", "Эмма")])])
        let silverline = try XCTUnwrap(company(db, of: "ellen@silverline.test"))
        try db.updateCompany(silverline.id, CompanyChanges(name: "Silverline Studio", description: "Наша студия: дизайн и разработка"))
        let rig = try rig(db); defer { rig.stop() }
        let meeting = try await call(rig, "get_meeting", ["meeting": "Утренняя планёрка"])
        let companies = try XCTUnwrap(meeting["companies"] as? [[String: Any]])
        XCTAssertEqual(companies.count, 1)
        XCTAssertEqual(companies[0]["name"] as? String, "Silverline Studio")
        XCTAssertEqual(companies[0]["description"] as? String, "Наша студия: дизайн и разработка")
        XCTAssertEqual(companies[0]["domains"] as? [String], ["silverline.test"])
        XCTAssertEqual(companies[0]["own"] as? Bool, true)
        let participants = try XCTUnwrap(meeting["participants"] as? [[String: Any]])
        XCTAssertEqual(participants.count, 3)
        XCTAssertTrue(participants.allSatisfy { $0["companyId"] as? String == silverline.id.uuidString && $0["company"] == nil && $0["description"] == nil })
        let projected = try await call(rig, "get_meeting", ["meeting": "Утренняя планёрка", "fields": ["id", "companies"]])
        XCTAssertEqual(Set(projected.keys), ["id", "companies"])
    }

    func testCompanyToolsReadWriteMergeDeleteAndLabels() async throws {
        let db = try MeetDatabase(url: nil)
        try owner(db, "robin@silverline.test")
        try await reconcile(db, [
            peopleEvent("brightmark", now.addingTimeInterval(-7200), title: "Созвон: Brightmark <> SL", participants: [person("toby@silverline.test", "Toby"), person("vs@trellis.example")]),
            peopleEvent("io", now.addingTimeInterval(-3600), participants: [person("kim@trellis.test", "Kim")])
        ])
        let rig = try rig(db); defer { rig.stop() }
        let tools = Set(MeetMCPServer.tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(tools.isSuperset(of: ["list_companies", "get_company", "save_company", "merge_companies", "delete_company", "list_labels"]))
        for name in ["save_company", "merge_companies", "delete_company"] { XCTAssertTrue(AgentChannel.isWrite(["operation": name]), name) }

        let list = try await call(rig, "list_companies")
        let rows = try XCTUnwrap(list["companies"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["silverline.test", "trellis.example", "trellis.test"], "unnamed companies show their domain")
        XCTAssertEqual(rows[0]["own"] as? Bool, true); XCTAssertEqual(rows[1]["meetingsCount"] as? Int, 1); XCTAssertEqual(rows[1]["peopleCount"] as? Int, 1)
        let trellis = try XCTUnwrap(rows[1]["id"] as? String)

        let saved = try await call(rig, "save_company", ["id": trellis, "name": "Trellis", "description": "Ad network partner"])
        XCTAssertEqual(saved["name"] as? String, "Trellis"); XCTAssertEqual(saved["created"] as? Bool, false)
        await assertCode("domain_taken") { try await self.call(rig, "save_company", ["id": trellis, "addDomains": ["trellis.test"]]) }
        let merged = try await call(rig, "merge_companies", ["into": "trellis.example", "from": "trellis.test"])
        XCTAssertEqual(merged["domains"] as? [String], ["trellis.example", "trellis.test"])
        let card = try await call(rig, "get_company", ["company": "trellis"])
        XCTAssertEqual((card["people"] as? [[String: Any]])?.compactMap { $0["email"] as? String }.sorted(), ["kim@trellis.test", "vs@trellis.example"])
        XCTAssertEqual((card["meetings"] as? [[String: Any]])?.count, 2)

        // A person by company name: existing name links, a new name creates; namesakes are ambiguous.
        let vladCard = try await call(rig, "save_person", ["email": "will@gmail.com", "company": "trellis", "label": "Partner"])
        XCTAssertEqual((vladCard["company"] as? [String: Any])?["id"] as? String, trellis)
        let byDomain = try await call(rig, "save_person", ["email": "max@gmail.com", "company": "silverline.test"])
        XCTAssertEqual((byDomain["company"] as? [String: Any])?["name"] as? String, "silverline.test", "a domain finds its unnamed company")
        let created = try await call(rig, "save_company", ["name": "Bayside Ventures", "domains": ["bayside.test"]])
        XCTAssertEqual(created["created"] as? Bool, true)
        await assertCode("company_name_taken") { try await self.call(rig, "save_company", ["name": "Trellis"]) }
        try insertNamesake(rig.db, "Trellis")
        await assertCode("ambiguous") { try await self.call(rig, "save_person", ["email": "z@gmail.com", "company": "Trellis"]) }
        await assertCode("ambiguous") { try await self.call(rig, "get_company", ["company": "Trellis"]) }
        await assertCode("has_people") { try await self.call(rig, "delete_company", ["id": trellis]) }
        let deleted = try await call(rig, "delete_company", ["id": try XCTUnwrap(created["id"] as? String)])
        XCTAssertEqual(deleted["deleted"] as? Bool, true)
        await assertCode("invalid_request") { try await self.call(rig, "save_company", ["name": "x", "domains": ["gmail.com"]]) }
        await assertCode("invalid_request") { try await self.call(rig, "save_company", [:]) }

        let labels = try await call(rig, "list_labels")
        let partner = try XCTUnwrap((labels["labels"] as? [[String: Any]])?.first { $0["name"] as? String == "Partner" })
        XCTAssertEqual(partner["peopleCount"] as? Int, 1); XCTAssertEqual(partner["icon"] as? String, "handshake")
        await assertCode("label_not_found") { try await self.call(rig, "save_person", ["email": "y@gmail.com", "label": "Investor"]) }
        await assertCode("invalid_request") { try await self.call(rig, "list_people", ["type": "client"]) }
        let partners = try await call(rig, "list_people", ["label": "partner"])
        XCTAssertEqual((partners["people"] as? [[String: Any]])?.map { $0["email"] as? String }, ["will@gmail.com"])
        let byCompany = try await call(rig, "list_people", ["query": "trellis"])
        XCTAssertEqual((byCompany["people"] as? [[String: Any]])?.count, 3, "query matches the linked company name")
    }
    /// A namesake as older data may hold one: written directly, past the uniqueness check.
    nonisolated private func insertNamesake(_ db: MeetDatabase, _ name: String) throws {
        try db.writer.write { try $0.execute(sql: "INSERT INTO companies(id, name, auto, createdAt, updatedAt) VALUES (?, ?, 0, '2026-11-01T00:00:00.000Z', '2026-11-01T00:00:00.000Z')",
                                             arguments: [UUID().uuidString, name]) }
    }
}
