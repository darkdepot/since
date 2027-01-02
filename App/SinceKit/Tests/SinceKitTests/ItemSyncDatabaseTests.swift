import Foundation
import GRDB
import os
import XCTest
@testable import SinceKit

/// End-to-end two-database sync tests for people, companies, labels, spaces, and owner emails
/// (`syncItems` + `ItemSyncStore`), using strictly fictional fixtures.
final class ItemSyncDatabaseTests: XCTestCase {

    // MARK: - In-Memory Server Relay Harness

    private final class MemoryItemServer {
        var records: [ItemSyncKey: ItemRecord] = [:]
        var uploadCount = 0

        /// Pushes all pending uploads from `store`. Rejects stale revisions (forcing a fetch + merge),
        /// matching CloudKit optimistic concurrency.
        @discardableResult
        func push(from store: ItemSyncStore, loseResponse: Bool = false) throws -> Int {
            var pushed = 0
            for outgoing in try store.preparePendingUploads() {
                let key = ItemSyncKey(kind: outgoing.kind, id: outgoing.id)
                let currentRev = records[key]?.version?.revision ?? 0
                let nextRev = outgoing.version?.revision ?? 0
                if nextRev > currentRev {
                    records[key] = outgoing
                    uploadCount += 1
                    pushed += 1
                    if !loseResponse {
                        try store.confirmUpload(outgoing)
                    }
                }
            }
            return pushed
        }

        /// Pulls all server records into `store` in the requested order (canonical or reversed).
        @discardableResult
        func pull(into store: ItemSyncStore, reverseOrder: Bool = false) throws -> Int {
            let keys = reverseOrder ? records.keys.sorted().reversed() : Array(records.keys.sorted())
            var applied = 0
            for key in keys {
                guard let record = records[key] else { continue }
                let result = try store.applyRemote(record)
                if result.applied { applied += 1 }
            }
            return applied
        }

        /// Converges all stores to quiescence and returns total uploads performed.
        @discardableResult
        func converge(
            _ stores: [ItemSyncStore],
            reversePullOrder: Bool = false,
            maxRounds: Int = 10
        ) throws -> Int {
            let startUploads = uploadCount
            for _ in 0..<maxRounds {
                var roundUploads = 0
                for store in stores {
                    roundUploads += try push(from: store)
                }
                for store in stores {
                    _ = try pull(into: store, reverseOrder: reversePullOrder)
                }
                let stillDirty = try stores.contains { !(try $0.dirtyItemKeys().isEmpty) }
                if roundUploads == 0 && !stillDirty {
                    break
                }
            }
            return uploadCount - startUploads
        }
    }

    private func makeDB(clock: Date = calendarDate("2026-11-18T14:00:00Z")) throws -> AppDatabase {
        try AppDatabase(url: nil, syncClock: { clock })
    }

    // MARK: - AC1: Different fields preserved, same field keeps latest edit

    func testAC1DifferentFieldsPreserveBothAndSameFieldUsesLatestTimestampAcrossOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let t4 = calendarDate("2026-11-18T14:04:00Z")
        let t5 = calendarDate("2026-11-18T14:05:00Z")

        for aUploadsFirst in [true, false] {
            for loseFirstResponse in [false, true] {
                let dbA = try makeDB(clock: t0)
                let dbB = try makeDB(clock: t0)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                let server = MemoryItemServer()

                // Seed Maya Sato on A and sync to B.
                let seeded = try dbA.savePerson(
                    email: "maya@example.test",
                    PersonChanges(name: "Maya Sato", role: "Designer", about: "Initial"),
                    at: t0
                ).person
                try server.converge([storeA, storeB])
                XCTAssertEqual(try dbB.person(seeded.id)?.name, "Maya Sato")
                XCTAssertTrue(try storeA.dirtyItemKeys().isEmpty)
                XCTAssertTrue(try storeB.dirtyItemKeys().isEmpty)

                // Offline edits:
                // Mac A edits `name` at t1, `role` at t2, and LATER edits `about` at t5.
                // Mac B edits `role` at t4 (t2 < t4 < t5) and `name` is untouched on B.
                // Per-field timestamps must ensure Mac B's `role` (t4) beats Mac A's `role` (t2)
                // even though Mac A touched `about` later at t5!
                try dbA.updatePerson(seeded.id, PersonChanges(name: "Maya Lin"), at: t1)
                try dbA.updatePerson(seeded.id, PersonChanges(role: "Staff Designer"), at: t2)
                try dbA.updatePerson(seeded.id, PersonChanges(about: "Leads design systems"), at: t5)

                try dbB.updatePerson(seeded.id, PersonChanges(role: "Principal Designer"), at: t4)

                let first = aUploadsFirst ? storeA : storeB
                let second = aUploadsFirst ? storeB : storeA
                try server.push(from: first, loseResponse: loseFirstResponse)
                try server.pull(into: second)
                try server.converge([storeA, storeB])

                let personA = try XCTUnwrap(dbA.person(seeded.id))
                let personB = try XCTUnwrap(dbB.person(seeded.id))
                XCTAssertEqual(personA, personB, "aFirst=\(aUploadsFirst) lost=\(loseFirstResponse)")
                XCTAssertEqual(personA.name, "Maya Lin")
                XCTAssertEqual(personA.role, "Principal Designer")
                XCTAssertEqual(personA.about, "Leads design systems")

                // Applied remote edits must NOT be sent back on repeat sync.
                XCTAssertTrue(try storeA.dirtyItemKeys().isEmpty)
                XCTAssertTrue(try storeB.dirtyItemKeys().isEmpty)
                let repeatUploads = try server.converge([storeA, storeB])
                XCTAssertEqual(repeatUploads, 0)

                // Equal timestamp tie-breaker: larger writer ("mac-b" > "mac-a") wins deterministically.
                try dbA.updatePerson(seeded.id, PersonChanges(role: "Role A"), at: t3.addingTimeInterval(3600))
                try dbB.updatePerson(seeded.id, PersonChanges(role: "Role B"), at: t3.addingTimeInterval(3600))
                try server.converge([storeA, storeB])
                XCTAssertEqual(try dbA.person(seeded.id)?.role, "Role B")
                XCTAssertEqual(try dbB.person(seeded.id)?.role, "Role B")
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)
            }
        }
    }

    // MARK: - AC2: Photo, label, company, and space travel with person

    func testAC2PhotoLabelCompanyAndSpaceTravelWithPersonAcrossDeliveryOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let photoJPEG = try PersonPhoto.jpeg(pngImage(width: 64, height: 64))
        let companyLogo = pngImage(width: 48, height: 48)

        for reversePull in [false, true] {
            let dbA = try makeDB(clock: t0)
            let dbB = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            let label = try dbA.createLabel(name: "Advisor", icon: "star", color: "teal", at: t0)
            let company = try dbA.createCompany(
                name: "Trellis",
                description: "Design studio",
                domains: ["trellis.example", "trellis.test"],
                logo: companyLogo,
                at: t0
            )
            let space = try dbA.createSpace(
                name: "Product",
                description: "Core product work",
                icon: "bookmark",
                color: "indigo",
                context: "Weekly roadmap and launch reviews",
                resources: [SpaceResourceInput(url: "https://linear.example/product", title: "Roadmap")],
                at: t0
            )
            let maya = try dbA.savePerson(
                email: "maya@trellis.example",
                PersonChanges(
                    name: "Maya Sato",
                    label: .id(label.id),
                    role: "Design Lead",
                    company: .id(company.id),
                    about: "External advisor",
                    photo: .set(photoJPEG),
                    space: .id(space.id)
                ),
                at: t1
            ).person

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let mayaB = try XCTUnwrap(dbB.person(maya.id))
            XCTAssertEqual(mayaB, try dbA.person(maya.id), "reversePull=\(reversePull)")
            XCTAssertEqual(try dbB.personPhoto(maya.id), photoJPEG)
            XCTAssertEqual(try dbB.personSpace(maya.id), PersonSpace(spaceID: space.id, source: .explicit))

            let companyB = try XCTUnwrap(dbB.company(company.id))
            XCTAssertEqual(companyB, try dbA.company(company.id))
            XCTAssertEqual(companyB.domains, ["trellis.example", "trellis.test"])
            XCTAssertEqual(companyB.logo, companyLogo)

            let labelB = try XCTUnwrap(dbB.labels().first { $0.id == label.id })
            XCTAssertEqual(labelB, label)

            let spaceB = try XCTUnwrap(dbB.space(space.id))
            XCTAssertEqual(spaceB, try dbA.space(space.id))
            XCTAssertEqual(spaceB.resources.map(\.url), ["https://linear.example/product"])
            XCTAssertEqual(spaceB.resources.map(\.title), ["Roadmap"])

            // Clearing photo, label, company, and explicit space propagates cleanly.
            try dbA.updatePerson(
                maya.id,
                PersonChanges(
                    label: PersonLabelChange.none,
                    company: PersonCompanyChange.none,
                    photo: .remove,
                    space: PersonSpaceChange.none
                ),
                at: t2
            )
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let clearedB = try XCTUnwrap(dbB.person(maya.id))
            XCTAssertNil(clearedB.labelID)
            XCTAssertNil(clearedB.companyID)
            XCTAssertTrue(clearedB.companyManual)
            XCTAssertFalse(clearedB.hasPhoto)
            XCTAssertNil(try dbB.personPhoto(maya.id))
            XCTAssertNil(try dbB.personSpace(maya.id))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    // MARK: - Companies, Labels, Spaces, Child Collections, and Local-Only Tables

    func testCompaniesLabelsAndSpacesConvergeWithChildrenURLKeyDedupAndLocalCalendarSpaces() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let clockA = ClockBox(t0)
        let clockB = ClockBox(t0)
        let dbA = try AppDatabase(url: nil, syncClock: { clockA.now })
        let dbB = try AppDatabase(url: nil, syncClock: { clockB.now })
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        // Seed company, label, and space.
        let co = try dbA.createCompany(name: "Northwind", domains: ["northwind.example"], at: t0)
        let space = try dbA.createSpace(
            name: "Design",
            description: "Shared studio",
            resources: [SpaceResourceInput(url: "https://figma.example/kit", title: "UI Kit")],
            at: t0
        )
        let defaultClient = try XCTUnwrap(dbA.labels().first { $0.name == "Client" })
        try server.converge([storeA, storeB])

        // Concurrent edits on company (different fields + concurrent domain additions).
        try dbA.updateCompany(co.id, CompanyChanges(description: "Hardware partner", addDomains: ["nw-lab.example"]), at: t1)
        try dbB.updateCompany(co.id, CompanyChanges(name: "Northwind Labs", addDomains: ["northwind.test"]), at: t2)

        // Concurrent edits on default label (name on A, color on B).
        try dbA.updateLabel(defaultClient.id, name: "Customer", at: t1)
        try dbB.updateLabel(defaultClient.id, color: "green", at: t2)

        // Concurrent edits on space:
        // - A edits description and adds a shared URL with one title at t1
        // - B edits context and adds the SAME URL (different scheme/trailing slash -> same urlKey!) with a newer title at t2
        // - B also sets a local-only calendarSpace mapping that must NOT leak to A (U2).
        try dbA.updateSpace(
            space.id,
            SpaceChanges(
                description: "Design systems",
                resources: [.add(SpaceResourceInput(url: "https://github.example/design/", title: "Old Title"))]
            ),
            at: t1
        )
        try dbB.updateSpace(
            space.id,
            SpaceChanges(
                context: "Weekly design crits",
                resources: [.add(SpaceResourceInput(url: "https://github.example/design", title: "Design Repo"))]
            ),
            at: t2
        )
        try dbB.setCalendarSpace(space.id, calendarID: "local-cal-b")

        // Reorder spaces on B at t3.
        clockB.now = t3
        try dbB.reorderSpaces([space.id, AppDatabase.personalSpaceID])

        try server.converge([storeA, storeB])

        // Company converged with both fields and all 3 domains.
        let coA = try XCTUnwrap(dbA.company(co.id))
        let coB = try XCTUnwrap(dbB.company(co.id))
        XCTAssertEqual(coA, coB)
        XCTAssertEqual(coA.name, "Northwind Labs")
        XCTAssertEqual(coA.description, "Hardware partner")
        XCTAssertEqual(Set(coA.domains), ["northwind.example", "nw-lab.example", "northwind.test"])

        // Label converged with both name and color edits.
        let labelA = try XCTUnwrap(dbA.labels().first { $0.id == defaultClient.id })
        let labelB = try XCTUnwrap(dbB.labels().first { $0.id == defaultClient.id })
        XCTAssertEqual(labelA, labelB)
        XCTAssertEqual(labelA.name, "Customer")
        XCTAssertEqual(labelA.color, "green")

        // Space converged with both fields, order, and deduplicated `urlKey` resource!
        let spaceA = try XCTUnwrap(dbA.space(space.id))
        let spaceB = try XCTUnwrap(dbB.space(space.id))
        XCTAssertEqual(spaceA, spaceB)
        XCTAssertEqual(spaceA.description, "Design systems")
        XCTAssertEqual(spaceA.context, "Weekly design crits")
        XCTAssertEqual(spaceA.position, 0)
        XCTAssertEqual(spaceA.resources.count, 2, "duplicate urlKey must deduplicate into one row")
        let repoResource = try XCTUnwrap(spaceA.resources.first { $0.url.contains("github.example/design") })
        XCTAssertEqual(repoResource.title, "Design Repo")

        // Local-only calendarSpaces must stay local to B.
        XCTAssertEqual(try dbB.spaceDirectory().calendarSpaces["local-cal-b"], space.id)
        XCTAssertNil(try dbA.spaceDirectory().calendarSpaces["local-cal-b"])
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - Agent Helper Edits

    @MainActor
    func testAgentHelperEditsMarkSyncItemsDirtyAndConverge() async throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let suiteName = "test-item-sync-agent-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let calendars = CalendarModel(
            source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: defaults),
            clock: FakeCalendarClock(t0)
        )
        let service = AgentMeetingService(database: dbA, calendars: calendars)
        func agentCall(_ payload: [String: Any]) async throws -> [String: Any] {
            var request = payload
            request["protocol"] = AgentChannel.version
            request["migration"] = AppDatabase.latestMigration
            return try await service.respond(request)
        }

        let spaceResp = try await agentCall([
            "operation": "save_space",
            "name": "Engineering",
            "description": "Platform team",
            "addResources": [["url": "https://docs.example/eng", "title": "Handbook"]]
        ])
        let spaceID = try XCTUnwrap((spaceResp["id"] as? String).flatMap(UUID.init(uuidString:)))

        let companyResp = try await agentCall([
            "operation": "save_company",
            "name": "Helios",
            "domains": ["helios.example"],
            "description": "Cloud vendor"
        ])
        let companyID = try XCTUnwrap((companyResp["id"] as? String).flatMap(UUID.init(uuidString:)))

        let personResp = try await agentCall([
            "operation": "save_person",
            "email": "owen@helios.example",
            "name": "Owen Park",
            "role": "Architect",
            "company": companyID.uuidString,
            "space": spaceID.uuidString
        ])
        let personID = try XCTUnwrap((personResp["id"] as? String).flatMap(UUID.init(uuidString:)))

        let dirtyKeys = Set(try storeA.dirtyItemKeys())
        XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.space, id: spaceID.uuidString)))
        XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.company, id: companyID.uuidString)))
        XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: personID.uuidString)))

        try server.converge([storeA, storeB])

        XCTAssertEqual(try dbB.space(spaceID)?.name, "Engineering")
        XCTAssertEqual(try dbB.space(spaceID)?.resources.first?.title, "Handbook")
        XCTAssertEqual(try dbB.company(companyID)?.name, "Helios")
        XCTAssertEqual(try dbB.person(personID)?.name, "Owen Park")
        XCTAssertEqual(try dbB.person(personID)?.role, "Architect")
        XCTAssertEqual(try dbB.personSpace(personID), PersonSpace(spaceID: spaceID, source: .explicit))
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - AC3: Owner emails union without owner-card loop

    @MainActor
    func testAC3OwnerEmailsUnionAcrossDatabasesWithoutOwnerCardLoop() async throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let context = ReconcileContext(
            now: now,
            timeZone: .gmt,
            firstLaunch: now.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        for reversePull in [false, true] {
            let dbA = try makeDB(clock: now)
            let dbB = try makeDB(clock: now)
            let dbC = try makeDB(clock: now)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            // Mac A owns nora@work.example; its calendar saw nora@personal.example as a guest (empty card).
            let eventA = peopleEvent(
                "evt-a",
                now.addingTimeInterval(-3600),
                participants: [person("nora@personal.example", "Nora"), person("owen@example.test", "Owen Park")],
                owner: ["nora@work.example"]
            )
            // Mac B owns nora@personal.example; its calendar saw nora@work.example as a guest (empty card).
            let eventB = peopleEvent(
                "evt-b",
                now.addingTimeInterval(-3600),
                participants: [person("nora@work.example", "Nora"), person("liam@example.test", "Liam Brooks")],
                owner: ["nora@personal.example"]
            )
            // Mac C owns a third address nora@studio.example.
            let eventC = peopleEvent(
                "evt-c",
                now.addingTimeInterval(-3600),
                participants: [person("nora@personal.example", "Nora")],
                owner: ["nora@studio.example"]
            )

            _ = try await MeetingReconciler(source: MeetingTestSource([eventA]), database: dbA).reconcile(context)
            _ = try await MeetingReconciler(source: MeetingTestSource([eventB]), database: dbB).reconcile(context)
            _ = try await MeetingReconciler(source: MeetingTestSource([eventC]), database: dbC).reconcile(context)

            // Before sync, Mac A has an empty card for nora@personal.example and Mac B has one for nora@work.example.
            XCTAssertNotNil(try dbA.person(email: "nora@personal.example"))
            XCTAssertNotNil(try dbB.person(email: "nora@work.example"))

            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)

            let expectedOwners = ["nora@personal.example", "nora@studio.example", "nora@work.example"]
            XCTAssertEqual(try dbA.ownerProfile().emails, expectedOwners, "reversePull=\(reversePull)")
            XCTAssertEqual(try dbB.ownerProfile().emails, expectedOwners)
            XCTAssertEqual(try dbC.ownerProfile().emails, expectedOwners)

            // No empty owner card remains on any Mac, while real people converged everywhere.
            for email in expectedOwners {
                XCTAssertNil(try dbA.person(email: email), "owner card must not linger on A: \(email)")
                XCTAssertNil(try dbB.person(email: email), "owner card must not linger on B: \(email)")
                XCTAssertNil(try dbC.person(email: email), "owner card must not linger on C: \(email)")
            }
            XCTAssertEqual(Set(try dbA.people(now: now).map(\.person.email)), ["liam@example.test", "owen@example.test"])
            XCTAssertEqual(Set(try dbB.people(now: now).map(\.person.email)), ["liam@example.test", "owen@example.test"])
            XCTAssertEqual(Set(try dbC.people(now: now).map(\.person.email)), ["liam@example.test", "owen@example.test"])

            // Re-running reconcile on all Macs and repeating sync changes nothing and uploads nothing!
            _ = try await MeetingReconciler(source: MeetingTestSource([eventA]), database: dbA).reconcile(context)
            _ = try await MeetingReconciler(source: MeetingTestSource([eventB]), database: dbB).reconcile(context)
            _ = try await MeetingReconciler(source: MeetingTestSource([eventC]), database: dbC).reconcile(context)
            let repeatUploads = try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)
            XCTAssertEqual(repeatUploads, 0)
            XCTAssertEqual(try dbA.ownerProfile().emails, expectedOwners)
            XCTAssertEqual(try dbB.ownerProfile().emails, expectedOwners)
        }
    }

    // MARK: - AC4: Kill-switch disabled keeps app behavior unchanged

    func testAC4DisabledKillSwitchPreventsExchangeAndLeavesDatabaseUnchanged() throws {
        XCTAssertFalse(ItemSync.enabled, "ItemSync.enabled must remain false until T11")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)

        let dirtyNotifications = OSAllocatedUnfairLock(initialState: 0)
        dbA.setSyncDirtyNotifier { dirtyNotifications.withLock { $0 += 1 } }

        // Default ItemSyncStore uses ItemSync.enabled == false.
        let defaultStoreA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1")
        let defaultStoreB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1")

        let maya = try dbA.savePerson(email: "maya@example.test", PersonChanges(name: "Maya Sato", role: "Designer"), at: t0).person
        _ = try dbA.createCompany(name: "Trellis", domains: ["trellis.example"], at: t0)
        _ = try dbA.createSpace(name: "Product", at: t0)

        // With kill-switch off, item edits do not wake CloudSyncService and no exchange runs.
        XCTAssertEqual(dirtyNotifications.withLock { $0 }, 0)
        XCTAssertTrue(try defaultStoreA.dirtyItemKeys().isEmpty)
        XCTAssertTrue(try defaultStoreA.preparePendingUploads().isEmpty)
        XCTAssertNil(try defaultStoreA.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))

        var syntheticRemote = ItemRecord(
            kind: ItemSyncKind.person,
            id: maya.id.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-a")
        )
        syntheticRemote.setField("email", value: .string("maya@example.test"), at: 100, writer: "mac-a")
        syntheticRemote.setField("name", value: .string("Maya Sato"), at: 100, writer: "mac-a")

        let applyResult = try defaultStoreB.applyRemote(syntheticRemote)
        XCTAssertFalse(applyResult.applied)
        XCTAssertFalse(applyResult.needsUpload)
        XCTAssertNil(try dbB.person(maya.id), "disabled store must not apply remote items")
    }

    // MARK: - U1: Unknown kind and unknown fields preserved

    func testUnknownKindAndUnknownFieldsPreservedAcrossLocalEdits() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let db = try makeDB(clock: t0)
        let store = ItemSyncStore(database: db, writer: "mac-old", accountHash: "acct-1", enabled: true)

        // 1. Unknown kind is stored verbatim and never applied or re-uploaded.
        var unknownKind = ItemRecord(
            kind: "futureWidget",
            id: "widget-1",
            version: ItemSyncVersion(revision: 3, writer: "mac-future")
        )
        unknownKind.setField("title", value: .string("Experimental"), at: 500, writer: "mac-future")
        let unknownApply = try store.applyRemote(unknownKind)
        XCTAssertTrue(unknownApply.applied)
        XCTAssertFalse(unknownApply.needsUpload)
        XCTAssertTrue(try store.dirtyItemKeys().isEmpty)
        let storedUnknown = try XCTUnwrap(db.syncItemState(kind: "futureWidget", id: "widget-1"))
        XCTAssertEqual(storedUnknown.baseline?.accepted?.kind, "futureWidget")
        XCTAssertEqual(storedUnknown.baseline?.accepted?.id, "widget-1")
        XCTAssertEqual(storedUnknown.baseline?.accepted?.version, unknownKind.version)
        XCTAssertEqual(storedUnknown.baseline?.accepted?.content, unknownKind.content)
        XCTAssertFalse(storedUnknown.dirty)

        // 2. Known person with unknown scalar field, unknown text, and unknown child collection.
        let personID = AppDatabase.personID(for: "maya@example.test")
        var futurePerson = ItemRecord(
            kind: ItemSyncKind.person,
            id: personID.uuidString,
            version: ItemSyncVersion(revision: 2, writer: "mac-future")
        )
        futurePerson.setField("email", value: .string("maya@example.test"), at: 100, writer: "mac-future")
        futurePerson.setField("name", value: .string("Maya Sato"), at: 100, writer: "mac-future")
        futurePerson.setField("role", value: .string("Designer"), at: 100, writer: "mac-future")
        futurePerson.setField("futureBadge", value: .string("gold"), at: 100, writer: "mac-future")
        futurePerson.setText("futureNote", "Keep this text")
        futurePerson.upsertChild(
            "futureHandles",
            strategy: .byID,
            row: ItemChildRow(
                id: "h-1",
                fields: ["handle": ItemField(value: .string("@maya"), stamp: .edited(updatedAt: 100, writer: "mac-future"))]
            )
        )

        let personApply = try store.applyRemote(futurePerson)
        XCTAssertTrue(personApply.applied)
        XCTAssertFalse(personApply.needsUpload)
        XCTAssertEqual(try db.person(personID)?.name, "Maya Sato")

        // Repeated delivery of a sparse snapshot without local edits must NOT trigger an echo upload.
        let duplicateSparseApply = try store.applyRemote(futurePerson)
        XCTAssertTrue(duplicateSparseApply.applied)
        XCTAssertFalse(duplicateSparseApply.needsUpload)
        XCTAssertTrue(try store.dirtyItemKeys().isEmpty)

        // Local edit on older Mac must keep all unknown fields/texts/children in the outgoing upload!
        try db.updatePerson(personID, PersonChanges(role: "Staff Designer"), at: t1)
        let outgoing = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.person, id: personID.uuidString))
        XCTAssertEqual(outgoing.content.fields["role"]?.value, .string("Staff Designer"))
        XCTAssertEqual(outgoing.content.fields["futureBadge"]?.value, .string("gold"))
        XCTAssertEqual(outgoing.content.texts["futureNote"], "Keep this text")
        XCTAssertEqual(outgoing.content.children["futureHandles"]?.rows["h-1"]?.fields["handle"]?.value, .string("@maya"))

        // 3. Unknown field inside a known `spaceResources` child row is preserved, including across
        //    secondary-key (`urlKey`) deduplication when the local row has a smaller UUID than server's.
        let spaceID = UUID()
        let resourceID = UUID()
        var futureSpace = ItemRecord(
            kind: ItemSyncKind.space,
            id: spaceID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-future")
        )
        futureSpace.setField("name", value: .string("Ops"), at: 100, writer: "mac-future")
        futureSpace.setField("position", value: .int(1), at: 100, writer: "mac-future")
        futureSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: resourceID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://ops.example"), stamp: .edited(updatedAt: 100, writer: "mac-future")),
                    "urlKey": ItemField(value: .string("ops.example"), stamp: .edited(updatedAt: 100, writer: "mac-future")),
                    "title": ItemField(value: .string("Runbook"), stamp: .edited(updatedAt: 100, writer: "mac-future")),
                    "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 100, writer: "mac-future")),
                    "futurePinned": ItemField(value: .bool(true), stamp: .edited(updatedAt: 100, writer: "mac-future"))
                ]
            )
        )
        _ = try store.applyRemote(futureSpace)
        try db.updateSpace(spaceID, SpaceChanges(description: "On-call rotation"), at: t1)
        let outgoingSpace = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.space, id: spaceID.uuidString))
        XCTAssertEqual(outgoingSpace.content.fields["description"]?.value, .string("On-call rotation"))
        XCTAssertEqual(
            outgoingSpace.content.children["resources"]?.rows[resourceID.uuidString]?.fields["futurePinned"]?.value,
            .bool(true)
        )

        // 4. Secondary-key dedup with smaller local UUID preserves server row's unknown fields & texts.
        let dedupSpace = try db.createSpace(name: "Dedup", at: t0)
        try db.writer.write { rawDB in
            try rawDB.execute(
                sql: "INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position) VALUES (?, ?, 'https://shared.example/doc', 'https://shared.example/doc', 'Local Title', 0)",
                arguments: ["00000000-0000-0000-0000-000000000001", dedupSpace.id.uuidString]
            )
        }
        var serverDedupSpace = ItemRecord(
            kind: ItemSyncKind.space,
            id: dedupSpace.id.uuidString,
            version: ItemSyncVersion(revision: 2, writer: "mac-future")
        )
        serverDedupSpace.setField("name", value: .string("Dedup"), at: 200, writer: "mac-future")
        serverDedupSpace.setField("position", value: .int(2), at: 200, writer: "mac-future")
        serverDedupSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
                fields: [
                    "url": ItemField(value: .string("https://shared.example/doc"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "urlKey": ItemField(value: .string("https://shared.example/doc"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "title": ItemField(value: .string("Server Title"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "futurePinned": ItemField(value: .bool(true), stamp: .edited(updatedAt: 200, writer: "mac-future"))
                ],
                texts: ["futureCaption": "Keep caption"]
            )
        )
        let dedupApply = try store.applyRemote(serverDedupSpace)
        XCTAssertTrue(dedupApply.needsUpload)
        let outgoingDedup = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.space, id: dedupSpace.id.uuidString))
        let dedupRow = try XCTUnwrap(outgoingDedup.content.children["resources"]?.rows["00000000-0000-0000-0000-000000000001"])
        XCTAssertEqual(dedupRow.fields["futurePinned"]?.value, .bool(true))
        XCTAssertEqual(dedupRow.texts["futureCaption"], "Keep caption")

        // 5. Secondary-key dedup when the smaller UUID ALREADY existed on server with an old URL (/a),
        //    local changed it to /b, and server added a larger UUID for /b carrying futurePinned + text.
        let smallID = "00000000-0000-0000-0000-000000000010"
        let largeID = "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFF0"
        let renameSpace = try db.createSpace(name: "RenameDedup", at: t0)
        var baseSpace = ItemRecord(
            kind: ItemSyncKind.space,
            id: renameSpace.id.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-seed")
        )
        baseSpace.setField("name", value: .string("RenameDedup"), at: 100, writer: "mac-seed")
        baseSpace.setField("position", value: .int(3), at: 100, writer: "mac-seed")
        baseSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: smallID,
                fields: [
                    "url": ItemField(value: .string("https://docs.example/a"), stamp: .edited(updatedAt: 100, writer: "mac-seed")),
                    "urlKey": ItemField(value: .string("https://docs.example/a"), stamp: .edited(updatedAt: 100, writer: "mac-seed")),
                    "title": ItemField(value: .string("A"), stamp: .edited(updatedAt: 100, writer: "mac-seed")),
                    "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 100, writer: "mac-seed"))
                ]
            )
        )
        _ = try store.applyRemote(baseSpace)
        // Local changes smallID URL from /a to /b.
        try db.updateSpace(
            renameSpace.id,
            SpaceChanges(resources: [.update(UUID(uuidString: smallID)!, SpaceResourceInput(url: "https://docs.example/b", title: "A"))]),
            at: t1
        )
        // Server still has smallID (/a) AND added largeID (/b) with unknown field + unknown text.
        var serverRenameSpace = baseSpace
        serverRenameSpace.version = ItemSyncVersion(revision: 2, writer: "mac-future")
        serverRenameSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: largeID,
                fields: [
                    "url": ItemField(value: .string("https://docs.example/b"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "urlKey": ItemField(value: .string("https://docs.example/b"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "title": ItemField(value: .string("B"), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "position": ItemField(value: .int(1), stamp: .edited(updatedAt: 200, writer: "mac-future")),
                    "futurePinned": ItemField(value: .bool(true), stamp: .edited(updatedAt: 200, writer: "mac-future"))
                ],
                texts: ["futureNote": "Keep from largeID"]
            )
        )
        let renameApply = try store.applyRemote(serverRenameSpace)
        XCTAssertTrue(renameApply.needsUpload)
        let outgoingRename = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.space, id: renameSpace.id.uuidString))
        let mergedSmall = try XCTUnwrap(outgoingRename.content.children["resources"]?.rows[smallID])
        XCTAssertEqual(mergedSmall.fields["futurePinned"]?.value, .bool(true))
        XCTAssertEqual(mergedSmall.texts["futureNote"], "Keep from largeID")
    }

    // MARK: - End-to-End: In-flight pendingUpload + concurrent edit

    func testInFlightPendingUploadStaysUnchangedAcrossSubsequentLocalEditAndUploadsFollowUp() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)

        let maya = try dbA.savePerson(email: "maya@example.test", PersonChanges(name: "Maya Sato", role: "Lead"), at: t1).person
        let rev1 = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertEqual(rev1.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
        XCTAssertEqual(rev1.content.fields["about"]?.value, .string(""))

        // Local edit arrives BEFORE rev 1 is confirmed.
        try dbA.updatePerson(maya.id, PersonChanges(about: "Leads mobile"), at: t2)

        // Retrying prepareUpload must return the exact unconfirmed rev 1 snapshot unchanged.
        let retried = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertEqual(retried, rev1)

        // Confirm rev 1: item must stay dirty so rev 2 carries `about = "Leads mobile"`.
        try storeA.confirmUpload(rev1)
        let stateAfterRev1 = try XCTUnwrap(dbA.syncItemState(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertTrue(stateAfterRev1.dirty)

        let rev2 = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertEqual(rev2.version, ItemSyncVersion(revision: 2, writer: "mac-a"))
        XCTAssertEqual(rev2.content.fields["about"]?.value, .string("Leads mobile"))
        try storeA.confirmUpload(rev2)
        XCTAssertFalse(try XCTUnwrap(dbA.syncItemState(kind: ItemSyncKind.person, id: maya.id.uuidString)).dirty)

        // Deliver rev 2 to Mac B and verify convergence.
        _ = try storeB.applyRemote(rev2)
        XCTAssertEqual(try dbB.person(maya.id)?.about, "Leads mobile")
        XCTAssertEqual(try dbB.person(maya.id)?.role, "Lead")
    }

    func testUnconfirmedUploadCoversChildAndParentDeletionPlusLostAcceptedResponse() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let t4 = calendarDate("2026-11-18T14:04:00Z")
        let photoJPEG = try PersonPhoto.jpeg(pngImage(width: 48, height: 48))

        // 1. Edit + child deletion during an unconfirmed upload whose server response was LOST
        //    after the server accepted rev 1 (and Mac B even advanced the server to rev 2).
        do {
            let dbA = try makeDB(clock: t0)
            let dbB = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            let space = try dbA.createSpace(
                name: "Ops",
                resources: [
                    SpaceResourceInput(url: "https://ops.example/a", title: "Runbook A"),
                    SpaceResourceInput(url: "https://ops.example/b", title: "Runbook B")
                ],
                at: t0
            )
            let maya = try dbA.savePerson(
                email: "maya@example.test",
                PersonChanges(name: "Maya Sato", role: "Lead", photo: .set(photoJPEG), space: .id(space.id)),
                at: t0
            ).person
            try server.converge([storeA, storeB])

            // Mac A edits Maya's role and uploads rev 2, server accepts it, response is LOST!
            try dbA.updatePerson(maya.id, PersonChanges(role: "Staff Lead"), at: t1)
            try server.push(from: storeA, loseResponse: true)
            let rev2OnServer = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.person, id: maya.id.uuidString)])
            XCTAssertEqual(rev2OnServer.version, ItemSyncVersion(revision: 2, writer: "mac-a"))

            // While rev 2 is unconfirmed on Mac A, user edits `about` AND deletes photo + explicit space!
            try dbA.updatePerson(
                maya.id,
                PersonChanges(about: "Platform lead", photo: .remove, space: PersonSpaceChange.none),
                at: t2
            )

            // Retry before learning server accepted rev 2 must re-send exact rev 2 unchanged.
            let retryPerson = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))
            XCTAssertEqual(retryPerson, rev2OnServer)

            // Mac B fetches rev 2, edits `name`, and uploads rev 3 (incorporating mac-a rev 2).
            try server.pull(into: storeB)
            try dbB.updatePerson(maya.id, PersonChanges(name: "Maya Lin"), at: t3)
            try server.push(from: storeB)

            // Mac A now pulls rev 3: must recognize its lost-response rev 2, keep Mac B's `name`,
            // preserve Mac A's local `about` edit AND local photo/space removals, and stay dirty!
            let rev3OnServer = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.person, id: maya.id.uuidString)])
            let applyA = try storeA.applyRemote(rev3OnServer)
            XCTAssertTrue(applyA.recognizedPendingUpload)
            XCTAssertTrue(applyA.needsUpload)
            XCTAssertEqual(try dbA.person(maya.id)?.name, "Maya Lin")
            XCTAssertEqual(try dbA.person(maya.id)?.role, "Staff Lead")
            XCTAssertEqual(try dbA.person(maya.id)?.about, "Platform lead")
            XCTAssertNil(try dbA.personPhoto(maya.id))
            XCTAssertNil(try dbA.personSpace(maya.id))

            // Next sync converges both Macs with all edits and child deletions intact.
            try server.converge([storeA, storeB])
            XCTAssertEqual(try dbA.person(maya.id), try dbB.person(maya.id))
            XCTAssertEqual(try dbB.person(maya.id)?.about, "Platform lead")
            XCTAssertNil(try dbB.personPhoto(maya.id))
            XCTAssertNil(try dbB.personSpace(maya.id))

            // Also test child resource deletion on `space` during an unconfirmed upload + lost response accepted on server.
            try dbA.updateSpace(space.id, SpaceChanges(description: "On-call"), at: t3)
            try server.push(from: storeA, loseResponse: true)
            let spaceRev2 = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.space, id: space.id.uuidString)])

            // Remove Runbook B while rev 2 is unconfirmed.
            try dbA.updateSpace(space.id, SpaceChanges(resources: [.removeURL("https://ops.example/b")]), at: t4)
            XCTAssertEqual(try storeA.prepareUpload(kind: ItemSyncKind.space, id: space.id.uuidString), spaceRev2)

            // Mac A fetches its own accepted rev 2 (lost response recovery): Runbook B removal must survive!
            let spaceApply = try storeA.applyRemote(spaceRev2)
            XCTAssertTrue(spaceApply.recognizedPendingUpload)
            XCTAssertTrue(spaceApply.needsUpload)
            XCTAssertEqual(try dbA.space(space.id)?.resources.map(\.title), ["Runbook A"])

            try server.converge([storeA, storeB])
            XCTAssertEqual(try dbB.space(space.id)?.resources.map(\.title), ["Runbook A"])
            XCTAssertEqual(try dbB.space(space.id)?.description, "On-call")
        }

        // 2. Parent deletion during an unconfirmed upload: retry returns pending rev 1 unchanged,
        //    and `confirmUpload` does NOT overwrite or resurrect the deleted local row.
        do {
            let dbA = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)

            let owen = try dbA.savePerson(email: "owen@example.test", PersonChanges(name: "Owen Park"), at: t1).person
            let pendingRev1 = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.person, id: owen.id.uuidString))
            XCTAssertEqual(pendingRev1.version, ItemSyncVersion(revision: 1, writer: "mac-a"))

            // Delete the local person row while rev 1 is unconfirmed.
            try dbA.deletePerson(owen.id)
            XCTAssertNil(try dbA.person(owen.id))

            // Retry still returns the unconfirmed rev 1 unchanged.
            XCTAssertEqual(try storeA.prepareUpload(kind: ItemSyncKind.person, id: owen.id.uuidString), pendingRev1)

            // Confirming rev 1 records server acceptance without resurrecting the deleted local row.
            try storeA.confirmUpload(pendingRev1)
            XCTAssertNil(try dbA.person(owen.id))
            let finalState = try XCTUnwrap(dbA.syncItemState(kind: ItemSyncKind.person, id: owen.id.uuidString))
            XCTAssertNil(finalState.baseline?.pendingUpload)
            XCTAssertEqual(finalState.baseline?.accepted, pendingRev1)
            XCTAssertFalse(finalState.dirty)
        }
    }

    // MARK: - U13: Account Isolation

    func testAccountSwitchPreservesLocalDataAndDoesNotLeakUntouchedItems() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let db = try makeDB(clock: t0)
        let storeAcctA = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-a", enabled: true)
        try storeAcctA.activateAccount()
        let serverA = MemoryItemServer()

        // 1. Account A confirms Maya with a photo and ownerEmails, then user edits Maya BEFORE switching accounts.
        let photoJPEG = try PersonPhoto.jpeg(pngImage(width: 48, height: 48))
        let maya = try db.savePerson(
            email: "maya@example.test",
            PersonChanges(name: "Maya Sato", photo: .set(photoJPEG)),
            at: t0
        ).person
        try db.writer.write { rawDB in
            try rawDB.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('owner-a@example.test')")
        }
        try serverA.push(from: storeAcctA)
        XCTAssertTrue(try storeAcctA.dirtyItemKeys().isEmpty)
        try db.updatePerson(maya.id, PersonChanges(role: "Staff Designer"), at: t0.addingTimeInterval(60))

        // 2. Another item (Liam) has an unconfirmed upload under acct-a.
        let liam = try db.savePerson(email: "liam@example.test", PersonChanges(name: "Liam Brooks"), at: t0).person
        _ = try XCTUnwrap(storeAcctA.prepareUpload(kind: ItemSyncKind.person, id: liam.id.uuidString))

        // Switch to a different iCloud account: neither acct-a's dirty edit on Maya nor acct-a's
        // unconfirmed upload on Liam leaks into acct-b, and all local data stays intact.
        let storeAcctB = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-b", enabled: true)
        try storeAcctB.activateAccount()
        XCTAssertNotNil(try db.person(maya.id))
        XCTAssertEqual(try db.personPhoto(maya.id), photoJPEG)
        XCTAssertNotNil(try db.person(liam.id))
        XCTAssertTrue(try storeAcctB.dirtyItemKeys().isEmpty)
        XCTAssertTrue(try storeAcctB.preparePendingUploads().isEmpty)
        XCTAssertNil(try storeAcctB.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))

        // Receiving a remote Maya (without photo) or ownerEmails from acct-b must NOT merge or leak
        // acct-a's photo/ownerEmails into acct-b, and must NOT destroy acct-a's local photo on this Mac!
        var remoteMayaB = ItemRecord(
            kind: ItemSyncKind.person,
            id: maya.id.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-b")
        )
        remoteMayaB.setPreSyncField("email", value: .string("maya@example.test"), source: .owner, updatedAt: 100, writer: "mac-b")
        remoteMayaB.setPreSyncField("name", value: .string("Maya B"), source: .owner, updatedAt: 100, writer: "mac-b")
        remoteMayaB.setPreSyncField("photo", value: .null, source: .automaticOrFactory, updatedAt: nil, writer: "mac-b")
        let applyMayaB = try storeAcctB.applyRemote(remoteMayaB)
        XCTAssertFalse(applyMayaB.applied)
        XCTAssertFalse(applyMayaB.needsUpload)
        XCTAssertEqual(try db.personPhoto(maya.id), photoJPEG, "R8: account B fetch must not overwrite account A local data")

        var remoteOwnersB = ItemRecord(
            kind: ItemSyncKind.ownerEmails,
            id: ItemSyncKind.ownerEmailsID,
            version: ItemSyncVersion(revision: 1, writer: "mac-b")
        )
        remoteOwnersB.upsertChild("emails", strategy: .appendOnly, row: ItemChildRow(id: "owner-b@example.test"))
        let applyOwnersB = try storeAcctB.applyRemote(remoteOwnersB)
        XCTAssertFalse(applyOwnersB.applied)
        XCTAssertFalse(applyOwnersB.needsUpload)
        XCTAssertTrue(try storeAcctB.preparePendingUploads().isEmpty, "account A data must never enter account B upload queue")

        // Only items created or edited AFTER switching to acct-b upload to acct-b.
        let owen = try db.savePerson(email: "owen@example.test", PersonChanges(name: "Owen Park"), at: t1).person
        let uploadsB = try storeAcctB.preparePendingUploads()
        XCTAssertEqual(uploadsB.map(\.id), [owen.id.uuidString])
        XCTAssertEqual(uploadsB.first?.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
        try storeAcctB.confirmUpload(uploadsB[0])

        // Editing Maya AFTER switching to acct-b rebinds her cleanly to acct-b as rev 1.
        try db.updatePerson(maya.id, PersonChanges(about: "Updated on acct-b"), at: t2)
        let mayaUploadB = try XCTUnwrap(storeAcctB.prepareUpload(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertEqual(mayaUploadB.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
        XCTAssertEqual(mayaUploadB.content.fields["about"]?.value, .string("Updated on acct-b"))
    }

    // MARK: - Migration from v33-sync-archive without data loss

    func testMigrationFromV33PreservesAllDataAndEnablesTwoDatabaseSync() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-10T10:00:00Z")
        let t1 = calendarDate("2026-11-18T14:00:00Z")
        let stamp0 = AppDatabase.timestamp(t0)
        let photoJPEG = try PersonPhoto.jpeg(pngImage(width: 48, height: 48))
        let companyLogo = pngImage(width: 48, height: 48)

        let labelID = UUID()
        let companyID = UUID()
        let spaceID = UUID()
        let resourceID = UUID()
        let mayaID = AppDatabase.personID(for: "maya@trellis.example")

        // Build a genuine v33-sync-archive database with fictional people, companies, labels, spaces, ownerEmails.
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v33-sync-archive")
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO labels(id, name, icon, color, position, createdAt, updatedAt) VALUES (?, 'Advisor', 'star', 'teal', 4, ?, ?)",
                    arguments: [labelID.uuidString, stamp0, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, 'Trellis', 'Legacy studio', 0, ?, ?)",
                    arguments: [companyID.uuidString, stamp0, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('trellis.example', ?)",
                    arguments: [companyID.uuidString]
                )
                try db.execute(
                    sql: "INSERT INTO companyLogos(companyID, image, updatedAt) VALUES (?, ?, ?)",
                    arguments: [companyID.uuidString, companyLogo, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO spaces(id, name, description, icon, color, context, position, createdAt, updatedAt) VALUES (?, 'Product', 'Core', 'layers', 'blue', 'Roadmap context', 1, ?, ?)",
                    arguments: [spaceID.uuidString, stamp0, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO spaceResources(id, spaceID, url, urlKey, title, position) VALUES (?, ?, 'https://linear.example/p', 'linear.example/p', 'Linear', 0)",
                    arguments: [resourceID.uuidString, spaceID.uuidString]
                )
                try db.execute(
                    sql: "INSERT INTO people(id, email, name, role, companyID, companyManual, labelID, about, createdAt, updatedAt) VALUES (?, 'maya@trellis.example', 'Maya Sato', 'Designer', ?, 1, ?, 'Pre-migration person', ?, ?)",
                    arguments: [mayaID.uuidString, companyID.uuidString, labelID.uuidString, stamp0, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO personPhotos(personID, image, updatedAt) VALUES (?, ?, ?)",
                    arguments: [mayaID.uuidString, photoJPEG, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)",
                    arguments: [mayaID.uuidString, spaceID.uuidString]
                )
                try db.execute(sql: "INSERT INTO ownerEmails(email) VALUES ('nora@work.example')")
            }
        }

        // Open with AppDatabase -> runs v34-sync-items, v35-promise-event-ids, and v36-promise-event-order migrations.
        let migratedDB = try AppDatabase(url: url, syncClock: { t1 })
        XCTAssertEqual(AppDatabase.latestMigration, "v36-promise-event-order")
        XCTAssertTrue(try migratedDB.writer.read { try $0.tableExists("syncItems") })

        // Verify zero data loss across every pre-existing table.
        let migratedMaya = try XCTUnwrap(migratedDB.person(mayaID))
        XCTAssertEqual(migratedMaya.name, "Maya Sato")
        XCTAssertEqual(migratedMaya.role, "Designer")
        XCTAssertEqual(migratedMaya.about, "Pre-migration person")
        XCTAssertEqual(migratedMaya.companyID, companyID)
        XCTAssertEqual(migratedMaya.labelID, labelID)
        XCTAssertEqual(try migratedDB.personPhoto(mayaID), photoJPEG)
        XCTAssertEqual(try migratedDB.personSpace(mayaID), PersonSpace(spaceID: spaceID, source: .explicit))
        XCTAssertEqual(try migratedDB.company(companyID)?.logo, companyLogo)
        XCTAssertEqual(try migratedDB.company(companyID)?.domains, ["trellis.example"])
        XCTAssertEqual(try migratedDB.labels().first { $0.id == labelID }?.name, "Advisor")
        XCTAssertEqual(try migratedDB.space(spaceID)?.resources.first?.url, "https://linear.example/p")
        XCTAssertEqual(try migratedDB.ownerProfile().emails, ["nora@work.example"])

        // Subsequent edits on the migrated DB trigger `syncItems` and converge cleanly to a second DB.
        let peerDB = try makeDB(clock: t1)
        let storeMigrated = ItemSyncStore(database: migratedDB, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storePeer = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        try migratedDB.updatePerson(mayaID, PersonChanges(role: "Design Director"), at: t1)
        try server.converge([storeMigrated, storePeer])

        let peerMaya = try XCTUnwrap(peerDB.person(mayaID))
        XCTAssertEqual(peerMaya.name, "Maya Sato")
        XCTAssertEqual(peerMaya.role, "Design Director")
        XCTAssertEqual(peerMaya.about, "Pre-migration person")
        XCTAssertEqual(try peerDB.personPhoto(mayaID), photoJPEG)
        XCTAssertEqual(try peerDB.personSpace(mayaID), PersonSpace(spaceID: spaceID, source: .explicit))
        // Referenced company, label, and space from v33 must also travel with the edited person (AC2).
        let peerCompany = try XCTUnwrap(peerDB.company(companyID))
        XCTAssertEqual(peerCompany.name, "Trellis")
        XCTAssertEqual(peerCompany.domains, ["trellis.example"])
        XCTAssertEqual(peerCompany.logo, companyLogo)
        XCTAssertEqual(try peerDB.labels().first { $0.id == labelID }?.name, "Advisor")
        let peerSpace = try XCTUnwrap(peerDB.space(spaceID))
        XCTAssertEqual(peerSpace.name, "Product")
        XCTAssertEqual(peerSpace.resources.first?.url, "https://linear.example/p")
    }

    // MARK: - Review Regression Tests (Round 1)

    @MainActor
    func testOwnerCardWithExplicitSpaceDoesNotLoopAcrossReconcileAndSync() async throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let context = ReconcileContext(
            now: now,
            timeZone: .gmt,
            firstLaunch: now.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        let dbA = try makeDB(clock: now)
        let dbB = try makeDB(clock: now)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let eventA = peopleEvent(
            "evt-a",
            now.addingTimeInterval(-3600),
            participants: [person("nora@personal.example", "Nora")],
            owner: ["nora@work.example"]
        )
        let eventB = peopleEvent(
            "evt-b",
            now.addingTimeInterval(-3600),
            participants: [person("owen@example.test", "Owen Park")],
            owner: ["nora@personal.example"]
        )
        _ = try await MeetingReconciler(source: MeetingTestSource([eventA]), database: dbA).reconcile(context)
        _ = try await MeetingReconciler(source: MeetingTestSource([eventB]), database: dbB).reconcile(context)

        // Assign ONLY an explicit space to the guest card for nora@personal.example on Mac A.
        let noraID = AppDatabase.personID(for: "nora@personal.example")
        let space = try dbA.createSpace(name: "Advisory", at: now)
        try dbA.setPersonSpace(space.id, person: noraID)

        try server.converge([storeA, storeB])

        // Reconcile and sync repeatedly on both Macs: card + space must remain stable without looping.
        for _ in 0..<3 {
            _ = try await MeetingReconciler(source: MeetingTestSource([eventA]), database: dbA).reconcile(context)
            _ = try await MeetingReconciler(source: MeetingTestSource([eventB]), database: dbB).reconcile(context)
            XCTAssertEqual(try dbA.personSpace(noraID), PersonSpace(spaceID: space.id, source: .explicit))
            XCTAssertEqual(try dbB.personSpace(noraID), PersonSpace(spaceID: space.id, source: .explicit))
            let extraUploads = try server.converge([storeA, storeB])
            XCTAssertEqual(extraUploads, 0)
        }
    }

    func testAutoCompaniesSharingWorkDomainConsolidateNonManualEmployees() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        for reversePull in [false, true] {
            let dbA = try makeDB(clock: t0)
            let dbB = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            // Each Mac independently creates a different employee of studio.example -> two auto companies with distinct UUIDs.
            let alice = try dbA.savePerson(email: "alice@studio.example", PersonChanges(name: "Alice"), at: t0).person
            let bob = try dbB.savePerson(email: "bob@studio.example", PersonChanges(name: "Bob"), at: t0).person
            XCTAssertNotEqual(alice.companyID, bob.companyID)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let aliceA = try XCTUnwrap(dbA.person(alice.id))
            let bobA = try XCTUnwrap(dbA.person(bob.id))
            let aliceB = try XCTUnwrap(dbB.person(alice.id))
            let bobB = try XCTUnwrap(dbB.person(bob.id))

            XCTAssertNotNil(aliceA.companyID)
            XCTAssertEqual(aliceA.companyID, bobA.companyID, "both employees must share one company on A (reverse=\(reversePull))")
            XCTAssertEqual(aliceB.companyID, bobB.companyID, "both employees must share one company on B (reverse=\(reversePull))")
            XCTAssertEqual(aliceA.companyID, aliceB.companyID)

            let companyA = try XCTUnwrap(aliceA.companyID.flatMap { try dbA.company($0) })
            let companyB = try XCTUnwrap(aliceB.companyID.flatMap { try dbB.company($0) })
            XCTAssertEqual(companyA.displayName, "studio.example")
            XCTAssertEqual(companyB.displayName, "studio.example")
            XCTAssertEqual(companyA.domains, ["studio.example"])
            XCTAssertEqual(companyB.domains, ["studio.example"])
        }
    }

    func testNamedCompanyDomainRemovalKeepsAutoLinkedEmployeesAcrossSync() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        // Create named company A (auto = 0) with domain studio.example and auto-link an employee.
        let companyA = try dbA.createCompany(name: "Studio Alpha", domains: ["studio.example"], at: t0)
        let emp = try dbA.savePerson(email: "claire@studio.example", PersonChanges(name: "Claire"), at: t0).person
        XCTAssertEqual(emp.companyID, companyA.id)
        XCTAssertFalse(emp.companyManual)

        // Remove studio.example from named company A and assign studio.example to company B.
        _ = try dbA.updateCompany(companyA.id, CompanyChanges(removeDomains: ["studio.example"]), at: t1)
        let companyB = try dbA.createCompany(name: "Studio Beta", domains: ["studio.example"], at: t1)
        // Also pin a manual employee to company A to verify manual links are never disturbed.
        let manualEmp = try dbA.savePerson(
            email: "morgan@studio.example",
            PersonChanges(name: "Morgan", company: .id(companyA.id)),
            at: t1
        ).person
        XCTAssertEqual(try dbA.person(emp.id)?.companyID, companyB.id, "AC12: non-manual employee follows domain owner")
        XCTAssertEqual(try dbA.person(manualEmp.id)?.companyID, companyA.id, "manual link stays untouched")

        // Sync both companies and employees to dbB: non-manual Claire follows studio.example (companyB),
        // manual Morgan stays in companyA, identically on both Macs.
        try server.converge([storeA, storeB])
        XCTAssertEqual(try dbB.company(companyB.id)?.domains, ["studio.example"])
        XCTAssertEqual(try dbB.person(emp.id)?.companyID, companyB.id)
        XCTAssertEqual(try dbA.person(emp.id)?.companyID, companyB.id)
        XCTAssertEqual(try dbB.person(manualEmp.id)?.companyID, companyA.id)
        XCTAssertEqual(try dbA.person(manualEmp.id)?.companyID, companyA.id)
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testConcurrentSpaceResourceURLTrailingSlashKeepsURLAndURLKeyConsistent() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let space = try dbA.createSpace(
            name: "Docs",
            resources: [SpaceResourceInput(url: "https://docs.example/a", title: "Doc A")],
            at: t0
        )
        let resourceID = try XCTUnwrap(space.resources.first?.id)
        try server.converge([storeA, storeB])

        // Mac A edits URL to /b at t1; Mac B later edits URL to /a/ (same urlKey as /a!) at t2 > t1.
        try dbA.updateSpace(
            space.id,
            SpaceChanges(resources: [.update(resourceID, SpaceResourceInput(url: "https://docs.example/b", title: "Doc A"))]),
            at: t1
        )
        try dbB.updateSpace(
            space.id,
            SpaceChanges(resources: [.update(resourceID, SpaceResourceInput(url: "https://docs.example/a/", title: "Doc A"))]),
            at: t2
        )

        try server.converge([storeA, storeB])

        // Winning URL is https://docs.example/a/ and its stored urlKey must match https://docs.example/a, not /b!
        XCTAssertEqual(try dbA.space(space.id)?.resources.first?.url, "https://docs.example/a/")
        XCTAssertEqual(try dbB.space(space.id)?.resources.first?.url, "https://docs.example/a/")
        let keyA = try dbA.writer.read { try String.fetchOne($0, sql: "SELECT urlKey FROM spaceResources WHERE id = ?", arguments: [resourceID.uuidString]) }
        let keyB = try dbB.writer.read { try String.fetchOne($0, sql: "SELECT urlKey FROM spaceResources WHERE id = ?", arguments: [resourceID.uuidString]) }
        XCTAssertEqual(keyA, "https://docs.example/a")
        XCTAssertEqual(keyB, "https://docs.example/a")

        // Removing by the displayed URL must find and remove the row cleanly.
        try dbA.updateSpace(space.id, SpaceChanges(resources: [.removeURL("https://docs.example/a/")]), at: t2.addingTimeInterval(60))
        XCTAssertTrue(try XCTUnwrap(dbA.space(space.id)).resources.isEmpty)
    }

    // MARK: - Disabled Tracking & Lifecycle Toggle Tests (AC4)

    private func syncItemsTriggerNames(in db: AppDatabase) throws -> [String] {
        try db.writer.read {
            try String.fetchAll(
                $0,
                sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%' ORDER BY name"
            )
        }
    }

    private func syncItemsRowCount(in db: AppDatabase) throws -> Int {
        try db.writer.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM syncItems") ?? 0
        }
    }

    @MainActor
    func testDisabledItemSyncLeavesZeroSyncItemsAndZeroTriggersAcrossAllEditsAndAgentHelper() async throws {
        XCTAssertFalse(ItemSync.enabled)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-disabled-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let db = try AppDatabase(url: url, syncClock: { t0 })
        XCTAssertFalse(db.isItemSyncTrackingEnabled)
        XCTAssertTrue(try syncItemsTriggerNames(in: db).isEmpty)
        XCTAssertEqual(try syncItemsRowCount(in: db), 0)

        // Direct edits across people, companies, labels, spaces, and owner emails.
        let label = try db.createLabel(name: "Core", icon: "star", color: "blue", at: t0)
        _ = try db.updateLabel(label.id, name: "Core Team", icon: "sparkles", color: "green", at: t1)

        let companyA = try db.createCompany(name: "Northwind", domains: ["northwind.example"], logo: pngImage(width: 16, height: 16), at: t0)
        _ = try db.updateCompany(companyA.id, CompanyChanges(description: "Updated desc", addDomains: ["nw.example"]), at: t1)
        let companyB = try db.createCompany(name: "TempCo", domains: ["tempco.example"], at: t0)
        _ = try db.mergeCompanies(into: companyA.id, from: companyB.id, at: t1)

        let space = try db.createSpace(
            name: "Product",
            description: "Main",
            resources: [SpaceResourceInput(url: "https://docs.example/spec", title: "Spec")],
            at: t0
        )
        let space2 = try db.createSpace(name: "Design", at: t0)
        try db.reorderSpaces(Array(try db.spaces().map(\.id).reversed()))
        _ = try db.updateSpace(space.id, SpaceChanges(description: "Main v2"), at: t1)

        let photo = try PersonPhoto.jpeg(pngImage(width: 16, height: 16))
        let maya = try db.savePerson(
            email: "maya@northwind.example",
            PersonChanges(name: "Maya Sato", label: .id(label.id), role: "Designer", company: .id(companyA.id), photo: .set(photo), space: .id(space.id)),
            at: t0
        ).person
        _ = try db.updatePerson(maya.id, PersonChanges(role: "Staff Designer", about: "Systems"), at: t1)
        try db.setPersonSpace(space2.id, person: maya.id)

        // Owner emails via calendar reconcile.
        let context = ReconcileContext(
            now: t1,
            timeZone: .gmt,
            firstLaunch: t0.addingTimeInterval(-86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )
        let event = peopleEvent(
            "evt-disabled",
            t0,
            participants: [person("liam@northwind.example", "Liam Chen")],
            owner: ["owner@northwind.example"]
        )
        _ = try await MeetingReconciler(source: MeetingTestSource([event]), database: db).reconcile(context)

        // Agent helper edits via AgentMeetingService.
        let suiteName = "test-item-sync-disabled-agent-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let calendars = CalendarModel(
            source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: defaults),
            clock: FakeCalendarClock(t1)
        )
        let service = AgentMeetingService(database: db, calendars: calendars)
        func agentCall(_ payload: [String: Any]) async throws -> [String: Any] {
            var request = payload
            request["protocol"] = AgentChannel.version
            request["migration"] = AppDatabase.latestMigration
            return try await service.respond(request)
        }
        _ = try await agentCall(["operation": "save_space", "name": "Ops", "description": "Operations"])
        _ = try await agentCall(["operation": "save_company", "name": "Harbor", "domains": ["harbor.example"]])
        _ = try await agentCall(["operation": "save_person", "email": "owen@harbor.example", "name": "Owen Park", "role": "Architect"])

        // Separate database handle (simulating another helper process opening the same file with sync disabled).
        let secondHandle = try AppDatabase(url: url, syncClock: { t1 })
        XCTAssertFalse(secondHandle.isItemSyncTrackingEnabled)
        _ = try secondHandle.updatePerson(maya.id, PersonChanges(about: "Edited from second handle"), at: t1)
        try secondHandle.deleteLabel(label.id)
        try secondHandle.deleteSpace(space2.id)

        // Repeated reopen with sync still disabled changes nothing and still creates zero triggers/rows.
        let thirdHandle = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
        XCTAssertFalse(thirdHandle.isItemSyncTrackingEnabled)
        XCTAssertTrue(try syncItemsTriggerNames(in: thirdHandle).isEmpty)
        XCTAssertEqual(try syncItemsRowCount(in: thirdHandle), 0)
        _ = try thirdHandle.updatePerson(maya.id, PersonChanges(role: "Principal Designer"), at: t1)

        XCTAssertTrue(try syncItemsTriggerNames(in: db).isEmpty)
        XCTAssertEqual(try syncItemsRowCount(in: db), 0)
    }

    func testDisabledItemSyncResourceAddRemove200CyclesDoesNotGrowSyncItems() throws {
        XCTAssertFalse(ItemSync.enabled)
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let db = try makeDB(clock: t0)
        XCTAssertTrue(try syncItemsTriggerNames(in: db).isEmpty)

        let space = try db.createSpace(name: "Cycle Space", at: t0)
        let company = try db.createCompany(name: "Cycle Co", domains: ["cycle-main.example"], at: t0)

        for i in 0..<200 {
            let at = t0.addingTimeInterval(Double(i))
            _ = try db.updateSpace(
                space.id,
                SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://cycle\(i).example/item", title: "Item \(i)"))]),
                at: at
            )
            let resourceID = try XCTUnwrap(try db.space(space.id)?.resources.first?.id)
            _ = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(resourceID)]), at: at)

            _ = try db.updateCompany(company.id, CompanyChanges(addDomains: ["dom\(i).example"]), at: at)
            _ = try db.updateCompany(company.id, CompanyChanges(removeDomains: ["dom\(i).example"]), at: at)
        }

        XCTAssertTrue(try syncItemsTriggerNames(in: db).isEmpty)
        XCTAssertEqual(try syncItemsRowCount(in: db), 0)
    }

    func testItemSyncToggleEnabledDisabledEnabledAcrossReopens() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-toggle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let peerDB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let peerStore = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()
        let aliceID: UUID

        // 1. Open with sync enabled -> triggers installed, edits tracked and converged.
        do {
            let db1 = try AppDatabase(url: url, syncClock: { t0 }, itemSyncEnabled: true)
            XCTAssertTrue(db1.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: db1)), AppDatabase.syncItemsTriggerNames)

            let alice = try db1.savePerson(
                email: "alice@toggle.example",
                PersonChanges(name: "Alice Park", role: "Engineer"),
                at: t0
            ).person
            aliceID = alice.id

            let store1 = ItemSyncStore(database: db1, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try server.converge([store1, peerStore])
            XCTAssertEqual(try peerDB.person(aliceID)?.role, "Engineer")
        }

        // 2. Reopen with sync disabled -> triggers and field stamps stay active once ever enabled,
        //    while ItemSyncStore(enabled: false) neither uploads nor applies remote changes.
        let bobID: UUID
        do {
            let db2 = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
            XCTAssertTrue(db2.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: db2)), AppDatabase.syncItemsTriggerNames)

            _ = try db2.updatePerson(aliceID, PersonChanges(role: "Staff Engineer"), at: t1)
            bobID = try db2.savePerson(email: "bob@toggle.example", PersonChanges(name: "Bob Reyes"), at: t1).person.id

            let aliceState = try XCTUnwrap(db2.syncItemState(kind: ItemSyncKind.person, id: aliceID.uuidString))
            XCTAssertTrue(aliceState.dirty)
            XCTAssertEqual(
                aliceState.fieldStamps["role"],
                .edited(updatedAt: AppDatabase.syncMicroseconds(t1), writer: "")
            )
            let bobState = try XCTUnwrap(db2.syncItemState(kind: ItemSyncKind.person, id: bobID.uuidString))
            XCTAssertTrue(bobState.dirty)

            let disabledStore = ItemSyncStore(database: db2, writer: "mac-a", accountHash: "acct-1", enabled: false)
            XCTAssertTrue(try disabledStore.dirtyItemKeys().isEmpty)
            XCTAssertTrue(try disabledStore.preparePendingUploads().isEmpty)
            XCTAssertNil(try disabledStore.prepareUpload(kind: ItemSyncKind.person, id: aliceID.uuidString))

            var remoteAlice = ItemRecord(
                kind: ItemSyncKind.person,
                id: aliceID.uuidString,
                version: ItemSyncVersion(revision: 9, writer: "mac-b")
            )
            remoteAlice.setField("name", value: .string("Remote Name Ignored"), at: AppDatabase.syncMicroseconds(t2), writer: "mac-b")
            let applyResult = try disabledStore.applyRemote(remoteAlice)
            XCTAssertFalse(applyResult.applied)
            XCTAssertFalse(applyResult.needsUpload)
            XCTAssertEqual(try db2.person(aliceID)?.name, "Alice Park")
        }

        // 3. Reopen with sync enabled again -> disabled-phase edits (including Bob) and new edits converge.
        do {
            let db3 = try AppDatabase(url: url, syncClock: { t2 }, itemSyncEnabled: true)
            XCTAssertTrue(db3.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: db3)), AppDatabase.syncItemsTriggerNames)

            _ = try db3.updatePerson(aliceID, PersonChanges(about: "Updated after re-enable"), at: t2)
            let carol = try db3.savePerson(email: "carol@toggle.example", PersonChanges(name: "Carol Vega"), at: t2).person

            let store3 = ItemSyncStore(database: db3, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let dirtyKeys = try store3.dirtyItemKeys()
            XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: aliceID.uuidString)))
            XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: bobID.uuidString)))
            XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: carol.id.uuidString)))

            try server.converge([store3, peerStore])

            let peerAlice = try XCTUnwrap(peerDB.person(aliceID))
            XCTAssertEqual(peerAlice.role, "Staff Engineer")
            XCTAssertEqual(peerAlice.about, "Updated after re-enable")
            XCTAssertEqual(try peerDB.person(bobID)?.name, "Bob Reyes")
            XCTAssertEqual(try peerDB.person(carol.id)?.name, "Carol Vega")
            XCTAssertEqual(try server.converge([store3, peerStore]), 0)
        }
    }

    func testIncompleteOrExtraTriggersRepairedOnDisabledReopenWithoutLosingEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-repair-triggers-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let peerDB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let peerStore = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try peerStore.activateAccount()
        let server = MemoryItemServer()

        let aliceID: UUID
        let companyID: UUID

        // 1. Enable once and converge initial records, then corrupt the trigger set (drop 2, add 1 stray).
        do {
            let db1 = try AppDatabase(url: url, syncClock: { t0 }, itemSyncEnabled: true)
            let store1 = ItemSyncStore(database: db1, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try store1.activateAccount()
            companyID = try db1.createCompany(name: "Repair Co", domains: ["repair.example"], at: t0).id
            aliceID = try db1.savePerson(email: "alice@repair.example", PersonChanges(name: "Alice", role: "v0"), at: t0).person.id
            try server.converge([store1, peerStore])

            try db1.writer.write { rawDB in
                try rawDB.execute(sql: "DROP TRIGGER syncItems_people_update")
                try rawDB.execute(sql: "DROP TRIGGER syncItems_companyDomains_insert")
                try rawDB.execute(sql: """
                    CREATE TRIGGER syncItems_stray_extra AFTER INSERT ON labels
                    BEGIN
                        SELECT 1;
                    END
                    """)
            }
        }

        // 2. Reopen with itemSyncEnabled == false -> triggers repaired cleanly in one transaction,
        //    edits on previously dropped trigger tables are tracked, exchange stays disabled.
        do {
            let dbOff = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
            XCTAssertTrue(dbOff.isItemSyncTrackingEnabled)
            let triggers = Set(try syncItemsTriggerNames(in: dbOff))
            XCTAssertEqual(triggers, AppDatabase.syncItemsTriggerNames)
            XCTAssertFalse(triggers.contains("syncItems_stray_extra"))

            _ = try dbOff.updatePerson(aliceID, PersonChanges(role: "Repaired Role"), at: t1)
            _ = try dbOff.updateCompany(companyID, CompanyChanges(addDomains: ["repaired-extra.example"]), at: t1)

            let aliceState = try XCTUnwrap(dbOff.syncItemState(kind: ItemSyncKind.person, id: aliceID.uuidString))
            XCTAssertTrue(aliceState.dirty)
            XCTAssertEqual(
                aliceState.fieldStamps["role"],
                .edited(updatedAt: AppDatabase.syncMicroseconds(t1), writer: "")
            )
            XCTAssertTrue(try XCTUnwrap(dbOff.syncItemState(kind: ItemSyncKind.company, id: companyID.uuidString)).dirty)

            let disabledStore = ItemSyncStore(database: dbOff, writer: "mac-a", accountHash: "acct-1", enabled: false)
            XCTAssertTrue(try disabledStore.preparePendingUploads().isEmpty)
        }

        // 3. Reopen with itemSyncEnabled == true -> both edits converge and repeat sync uploads nothing.
        do {
            let dbOn = try AppDatabase(url: url, syncClock: { t2 }, itemSyncEnabled: true)
            let storeOn = ItemSyncStore(database: dbOn, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeOn.activateAccount()
            try server.converge([storeOn, peerStore])

            XCTAssertEqual(try peerDB.person(aliceID)?.role, "Repaired Role")
            XCTAssertEqual(try peerDB.company(companyID)?.domains, ["repair.example", "repaired-extra.example"])
            XCTAssertEqual(try server.converge([storeOn, peerStore]), 0)
        }
    }

    @MainActor
    func testGapRescanUploadsItemsCreatedAndEditedWhileDisabledWithoutFurtherEdits() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-rescan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let photoJPEG = try PersonPhoto.jpeg(pngImage(width: 24, height: 24))

        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let aliceID: UUID
        let unaID: UUID
        let existingCompanyID: UUID
        let unaRevBeforeGap: Int64

        // 1. Both Macs start enabled; seed Alice, Una (will stay untouched), and ExistingCo, then converge.
        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA1 = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeA1.activateAccount()

            let existingCo = try dbA1.createCompany(name: "Existing Co", description: "Old desc", domains: ["existing.example"], at: t0)
            existingCompanyID = existingCo.id
            aliceID = try dbA1.savePerson(email: "alice@existing.example", PersonChanges(name: "Alice Park", role: "Engineer"), at: t0).person.id
            unaID = try dbA1.savePerson(email: "una@untouched.example", PersonChanges(name: "Una Lin", role: "Analyst"), at: t0).person.id

            try server.converge([storeA1, storeB])
            XCTAssertEqual(try dbB.person(aliceID)?.role, "Engineer")
            XCTAssertEqual(try dbB.person(unaID)?.role, "Analyst")
            unaRevBeforeGap = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)]?.version?.revision)
        }

        // 2. Reopen Mac A with sync disabled; create person, label, auto company, space, owner email,
        // and edit accepted Alice + ExistingCo without touching Una.
        let offLabelID: UUID
        let zedID: UUID
        let offSpaceID: UUID
        do {
            let dbAOff = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            XCTAssertTrue(dbAOff.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: dbAOff)), AppDatabase.syncItemsTriggerNames)

            _ = try dbAOff.updatePerson(aliceID, PersonChanges(role: "Principal Engineer"), at: t1)
            _ = try dbAOff.updateCompany(existingCompanyID, CompanyChanges(description: "Described while off"), at: t1)

            let offLabel = try dbAOff.createLabel(name: "Made While Off", icon: "star", color: "teal", at: t1)
            offLabelID = offLabel.id

            let zed = try dbAOff.savePerson(
                email: "zed@offnew.example",
                PersonChanges(name: "Zed Park", label: .id(offLabelID), role: "Founder", photo: .set(photoJPEG)),
                at: t1
            ).person
            zedID = zed.id
            XCTAssertNotNil(zed.companyID)

            let offSpace = try dbAOff.createSpace(
                name: "Off Space",
                description: "Created while off",
                resources: [SpaceResourceInput(url: "https://off.example/doc", title: "Off Doc")],
                at: t1
            )
            offSpaceID = offSpace.id

            let context = ReconcileContext(
                now: t1,
                timeZone: .gmt,
                firstLaunch: t0.addingTimeInterval(-86_400),
                lastReconcile: nil,
                startup: false,
                disabledIDs: []
            )
            let ownerEvent = peopleEvent(
                "evt-off-owner",
                t1,
                participants: [person("zed@offnew.example", "Zed Park")],
                owner: ["owner.off@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([ownerEvent]), database: dbAOff).reconcile(context)
        }

        // 3. Reopen Mac A with sync enabled again — NO new edits after re-enable!
        do {
            let dbA2 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let storeA2 = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeA2.activateAccount()

            // Prepare uploads once and verify untouched accepted Una is NOT uploaded at all.
            let initialOutgoing = try storeA2.preparePendingUploads()
            let uploadedKeys = Set(initialOutgoing.map { ItemSyncKey(kind: $0.kind, id: $0.id) })
            XCTAssertFalse(uploadedKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)),
                           "unchanged accepted record must never be re-uploaded after a tracking gap")
            for outgoing in initialOutgoing {
                let key = ItemSyncKey(kind: outgoing.kind, id: outgoing.id)
                server.records[key] = outgoing
                server.uploadCount += 1
                try storeA2.confirmUpload(outgoing)
            }
            try server.converge([storeA2, storeB])

            // Every item created or edited while off must arrive on Mac B.
            XCTAssertEqual(try dbB.person(aliceID)?.role, "Principal Engineer")
            XCTAssertEqual(try dbB.company(existingCompanyID)?.description, "Described while off")
            XCTAssertEqual(try dbB.labels().first { $0.id == offLabelID }?.name, "Made While Off")

            let zedB = try XCTUnwrap(dbB.person(zedID))
            XCTAssertEqual(zedB.name, "Zed Park")
            XCTAssertEqual(zedB.labelID, offLabelID)
            XCTAssertEqual(try dbB.personPhoto(zedID), photoJPEG)
            let autoCoB = try XCTUnwrap(zedB.companyID.flatMap { try dbB.company($0) })
            XCTAssertEqual(autoCoB.domains, ["offnew.example"])
            XCTAssertTrue(autoCoB.auto)

            let spaceB = try XCTUnwrap(dbB.space(offSpaceID))
            XCTAssertEqual(spaceB.name, "Off Space")
            XCTAssertEqual(spaceB.resources.first?.url, "https://off.example/doc")

            XCTAssertTrue(try dbB.ownerProfile().emails.contains("owner.off@own.example"))

            // Untouched accepted Una never bumped server revision, and a repeat sync uploads nothing.
            XCTAssertEqual(server.records[ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)]?.version?.revision, unaRevBeforeGap)
            XCTAssertEqual(try server.converge([storeA2, storeB]), 0)
        }
    }

    func testGapRescanDoesNotTouchOrUploadForeignAccountRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-foreign-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let serverAcct1 = MemoryItemServer()
        let serverAcct2 = MemoryItemServer()
        let dbBAcct2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBAcct2 = ItemSyncStore(database: dbBAcct2, writer: "mac-b", accountHash: "acct-2", enabled: true)
        try storeBAcct2.activateAccount()

        let foreignID: UUID
        let ownID: UUID
        let offID: UUID

        // 1. Sync foreignID under acct-1, then switch active account to acct-2 and sync ownID.
        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let store1 = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try store1.activateAccount()
            foreignID = try dbA1.savePerson(email: "maya@acct1.example", PersonChanges(name: "Maya One"), at: t0).person.id
            try serverAcct1.converge([store1])

            let store2 = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-2", enabled: true)
            try store2.activateAccount()
            ownID = try dbA1.savePerson(email: "liam@acct2.example", PersonChanges(name: "Liam Two"), at: t0).person.id
            try serverAcct2.converge([store2, storeBAcct2])
        }

        // 2. Disable sync, create a new person while off, then re-enable sync.
        do {
            let dbAOff = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            offID = try dbAOff.savePerson(email: "nora@acct2.example", PersonChanges(name: "Nora Off"), at: t1).person.id
        }

        do {
            let dbA2 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let foreignState = try XCTUnwrap(dbA2.syncItemState(kind: ItemSyncKind.person, id: foreignID.uuidString))
            XCTAssertEqual(foreignState.accountHash, "acct-1")
            XCTAssertFalse(foreignState.dirty, "gap rescan must not dirty rows belonging to a different account")

            let store2 = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-2", enabled: true)
            try store2.activateAccount()
            XCTAssertFalse(try store2.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.person, id: foreignID.uuidString)))

            try serverAcct2.converge([store2, storeBAcct2])
            XCTAssertEqual(try dbBAcct2.person(ownID)?.name, "Liam Two")
            XCTAssertEqual(try dbBAcct2.person(offID)?.name, "Nora Off")
            XCTAssertNil(try dbBAcct2.person(foreignID), "prior-account row must never leak into the active account after a gap")
        }
    }

    func testGapRescanAcrossTwoConsecutiveGapsAndRepeatedEnabledReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-twice-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let aliceID: UUID
        do {
            let dbA = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            aliceID = try dbA.savePerson(email: "alice@twice.example", PersonChanges(name: "Alice", role: "v0"), at: t0).person.id
            try server.converge([storeA, storeB])
        }

        // Gap 1 (including two disabled opens before re-enabling).
        let label1ID: UUID
        do {
            let dbOff1 = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            label1ID = try dbOff1.createLabel(name: "Gap One", at: t1).id
        }
        do {
            let dbOff2 = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            XCTAssertTrue(dbOff2.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: dbOff2)), AppDatabase.syncItemsTriggerNames)
        }
        do {
            let dbOn1 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let storeOn1 = ItemSyncStore(database: dbOn1, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeOn1.activateAccount()
            try server.converge([storeOn1, storeB])
            XCTAssertEqual(try dbB.labels().first { $0.id == label1ID }?.name, "Gap One")
        }

        // Repeated reopen with sync enabled (no gap in between): must NOT mark all items dirty again.
        do {
            let dbOnRepeat = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let dirtyCount = try dbOnRepeat.writer.read {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM syncItems WHERE dirty = 1") ?? 0
            }
            XCTAssertEqual(dirtyCount, 0, "reopening with sync still enabled must not run a second full rescan")

            // Leave an unconfirmed in-flight pendingUpload before Gap 2 to confirm it survives the gap.
            _ = try dbOnRepeat.updatePerson(aliceID, PersonChanges(role: "v1-inflight"), at: t2)
            let storeRepeat = ItemSyncStore(database: dbOnRepeat, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeRepeat.activateAccount()
            let pending = try XCTUnwrap(try storeRepeat.prepareUpload(kind: ItemSyncKind.person, id: aliceID.uuidString))
            XCTAssertEqual(pending.content.fields["role"]?.value, .string("v1-inflight"))
        }

        // Gap 2: disable, add a second label, re-enable -> both pendingUpload and Gap Two converge cleanly.
        let label2ID: UUID
        do {
            let dbOff3 = try AppDatabase(url: urlA, syncClock: { t3 }, itemSyncEnabled: false)
            label2ID = try dbOff3.createLabel(name: "Gap Two", at: t3).id
        }
        do {
            let dbOn2 = try AppDatabase(url: urlA, syncClock: { t3 }, itemSyncEnabled: true)
            let aliceState = try XCTUnwrap(dbOn2.syncItemState(kind: ItemSyncKind.person, id: aliceID.uuidString))
            XCTAssertNotNil(aliceState.baseline?.pendingUpload, "pendingUpload must survive an off/on tracking gap")

            let storeOn2 = ItemSyncStore(database: dbOn2, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeOn2.activateAccount()
            try server.converge([storeOn2, storeB])

            XCTAssertEqual(try dbB.labels().first { $0.id == label2ID }?.name, "Gap Two")
            XCTAssertEqual(try dbB.person(aliceID)?.role, "v1-inflight")
            XCTAssertEqual(try server.converge([storeOn2, storeB]), 0)
        }
    }

    // MARK: - Tracking Gap Across Account Switch & Sign-Out (U13)

    @MainActor
    func testGapAccountSwitchRebindsEditedForeignItemsOfAllKindsAndKeepsUnchangedForeignItemsIsolated() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-acct-all-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")
        let urlOwnerOnly = dir.appendingPathComponent("mac-owner-untouched.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let serverX = MemoryItemServer()
        let serverY = MemoryItemServer()
        let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
        try storeBY.activateAccount()

        let personEditedID: UUID
        let personUntouchedID: UUID
        let companyEditedID: UUID
        let companyUntouchedID: UUID
        let labelEditedID: UUID
        let labelUntouchedID: UUID
        let spaceEditedID: UUID
        let spaceUntouchedID: UUID

        // 1. Seed and accept two items of each kind + ownerEmails under acct-x, then switch active account to acct-y.
        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeX.activateAccount()

            personEditedID = try dbA1.savePerson(email: "alice@alpha.example", PersonChanges(name: "Alice", role: "v0"), at: t0).person.id
            personUntouchedID = try dbA1.savePerson(email: "una@alpha.example", PersonChanges(name: "Una", role: "v0"), at: t0).person.id
            companyEditedID = try dbA1.createCompany(name: "Alpha Co", description: "Old", domains: ["alpha-co.example"], at: t0).id
            companyUntouchedID = try dbA1.createCompany(name: "Still Co", description: "Keep", domains: ["still-co.example"], at: t0).id
            labelEditedID = try dbA1.createLabel(name: "VIP", icon: "star", color: "blue", at: t0).id
            labelUntouchedID = try dbA1.createLabel(name: "Archive", icon: "bookmark", color: "gray", at: t0).id
            spaceEditedID = try dbA1.createSpace(name: "Roadmap", description: "Old space", at: t0).id
            spaceUntouchedID = try dbA1.createSpace(name: "Quiet", description: "Keep space", at: t0).id

            let context = ReconcileContext(
                now: t0,
                timeZone: .gmt,
                firstLaunch: t0.addingTimeInterval(-86_400),
                lastReconcile: nil,
                startup: false,
                disabledIDs: []
            )
            let ownerEvt = peopleEvent(
                "evt-owner-x",
                t0,
                participants: [person("alice@alpha.example", "Alice")],
                owner: ["owner.x@own-x.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([ownerEvt]), database: dbA1).reconcile(context)

            try serverX.converge([storeX])

            let storeY = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()
        }

        // 2. Disable sync while acct-y is active; edit one item of each kind + add owner email; leave untouched items alone.
        do {
            let dbAOff = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            XCTAssertTrue(dbAOff.isItemSyncTrackingEnabled)
            XCTAssertEqual(Set(try syncItemsTriggerNames(in: dbAOff)), AppDatabase.syncItemsTriggerNames)

            _ = try dbAOff.updatePerson(personEditedID, PersonChanges(role: "Staff Lead"), at: t1)
            _ = try dbAOff.updateCompany(companyEditedID, CompanyChanges(description: "New desc"), at: t1)
            _ = try dbAOff.updateLabel(labelEditedID, color: "green", at: t1)
            _ = try dbAOff.updateSpace(spaceEditedID, SpaceChanges(description: "New space"), at: t1)

            let context = ReconcileContext(
                now: t1,
                timeZone: .gmt,
                firstLaunch: t0.addingTimeInterval(-86_400),
                lastReconcile: nil,
                startup: false,
                disabledIDs: []
            )
            let ownerEvt2 = peopleEvent(
                "evt-owner-y",
                t1,
                participants: [person("alice@alpha.example", "Alice")],
                owner: ["owner.y@own-y.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([ownerEvt2]), database: dbAOff).reconcile(context)
        }

        // 3. Re-enable sync under acct-y: edited items rebind and sync to Y; untouched items stay X and never reach Y.
        do {
            let dbA2 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()

            try serverY.converge([storeY, storeBY])

            XCTAssertEqual(try dbBY.person(personEditedID)?.role, "Staff Lead")
            XCTAssertEqual(try dbBY.company(companyEditedID)?.description, "New desc")
            XCTAssertEqual(try dbBY.labels().first { $0.id == labelEditedID }?.color, "green")
            XCTAssertEqual(try dbBY.space(spaceEditedID)?.description, "New space")
            XCTAssertTrue(try dbBY.ownerProfile().emails.contains("owner.y@own-y.example"))

            XCTAssertNil(try dbBY.person(personUntouchedID))
            XCTAssertNil(try dbBY.company(companyUntouchedID))
            XCTAssertNil(try dbBY.labels().first { $0.id == labelUntouchedID })
            XCTAssertNil(try dbBY.space(spaceUntouchedID))

            for (kind, id) in [
                (ItemSyncKind.person, personUntouchedID.uuidString),
                (ItemSyncKind.company, companyUntouchedID.uuidString),
                (ItemSyncKind.label, labelUntouchedID.uuidString),
                (ItemSyncKind.space, spaceUntouchedID.uuidString)
            ] {
                let state = try XCTUnwrap(dbA2.syncItemState(kind: kind, id: id))
                XCTAssertEqual(state.accountHash, "acct-x")
                XCTAssertFalse(state.dirty)
            }

            XCTAssertEqual(try serverY.converge([storeY, storeBY]), 0)
        }

        // 4. Verify untouched ownerEmails under acct-x does NOT leak into acct-y across a gap.
        let serverOwnerX = MemoryItemServer()
        let serverOwnerY = MemoryItemServer()
        let dbBOwnerY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBOwnerY = ItemSyncStore(database: dbBOwnerY, writer: "mac-b-oy", accountHash: "acct-y", enabled: true)
        try storeBOwnerY.activateAccount()
        do {
            let dbO1 = try AppDatabase(url: urlOwnerOnly, syncClock: { t0 }, itemSyncEnabled: true)
            let storeOX = ItemSyncStore(database: dbO1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeOX.activateAccount()
            let context = ReconcileContext(
                now: t0,
                timeZone: .gmt,
                firstLaunch: t0.addingTimeInterval(-86_400),
                lastReconcile: nil,
                startup: false,
                disabledIDs: []
            )
            let evt = peopleEvent("evt-ox", t0, participants: [person("guest@ox.example", "Guest")], owner: ["owner.only@x.example"])
            _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: dbO1).reconcile(context)
            try serverOwnerX.converge([storeOX])
            try dbO1.setActiveItemSyncAccount("acct-y")
        }
        do {
            _ = try AppDatabase(url: urlOwnerOnly, syncClock: { t1 }, itemSyncEnabled: false)
        }
        do {
            let dbO2 = try AppDatabase(url: urlOwnerOnly, syncClock: { t2 }, itemSyncEnabled: true)
            let ownerState = try XCTUnwrap(dbO2.syncItemState(kind: ItemSyncKind.ownerEmails, id: ItemSyncKind.ownerEmailsID))
            XCTAssertEqual(ownerState.accountHash, "acct-x")
            XCTAssertFalse(ownerState.dirty)
            let storeOY = ItemSyncStore(database: dbO2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeOY.activateAccount()
            try serverOwnerY.converge([storeOY, storeBOwnerY])
            XCTAssertFalse(try dbBOwnerY.ownerProfile().emails.contains("owner.only@x.example"))
        }
    }

    func testGapAccountSwitchDetectsChildRowEditsOnForeignItems() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-acct-child-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let newPhoto = try PersonPhoto.jpeg(pngImage(width: 24, height: 24))
        let newLogo = pngImage(width: 24, height: 24)

        let serverX = MemoryItemServer()
        let serverY = MemoryItemServer()
        let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
        try storeBY.activateAccount()

        let photoPersonID: UUID
        let spacePersonID: UUID
        let targetSpaceID: UUID
        let domainCompanyID: UUID
        let logoCompanyID: UUID
        let resourceSpaceID: UUID

        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeX.activateAccount()

            photoPersonID = try dbA1.savePerson(email: "photo@child.example", PersonChanges(name: "Photo Person"), at: t0).person.id
            spacePersonID = try dbA1.savePerson(email: "spaced@child.example", PersonChanges(name: "Spaced Person"), at: t0).person.id
            targetSpaceID = try dbA1.createSpace(name: "Assigned Space", at: t0).id
            domainCompanyID = try dbA1.createCompany(name: "Domain Co", domains: ["dom-old.example"], at: t0).id
            logoCompanyID = try dbA1.createCompany(name: "Logo Co", domains: ["logo-co.example"], at: t0).id
            resourceSpaceID = try dbA1.createSpace(
                name: "Resource Space",
                resources: [SpaceResourceInput(url: "https://old.example/doc", title: "Old")],
                at: t0
            ).id

            try serverX.converge([storeX])
            try dbA1.setActiveItemSyncAccount("acct-y")
        }

        // Edit ONLY child tables during the gap while acct-y is active.
        do {
            let dbAOff = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            try dbAOff.setPersonPhoto(photoPersonID, jpeg: newPhoto, at: t1)
            try dbAOff.setPersonSpace(targetSpaceID, person: spacePersonID)
            _ = try dbAOff.updateCompany(domainCompanyID, CompanyChanges(addDomains: ["dom-new.example"]), at: t1)
            _ = try dbAOff.updateCompany(logoCompanyID, CompanyChanges(logo: .set(newLogo)), at: t1)
            _ = try dbAOff.updateSpace(
                resourceSpaceID,
                SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://new.example/spec", title: "Spec"))]),
                at: t1
            )
        }

        do {
            let dbA2 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()

            try serverY.converge([storeY, storeBY])

            XCTAssertEqual(try dbBY.personPhoto(photoPersonID), newPhoto)
            XCTAssertEqual(try dbBY.personSpace(spacePersonID), PersonSpace(spaceID: targetSpaceID, source: .explicit))
            XCTAssertEqual(try dbBY.company(domainCompanyID)?.domains, ["dom-old.example", "dom-new.example"])
            XCTAssertEqual(try dbBY.company(logoCompanyID)?.logo, newLogo)
            let resURLs = try XCTUnwrap(try dbBY.space(resourceSpaceID)?.resources.map(\.url))
            XCTAssertTrue(resURLs.contains("https://new.example/spec"))

            XCTAssertEqual(try serverY.converge([storeY, storeBY]), 0)
        }
    }

    func testGapSignOutDuringGapPreservesEditsForReturnToXAndForSwitchToY() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for signInAsY in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-signout-\(signInAsY)-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let urlA = dir.appendingPathComponent("mac-a.sqlite")

            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()
            let dbBX = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeBX = ItemSyncStore(database: dbBX, writer: "mac-b-x", accountHash: "acct-x", enabled: true)
            try storeBX.activateAccount()
            let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
            try storeBY.activateAccount()

            let aliceID: UUID
            let unaID: UUID
            let bobID: UUID
            let unaRevBefore: Int64

            do {
                let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
                let storeX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeX.activateAccount()
                aliceID = try dbA1.savePerson(email: "alice@signout.example", PersonChanges(name: "Alice", role: "v0"), at: t0).person.id
                unaID = try dbA1.savePerson(email: "una@signout.example", PersonChanges(name: "Una", role: "v0"), at: t0).person.id
                try serverX.converge([storeX, storeBX])
                unaRevBefore = try XCTUnwrap(serverX.records[ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)]?.version?.revision)
            }

            // Disable sync, sign out while disabled, edit existing acct-x Alice and create new unbound Bob.
            do {
                let dbAOff = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
                try dbAOff.setActiveItemSyncAccount(nil)
                _ = try dbAOff.updatePerson(aliceID, PersonChanges(role: "Edited while signed out"), at: t1)
                bobID = try dbAOff.savePerson(email: "bob@signout.example", PersonChanges(name: "Bob Signed Out"), at: t1).person.id
            }

            // Re-enable while STILL signed out: acct-x rows keep accountHash = acct-x (Alice dirty with stamp);
            // newly created Bob is unbound (accountHash = "") and dirty.
            do {
                let dbASignedOut = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: true)
                let aliceState = try XCTUnwrap(dbASignedOut.syncItemState(kind: ItemSyncKind.person, id: aliceID.uuidString))
                let unaState = try XCTUnwrap(dbASignedOut.syncItemState(kind: ItemSyncKind.person, id: unaID.uuidString))
                let bobState = try XCTUnwrap(dbASignedOut.syncItemState(kind: ItemSyncKind.person, id: bobID.uuidString))
                XCTAssertEqual(aliceState.accountHash, "acct-x")
                XCTAssertTrue(aliceState.dirty)
                XCTAssertEqual(
                    aliceState.fieldStamps["role"],
                    .edited(updatedAt: AppDatabase.syncMicroseconds(t1), writer: "")
                )
                XCTAssertEqual(unaState.accountHash, "acct-x")
                XCTAssertFalse(unaState.dirty)
                XCTAssertEqual(bobState.accountHash, "")
                XCTAssertTrue(bobState.dirty)

                if signInAsY {
                    let storeY = ItemSyncStore(database: dbASignedOut, writer: "mac-a", accountHash: "acct-y", enabled: true)
                    try storeY.activateAccount()
                    try serverY.converge([storeY, storeBY])
                    // New unbound record uploads to Y; prior acct-x records (untouched Una and pre-switch Alice) do not leak to Y (U13).
                    XCTAssertEqual(try dbBY.person(bobID)?.name, "Bob Signed Out")
                    XCTAssertNil(try dbBY.person(unaID), "unchanged acct-x row must not leak into acct-y")
                    XCTAssertNil(try dbBY.person(aliceID), "acct-x edit made before signing into acct-y must not leak into acct-y")
                    XCTAssertEqual(try serverY.converge([storeY, storeBY]), 0)

                    // Returning to X still delivers Alice's signed-out edit without loss.
                    let storeX = ItemSyncStore(database: dbASignedOut, writer: "mac-a", accountHash: "acct-x", enabled: true)
                    try storeX.activateAccount()
                    try serverX.converge([storeX, storeBX])
                    XCTAssertEqual(try dbBX.person(aliceID)?.role, "Edited while signed out")
                    XCTAssertEqual(serverX.records[ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)]?.version?.revision, unaRevBefore)
                    XCTAssertEqual(try serverX.converge([storeX, storeBX]), 0)
                } else {
                    let storeX = ItemSyncStore(database: dbASignedOut, writer: "mac-a", accountHash: "acct-x", enabled: true)
                    try storeX.activateAccount()
                    try serverX.converge([storeX, storeBX])
                    XCTAssertEqual(try dbBX.person(aliceID)?.role, "Edited while signed out")
                    XCTAssertEqual(try dbBX.person(bobID)?.name, "Bob Signed Out")
                    XCTAssertEqual(serverX.records[ItemSyncKey(kind: ItemSyncKind.person, id: unaID.uuidString)]?.version?.revision, unaRevBefore)
                    XCTAssertEqual(try serverX.converge([storeX, storeBX]), 0)
                }
            }
        }
    }

    func testGapForeignQueuedAndPendingUploadItemsWithAndWithoutGapEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-foreign-queued-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")
        let urlSame = dir.appendingPathComponent("mac-a-same.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let serverX = MemoryItemServer()
        let serverY = MemoryItemServer()
        let dbBX = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBX = ItemSyncStore(database: dbBX, writer: "mac-b-x", accountHash: "acct-x", enabled: true)
        try storeBX.activateAccount()
        let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
        try storeBY.activateAccount()

        let queuedNoGapID: UUID
        let queuedWithGapID: UUID
        let pendingNoGapID: UUID
        let pendingWithGapID: UUID

        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeX.activateAccount()

            queuedNoGapID = try dbA1.savePerson(email: "q-no@queue.example", PersonChanges(name: "Q No", role: "v0"), at: t0).person.id
            queuedWithGapID = try dbA1.savePerson(email: "q-yes@queue.example", PersonChanges(name: "Q Yes", role: "v0"), at: t0).person.id
            pendingNoGapID = try dbA1.savePerson(email: "p-no@queue.example", PersonChanges(name: "P No", role: "v0"), at: t0).person.id
            pendingWithGapID = try dbA1.savePerson(email: "p-yes@queue.example", PersonChanges(name: "P Yes", role: "v0"), at: t0).person.id
            try serverX.converge([storeX, storeBX])

            // Queue edits under acct-x before switching to acct-y.
            _ = try dbA1.updatePerson(queuedNoGapID, PersonChanges(role: "v1-queued"), at: t1)
            _ = try dbA1.updatePerson(queuedWithGapID, PersonChanges(role: "v1-queued"), at: t1)
            _ = try dbA1.updatePerson(pendingNoGapID, PersonChanges(role: "v1-pending"), at: t1)
            _ = try dbA1.updatePerson(pendingWithGapID, PersonChanges(role: "v1-pending"), at: t1)

            // Put the two pending items into in-flight pendingUpload (unconfirmed).
            XCTAssertNotNil(try storeX.prepareUpload(kind: ItemSyncKind.person, id: pendingNoGapID.uuidString))
            XCTAssertNotNil(try storeX.prepareUpload(kind: ItemSyncKind.person, id: pendingWithGapID.uuidString))

            try dbA1.setActiveItemSyncAccount("acct-y")
        }

        // Disable sync under acct-y; edit one queued and one pending item while acct-y is active.
        do {
            let dbAOff = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: false)
            _ = try dbAOff.updatePerson(queuedWithGapID, PersonChanges(about: "Edited under Y while off"), at: t2)
            _ = try dbAOff.updatePerson(pendingWithGapID, PersonChanges(about: "Edited under Y while off"), at: t2)
        }

        // Re-enable under acct-y: unedited acct-x queued/pending items never leak to Y and keep pendingUpload
        // intact for X; items edited AFTER switching to acct-y rebind and deliver to Y without losing any field.
        do {
            let dbA2 = try AppDatabase(url: urlA, syncClock: { t3 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()
            try serverY.converge([storeY, storeBY])

            XCTAssertNil(try dbBY.person(queuedNoGapID), "unedited queued acct-x item must not leak into acct-y")
            XCTAssertNil(try dbBY.person(pendingNoGapID), "unedited pendingUpload acct-x item must not leak into acct-y")
            XCTAssertNotNil(try dbA2.syncItemState(kind: ItemSyncKind.person, id: pendingNoGapID.uuidString)?.baseline?.pendingUpload)

            XCTAssertEqual(try dbBY.person(queuedWithGapID)?.role, "v1-queued")
            XCTAssertEqual(try dbBY.person(queuedWithGapID)?.about, "Edited under Y while off")
            XCTAssertEqual(try dbBY.person(pendingWithGapID)?.role, "v1-pending")
            XCTAssertEqual(try dbBY.person(pendingWithGapID)?.about, "Edited under Y while off")
            XCTAssertEqual(try serverY.converge([storeY, storeBY]), 0)

            // Returning to acct-x delivers unedited queued and pendingUpload items with zero loss.
            let storeX = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeX.activateAccount()
            try serverX.converge([storeX, storeBX])

            XCTAssertEqual(try dbBX.person(queuedNoGapID)?.role, "v1-queued")
            XCTAssertEqual(try dbBX.person(pendingNoGapID)?.role, "v1-pending")
            XCTAssertEqual(try serverX.converge([storeX, storeBX]), 0)
        }

        // Same-account pendingUpload edited while disabled: preserves pendingUpload unchanged first, then sends edit.
        let serverSame = MemoryItemServer()
        let dbBSame = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBSame = ItemSyncStore(database: dbBSame, writer: "mac-b-same", accountHash: "acct-x", enabled: true)
        try storeBSame.activateAccount()
        let samePendingID: UUID
        do {
            let db1 = try AppDatabase(url: urlSame, syncClock: { t0 }, itemSyncEnabled: true)
            let store1 = ItemSyncStore(database: db1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try store1.activateAccount()
            samePendingID = try db1.savePerson(email: "same-pending@queue.example", PersonChanges(name: "Same", role: "v0"), at: t0).person.id
            try serverSame.converge([store1, storeBSame])
            _ = try db1.updatePerson(samePendingID, PersonChanges(role: "v1-inflight"), at: t1)
            let prepared = try XCTUnwrap(try store1.prepareUpload(kind: ItemSyncKind.person, id: samePendingID.uuidString))
            XCTAssertEqual(prepared.content.fields["role"]?.value, .string("v1-inflight"))
        }
        do {
            let dbOff = try AppDatabase(url: urlSame, syncClock: { t2 }, itemSyncEnabled: false)
            _ = try dbOff.updatePerson(samePendingID, PersonChanges(about: "Edited while off"), at: t2)
            let state = try XCTUnwrap(dbOff.syncItemState(kind: ItemSyncKind.person, id: samePendingID.uuidString))
            XCTAssertNotNil(state.baseline?.pendingUpload)
            XCTAssertEqual(state.fieldStamps["about"], .edited(updatedAt: AppDatabase.syncMicroseconds(t2), writer: ""))
        }
        do {
            let dbOn = try AppDatabase(url: urlSame, syncClock: { t3 }, itemSyncEnabled: true)
            let storeOn = ItemSyncStore(database: dbOn, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeOn.activateAccount()
            let retry = try XCTUnwrap(try storeOn.prepareUpload(kind: ItemSyncKind.person, id: samePendingID.uuidString))
            XCTAssertEqual(retry.content.fields["role"]?.value, .string("v1-inflight"))
            XCTAssertEqual(retry.content.fields["about"]?.value, .string(""), "unconfirmed pendingUpload must be re-sent unchanged first")

            try serverSame.converge([storeOn, storeBSame])
            XCTAssertEqual(try dbBSame.person(samePendingID)?.role, "v1-inflight")
            XCTAssertEqual(try dbBSame.person(samePendingID)?.about, "Edited while off")
            XCTAssertEqual(try serverSame.converge([storeOn, storeBSame]), 0)
        }
    }

    func testGapAccountSwitchAcrossTwoConsecutiveGapsIsIdempotent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-gap-acct-twice-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let serverX = MemoryItemServer()
        let serverY = MemoryItemServer()
        let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
        try storeBY.activateAccount()

        let aliceID: UUID
        let bobID: UUID
        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeX.activateAccount()
            aliceID = try dbA1.savePerson(email: "alice@two-acct.example", PersonChanges(name: "Alice", role: "v0"), at: t0).person.id
            bobID = try dbA1.savePerson(email: "bob@two-acct.example", PersonChanges(name: "Bob", role: "v0"), at: t0).person.id
            try serverX.converge([storeX])
            try dbA1.setActiveItemSyncAccount("acct-y")
        }

        // Gap 1: edit Alice only.
        do {
            let dbOff1 = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            _ = try dbOff1.updatePerson(aliceID, PersonChanges(role: "v1-y"), at: t1)
        }
        do {
            let dbOn1 = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbOn1, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()
            try serverY.converge([storeY, storeBY])
            XCTAssertEqual(try dbBY.person(aliceID)?.role, "v1-y")
            XCTAssertNil(try dbBY.person(bobID))
        }

        // Gap 2: edit Bob (still bound to acct-x!) and edit Alice (now bound to acct-y).
        do {
            let dbOff2 = try AppDatabase(url: urlA, syncClock: { t2 }, itemSyncEnabled: false)
            _ = try dbOff2.updatePerson(bobID, PersonChanges(role: "v2-bob-y"), at: t2)
            _ = try dbOff2.updatePerson(aliceID, PersonChanges(about: "v2-alice-y"), at: t2)
        }
        do {
            let dbOn2 = try AppDatabase(url: urlA, syncClock: { t3 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbOn2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()
            try serverY.converge([storeY, storeBY])
            XCTAssertEqual(try dbBY.person(bobID)?.role, "v2-bob-y")
            XCTAssertEqual(try dbBY.person(aliceID)?.about, "v2-alice-y")
            XCTAssertEqual(try serverY.converge([storeY, storeBY]), 0)
        }
    }

    func testDisableAndReenableAfterAutoCompanyConsolidationDoesNotLeakUnchangedForeignPerson() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-auto-no-leak-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")
        let urlB = dir.appendingPathComponent("mac-b.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let serverX = MemoryItemServer()
        let annID: UUID
        let bobID: UUID

        // 1. Two Macs on acct-x independently create employees of the same work domain;
        //    auto-company consolidation updates one Mac's person.companyID to match the winning company.
        do {
            let dbA = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: urlB, syncClock: { t0 }, itemSyncEnabled: true)
            let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
            let storeBX = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-x", enabled: true)
            try storeAX.activateAccount()
            try storeBX.activateAccount()

            annID = try dbA.savePerson(email: "ann@samedomain.example", PersonChanges(name: "Ann"), at: t0).person.id
            bobID = try dbB.savePerson(email: "bob@samedomain.example", PersonChanges(name: "Bob"), at: t0).person.id
            try serverX.converge([storeAX, storeBX])

            // Switch BOTH Macs to acct-y so whichever Mac had its auto company consolidated is tested.
            try dbA.setActiveItemSyncAccount("acct-y")
            try dbB.setActiveItemSyncAccount("acct-y")
        }

        // 2. Disable and re-enable on both Macs with ZERO edits; neither Mac may leak unchanged X people into Y.
        for (label, url) in [("mac-a", urlA), ("mac-b", urlB)] {
            do {
                _ = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
            }
            let serverY = MemoryItemServer()
            let dbBY = try AppDatabase(url: nil, syncClock: { t2 }, itemSyncEnabled: true)
            let storeBY = ItemSyncStore(database: dbBY, writer: "mac-peer-y", accountHash: "acct-y", enabled: true)
            try storeBY.activateAccount()

            let dbOn = try AppDatabase(url: url, syncClock: { t2 }, itemSyncEnabled: true)
            let storeY = ItemSyncStore(database: dbOn, writer: label, accountHash: "acct-y", enabled: true)
            try storeY.activateAccount()

            try serverY.converge([storeY, storeBY])
            XCTAssertNil(try dbBY.person(annID), "\(label): unchanged acct-x person Ann must not leak to acct-y")
            XCTAssertNil(try dbBY.person(bobID), "\(label): unchanged acct-x person Bob must not leak to acct-y")
            XCTAssertEqual(serverY.uploadCount, 0, "\(label): no records should upload to acct-y without edits")
        }
    }

    func testEditWhileDisabledSurvivesPullBeforePushOnReturnToPreviousAccount() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-xyx-pull-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urlA = dir.appendingPathComponent("mac-a.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")
        let t4 = calendarDate("2026-11-18T14:20:00Z")

        let serverX = MemoryItemServer()
        let serverY = MemoryItemServer()
        let dbBX = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBX = ItemSyncStore(database: dbBX, writer: "mac-b-x", accountHash: "acct-x", enabled: true)
        try storeBX.activateAccount()
        let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeBY = ItemSyncStore(database: dbBY, writer: "mac-b-y", accountHash: "acct-y", enabled: true)
        try storeBY.activateAccount()

        let personID: UUID

        // 1. Seed P0 on acct-x and converge to BX.
        do {
            let dbA1 = try AppDatabase(url: urlA, syncClock: { t0 }, itemSyncEnabled: true)
            let storeAX = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAX.activateAccount()
            personID = try dbA1.savePerson(
                email: "p0@xyx.example",
                PersonChanges(name: "Acc Person 0", role: "Role 0", about: "About 0"),
                at: t0
            ).person.id
            try serverX.converge([storeAX, storeBX])
            try dbA1.setActiveItemSyncAccount("acct-y")
        }

        // 2. While disabled under acct-y, edit role; re-enable and sync to BY.
        do {
            let dbOff1 = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: false)
            _ = try dbOff1.updatePerson(personID, PersonChanges(role: "Role edited while off 1"), at: t1)
        }
        do {
            let dbOnY = try AppDatabase(url: urlA, syncClock: { t1 }, itemSyncEnabled: true)
            let storeAY = ItemSyncStore(database: dbOnY, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY.activateAccount()
            try serverY.converge([storeAY, storeBY])
            XCTAssertEqual(try dbBY.person(personID)?.role, "Role edited while off 1")
            try dbOnY.setActiveItemSyncAccount("acct-x")
        }

        // 3. Meanwhile BX edits name on acct-x and pushes to serverX.
        _ = try dbBX.updatePerson(personID, PersonChanges(name: "Name edited on BX"), at: t2)
        try serverX.push(from: storeBX)

        // 4. While disabled back on acct-x, Mac A edits about at t3 > t2 > t0.
        do {
            let dbOff2 = try AppDatabase(url: urlA, syncClock: { t3 }, itemSyncEnabled: false)
            _ = try dbOff2.updatePerson(personID, PersonChanges(about: "About edited while off 2"), at: t3)
        }

        // 5. Re-enable on acct-x and PULL from serverX BEFORE pushing:
        //    the per-field edit timestamp from step 4 must preserve `about` and merge BX's `name`.
        do {
            let dbOnX = try AppDatabase(url: urlA, syncClock: { t4 }, itemSyncEnabled: true)
            let storeAX2 = ItemSyncStore(database: dbOnX, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAX2.activateAccount()

            _ = try serverX.pull(into: storeAX2)
            XCTAssertEqual(try dbOnX.person(personID)?.about, "About edited while off 2", "pull-before-push must not lose edit made while disabled")
            XCTAssertEqual(try dbOnX.person(personID)?.name, "Name edited on BX")

            try serverX.converge([storeAX2, storeBX])
            XCTAssertEqual(try dbBX.person(personID)?.about, "About edited while off 2")
            XCTAssertEqual(try dbBX.person(personID)?.name, "Name edited on BX")
            XCTAssertEqual(try serverX.converge([storeAX2, storeBX]), 0)
        }
    }

    @MainActor
    func testAC4BenchmarkReconcileLabelsAndSpaces100Meetings() async throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let context = ReconcileContext(
            now: now,
            timeZone: .gmt,
            firstLaunch: now.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )
        let events: [CalendarEvent] = (0..<100).map { i in
            let start = now.addingTimeInterval(-Double((i + 1) * 3600))
            let participants = (0..<5).map { j in
                let idx = (i * 5 + j) % 250
                return person("guest\(idx)@org\(idx % 40).example", "Guest \(idx)")
            }
            return peopleEvent("bench-evt-\(i)", start, participants: participants, owner: ["owner@bench.example"])
        }

        func median(_ samples: [Double]) -> Double {
            let s = samples.sorted()
            return s[s.count / 2]
        }

        func runBenchmark(itemSyncEnabled: Bool, seedExistingPeople: Int) async throws -> (firstReconcileMs: Double, repeatReconcileMs: Double, labelsMs: Double, spacesMs: Double) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bench-sync-\(itemSyncEnabled)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("bench.sqlite")

            let db = try AppDatabase(url: url, syncClock: { now }, itemSyncEnabled: itemSyncEnabled)
            if seedExistingPeople > 0 {
                let stamp = AppDatabase.timestamp(now)
                try await db.writer.write { rawDB in
                    for i in 0..<seedExistingPeople {
                        let email = "seed\(i)@seedorg\(i % 200).example"
                        let pid = AppDatabase.personID(for: email).uuidString
                        try rawDB.execute(
                            sql: "INSERT OR IGNORE INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                            arguments: [pid, email, "Seed \(i)", stamp, stamp]
                        )
                    }
                    try AppDatabase.linkCompanies(in: rawDB, at: now)
                }
            }

            let reconciler = MeetingReconciler(source: MeetingTestSource(events), database: db)
            let t0 = ContinuousClock.now
            _ = try await reconciler.reconcile(context)
            let firstDur = ContinuousClock.now - t0
            let firstMs = Double(firstDur.components.seconds) * 1000.0 + Double(firstDur.components.attoseconds) / 1e15

            var repeatSamples: [Double] = []
            for _ in 0..<5 {
                let rStart = ContinuousClock.now
                _ = try await reconciler.reconcile(context)
                let dur = ContinuousClock.now - rStart
                repeatSamples.append(Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15)
            }

            let labelStart = ContinuousClock.now
            let label = try db.createLabel(name: "BenchLabel", icon: "star", color: "blue", at: now)
            for i in 0..<25 {
                _ = try db.updateLabel(label.id, name: "BenchLabel \(i)", color: i.isMultiple(of: 2) ? "green" : "blue", at: now.addingTimeInterval(Double(i)))
            }
            let labelDur = ContinuousClock.now - labelStart
            let labelsMs = Double(labelDur.components.seconds) * 1000.0 + Double(labelDur.components.attoseconds) / 1e15

            let spaceStart = ContinuousClock.now
            let space = try db.createSpace(name: "BenchSpace", description: "Bench", at: now)
            let samplePerson = try XCTUnwrap(db.person(email: "guest0@org0.example"))
            for i in 0..<25 {
                let at = now.addingTimeInterval(Double(i))
                _ = try db.updateSpace(
                    space.id,
                    SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://bench\(i).example/doc", title: "Doc \(i)"))]),
                    at: at
                )
                try db.setPersonSpace(i.isMultiple(of: 2) ? space.id : nil, person: samplePerson.id)
                let resID = try XCTUnwrap(try db.space(space.id)?.resources.first?.id)
                _ = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(resID)]), at: at)
            }
            let spaceDur = ContinuousClock.now - spaceStart
            let spacesMs = Double(spaceDur.components.seconds) * 1000.0 + Double(spaceDur.components.attoseconds) / 1e15

            return (firstMs, median(repeatSamples), labelsMs, spacesMs)
        }

        var offFirst: [Double] = [], onFirst: [Double] = []
        var offRepeat: [Double] = [], onRepeat: [Double] = []
        var offLabels: [Double] = [], onLabels: [Double] = []
        var offSpaces: [Double] = [], onSpaces: [Double] = []

        for round in 0..<5 {
            if round.isMultiple(of: 2) {
                let a = try await runBenchmark(itemSyncEnabled: false, seedExistingPeople: 500)
                let b = try await runBenchmark(itemSyncEnabled: true, seedExistingPeople: 500)
                offFirst.append(a.firstReconcileMs); onFirst.append(b.firstReconcileMs)
                offRepeat.append(a.repeatReconcileMs); onRepeat.append(b.repeatReconcileMs)
                offLabels.append(a.labelsMs); onLabels.append(b.labelsMs)
                offSpaces.append(a.spacesMs); onSpaces.append(b.spacesMs)
            } else {
                let b = try await runBenchmark(itemSyncEnabled: true, seedExistingPeople: 500)
                let a = try await runBenchmark(itemSyncEnabled: false, seedExistingPeople: 500)
                offFirst.append(a.firstReconcileMs); onFirst.append(b.firstReconcileMs)
                offRepeat.append(a.repeatReconcileMs); onRepeat.append(b.repeatReconcileMs)
                offLabels.append(a.labelsMs); onLabels.append(b.labelsMs)
                offSpaces.append(a.spacesMs); onSpaces.append(b.spacesMs)
            }
        }

        let summary = String(
            format: "AC4_BENCH firstReconcile(off=%.2fms on=%.2fms ratio=%.2fx) repeatReconcile(off=%.2fms on=%.2fms ratio=%.2fx) labels25(off=%.2fms on=%.2fms ratio=%.2fx) spaces25(off=%.2fms on=%.2fms ratio=%.2fx)",
            median(offFirst), median(onFirst), median(onFirst) / max(0.01, median(offFirst)),
            median(offRepeat), median(onRepeat), median(onRepeat) / max(0.01, median(offRepeat)),
            median(offLabels), median(onLabels), median(onLabels) / max(0.01, median(offLabels)),
            median(offSpaces), median(onSpaces), median(onSpaces) / max(0.01, median(offSpaces))
        )
        print(summary)
        XCTAssertTrue(median(onRepeat) > 0)
    }

    // MARK: - AC1: No empty unnamed companies after sync + deterministic randomized fuzz (seed 95863 + extra seeds)

    @MainActor
    func testAC1AutoCompanyConflictLeavesNoEmptyUnnamedCompanyAndFuzzConverges() async throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let context = ReconcileContext(
            now: now,
            timeZone: .gmt,
            firstLaunch: now.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        // 1. Minimal 2-action repro across both delivery orders:
        //    Mac A adds a person manually; Mac B receives a colleague on the same work domain from calendar.
        for reversePull in [false, true] {
            let dbA = try makeDB(clock: now)
            let dbB = try makeDB(clock: now)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            let alice = try dbA.savePerson(email: "alice@quartz.example", PersonChanges(name: "Alice Park"), at: now).person
            let evtB = peopleEvent(
                "evt-quartz",
                now.addingTimeInterval(-3600),
                participants: [person("bob@quartz.example", "Bob Reyes")],
                owner: ["nora@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([evtB]), database: dbB).reconcile(context)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let companiesA = try dbA.companies()
            let companiesB = try dbB.companies()
            XCTAssertEqual(companiesA.count, 1, "reverse=\(reversePull)")
            XCTAssertEqual(companiesB.count, 1, "reverse=\(reversePull)")
            XCTAssertFalse(companiesA.contains { $0.name.isEmpty && $0.domains.isEmpty }, "empty unnamed company on A")
            XCTAssertFalse(companiesB.contains { $0.name.isEmpty && $0.domains.isEmpty }, "empty unnamed company on B")
            XCTAssertEqual(companiesA, companiesB, "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, companiesA[0].id)
            XCTAssertEqual(try dbB.person(email: "bob@quartz.example")?.companyID, companiesB[0].id)
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }

        // 2. Deterministic randomized two-database fuzz across seed 95863 plus additional seeds.
        struct SplitMix64: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
            mutating func bool() -> Bool { (next() & 1) == 1 }
        }

        let seeds: [UInt64] = [95863, 104729, 202701, 314159, 777777]
        let emailPool = [
            "ana@lumen.example", "ben@lumen.example", "cora@lumen.example",
            "dan@harbor.example", "eva@harbor.example",
            "finn@birch.example", "someone.fictional@gmail.com"
        ]

        for seed in seeds {
            var rng = SplitMix64(state: seed)
            for trial in 0..<5 {
                let clockA = ClockBox(now)
                let clockB = ClockBox(now)
                let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
                let dbB = try AppDatabase(url: nil, syncClock: { clockB.now }, itemSyncEnabled: true)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                try storeA.activateAccount()
                try storeB.activateAccount()
                let server = MemoryItemServer()

                let spaceA = try dbA.createSpace(
                    name: "Shared-\(seed)-\(trial)",
                    resources: [SpaceResourceInput(url: "https://docs.example/base", title: "Base")],
                    at: now
                )
                try server.converge([storeA, storeB])

                for step in 1...18 {
                    let at = now.addingTimeInterval(Double(step * 10 + rng.int(5)))
                    let useA = rng.bool()
                    let db = useA ? dbA : dbB
                    if useA { clockA.now = at } else { clockB.now = at }

                    switch rng.int(7) {
                    case 0:
                        let email = emailPool[rng.int(emailPool.count)]
                        _ = try? db.savePerson(
                            email: email,
                            PersonChanges(name: "Person \(step)", role: "Role \(step)"),
                            at: at
                        )
                    case 1:
                        let email = emailPool[rng.int(emailPool.count)]
                        let evt = peopleEvent(
                            "fuzz-\(seed)-\(trial)-\(step)",
                            now.addingTimeInterval(-Double(step * 600)),
                            participants: [person(email, "Cal \(step)")],
                            owner: [useA ? "owner-a@own.example" : "owner-b@own.example"]
                        )
                        _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db).reconcile(context)
                    case 2:
                        if let existing = try db.companies().randomElement(using: &rng) {
                            _ = try? db.updateCompany(
                                existing.id,
                                CompanyChanges(
                                    name: existing.name.isEmpty ? "Co-\(seed)-\(trial)-\(step)" : nil,
                                    description: "Desc \(step)"
                                ),
                                at: at
                            )
                        }
                    case 3:
                        if let existing = try db.space(spaceA.id) {
                            if let res = existing.resources.first, rng.bool() {
                                let targetURL = rng.bool()
                                    ? "https://docs.example/p\(rng.int(4))/"
                                    : "https://docs.example/p\(rng.int(4))"
                                _ = try? db.updateSpace(
                                    spaceA.id,
                                    SpaceChanges(resources: [.update(res.id, SpaceResourceInput(url: targetURL, title: "T\(step)"))]),
                                    at: at
                                )
                            } else {
                                _ = try? db.updateSpace(
                                    spaceA.id,
                                    SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://docs.example/extra\(step)", title: "E\(step)"))]),
                                    at: at
                                )
                            }
                        }
                    case 4:
                        if let existing = try db.space(spaceA.id), existing.resources.count > 1,
                           let victim = existing.resources.last {
                            _ = try? db.updateSpace(spaceA.id, SpaceChanges(resources: [.remove(victim.id)]), at: at)
                        }
                    case 5:
                        let pusher = rng.bool() ? storeA : storeB
                        try server.push(from: pusher, loseResponse: rng.bool())
                    default:
                        let puller = rng.bool() ? storeA : storeB
                        try server.pull(into: puller, reverseOrder: rng.bool())
                    }
                }

                try server.converge([storeA, storeB], reversePullOrder: rng.bool())

                let companiesA = try dbA.companies()
                let companiesB = try dbB.companies()
                XCTAssertFalse(
                    companiesA.contains { $0.name.isEmpty && $0.domains.isEmpty },
                    "seed=\(seed) trial=\(trial): empty unnamed company left on A: \(companiesA)"
                )
                XCTAssertFalse(
                    companiesB.contains { $0.name.isEmpty && $0.domains.isEmpty },
                    "seed=\(seed) trial=\(trial): empty unnamed company left on B: \(companiesB)"
                )
                XCTAssertEqual(companiesA, companiesB, "seed=\(seed) trial=\(trial): companies diverged")
                XCTAssertEqual(try dbA.people(now: now).map(\.person), try dbB.people(now: now).map(\.person), "seed=\(seed) trial=\(trial): people diverged")
                let finalSpaceA = try XCTUnwrap(try dbA.space(spaceA.id))
                let finalSpaceB = try XCTUnwrap(try dbB.space(spaceA.id))
                XCTAssertEqual(finalSpaceA.name, finalSpaceB.name, "seed=\(seed) trial=\(trial): space name diverged")
                XCTAssertEqual(finalSpaceA.description, finalSpaceB.description, "seed=\(seed) trial=\(trial): space description diverged")
                XCTAssertEqual(finalSpaceA.resources, finalSpaceB.resources, "seed=\(seed) trial=\(trial): space resources diverged")
                for (label, db) in [("A", dbA), ("B", dbB)] {
                    let pairs: [(String, String)] = try await db.writer.read { rawDB in
                        try Row.fetchAll(rawDB, sql: "SELECT url, urlKey FROM spaceResources WHERE spaceID = ?", arguments: [spaceA.id.uuidString])
                            .map { ($0["url"], $0["urlKey"]) }
                    }
                    for (url, urlKey) in pairs {
                        XCTAssertEqual(urlKey, try NormalizedNoteLink.normalize(url).urlKey, "seed=\(seed) trial=\(trial) \(label): url/urlKey mismatch")
                    }
                }
                XCTAssertEqual(try dbA.ownerProfile().emails, try dbB.ownerProfile().emails, "seed=\(seed) trial=\(trial): ownerEmails diverged")
                XCTAssertEqual(try server.converge([storeA, storeB]), 0, "seed=\(seed) trial=\(trial): repeat sync uploaded")
            }
        }
    }

    // MARK: - AC2: Redelivery of any (including incomplete/sparse) record uploads nothing

    func testAC2RedeliveryOfIncompleteRecordsTriggersZeroUploads() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let store = ItemSyncStore(database: db, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try store.activateAccount()

        let personID = AppDatabase.personID(for: "maya@sparse.example")
        let companyID = UUID()
        let labelID = UUID()
        let spaceID = UUID()
        let resourceID = UUID()
        let promiseID = UUID()
        let commentID = UUID()

        var sparsePerson = ItemRecord(kind: ItemSyncKind.person, id: personID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparsePerson.setField("email", value: .string("Maya@Sparse.Example"), at: 100, writer: "mac-a")

        var sparseCompany = ItemRecord(kind: ItemSyncKind.company, id: companyID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparseCompany.setField("name", value: .string("Sparse Co"), at: 100, writer: "mac-a")
        sparseCompany.upsertChild("domains", strategy: .byID, row: ItemChildRow(id: "Sparse.Example"))

        var sparseLabel = ItemRecord(kind: ItemSyncKind.label, id: labelID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparseLabel.setField("name", value: .string("Sparse Label"), at: 100, writer: "mac-a")

        var sparseSpace = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparseSpace.setField("name", value: .string("Sparse Space"), at: 100, writer: "mac-a")
        sparseSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: resourceID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://sparse.example/doc"), stamp: .edited(updatedAt: 100, writer: "mac-a")),
                    "urlKey": ItemField(value: .string("https://sparse.example/doc"), stamp: .edited(updatedAt: 100, writer: "mac-a"))
                ]
            )
        )

        var sparseOwner = ItemRecord(kind: ItemSyncKind.ownerEmails, id: ItemSyncKind.ownerEmailsID, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparseOwner.upsertChild("emails", strategy: .appendOnly, row: ItemChildRow(id: "Owner@Sparse.Example"))

        var sparseStatus = ItemRecord(kind: ItemSyncKind.promiseStatus, id: "sparse_status", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparseStatus.setField("name", value: .string("Waiting"), at: 100, writer: "mac-a")
        sparseStatus.setField("stage", value: .string("started"), at: 100, writer: "mac-a")

        var sparsePromise = ItemRecord(kind: ItemSyncKind.promise, id: promiseID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        sparsePromise.setField("title", value: .string("Send deck"), at: 100, writer: "mac-a")
        sparsePromise.setField("status", value: .string("todo"), at: 100, writer: "mac-a")
        sparsePromise.setField("direction", value: .string("owe"), at: 100, writer: "mac-a")
        sparsePromise.upsertChild(
            "comments",
            strategy: .byID,
            row: ItemChildRow(
                id: commentID.uuidString,
                fields: [
                    "author": ItemField(value: .string("owner"), stamp: .edited(updatedAt: 100, writer: "mac-a")),
                    "body": ItemField(value: .string("Sparse comment"), stamp: .edited(updatedAt: 100, writer: "mac-a"))
                ]
            )
        )

        let records = [sparsePerson, sparseCompany, sparseLabel, sparseSpace, sparseOwner, sparseStatus, sparsePromise]

        // First delivery, second (duplicate) delivery, and third delivery must ALL produce 0 uploads.
        for pass in 1...3 {
            for record in records {
                let result = try store.applyRemote(record)
                XCTAssertTrue(result.applied, "kind=\(record.kind) pass=\(pass)")
                XCTAssertFalse(result.needsUpload, "redelivery of incomplete \(record.kind) must not echo on pass \(pass)")
            }
            XCTAssertTrue(try store.dirtyItemKeys().isEmpty, "dirty keys must stay empty on pass \(pass)")
            XCTAssertTrue(try store.preparePendingUploads().isEmpty, "pending uploads must stay empty on pass \(pass)")
        }

        // A newer sparse rev 2 (editing 1 field while still omitting defaults) must also upload nothing.
        var sparseLabelRev2 = sparseLabel
        sparseLabelRev2.version = ItemSyncVersion(revision: 2, writer: "mac-a")
        sparseLabelRev2.setField("name", value: .string("Sparse Label 2"), at: 200, writer: "mac-a")
        let rev2Result = try store.applyRemote(sparseLabelRev2)
        XCTAssertTrue(rev2Result.applied)
        XCTAssertFalse(rev2Result.needsUpload)
        XCTAssertTrue(try store.preparePendingUploads().isEmpty)
    }

    // MARK: - AC3: fieldStamps stays bounded across 1000 add/remove resource & domain cycles

    func testAC3FieldStampsStayBoundedAcross1000ResourceAndDomainCycles() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
        try store.activateAccount()
        let server = MemoryItemServer()

        let space = try db.createSpace(name: "Bounded Space", at: t0)
        let company = try db.createCompany(name: "Bounded Co", domains: ["bounded-root.example"], at: t0)
        try server.converge([store])

        func stampByteLength(kind: String, id: String) throws -> Int {
            try db.writer.read { rawDB in
                try Int.fetchOne(
                    rawDB,
                    sql: "SELECT length(fieldStamps) FROM syncItems WHERE kind = ? AND id = ?",
                    arguments: [kind, id]
                ) ?? 0
            }
        }

        // 1. 1000 cycles of add + server confirm + remove + server confirm must never grow `fieldStamps`.
        var sizeAt10 = 0
        var sizeAt500 = 0
        for i in 0..<1000 {
            let at = t0.addingTimeInterval(Double(i * 2))
            _ = try db.updateSpace(
                space.id,
                SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://cycle\(i).example/r", title: "R\(i)"))]),
                at: at
            )
            try server.push(from: store)
            let resID = try XCTUnwrap(try db.space(space.id)?.resources.first?.id)
            _ = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(resID)]), at: at.addingTimeInterval(1))
            try server.push(from: store)
            if i == 9 { sizeAt10 = try stampByteLength(kind: ItemSyncKind.space, id: space.id.uuidString) }
            if i == 499 { sizeAt500 = try stampByteLength(kind: ItemSyncKind.space, id: space.id.uuidString) }
        }
        let sizeAt1000 = try stampByteLength(kind: ItemSyncKind.space, id: space.id.uuidString)
        XCTAssertEqual(sizeAt10, 2, "confirmed fieldStamps must reset to '{}'")
        XCTAssertEqual(sizeAt500, 2, "fieldStamps must not grow at 500 cycles")
        XCTAssertEqual(sizeAt1000, 2, "fieldStamps must not grow at 1000 cycles")

        // 1b. Unconfirmed local add + remove burst also prunes deleted resource stamps before confirmation.
        for i in 0..<100 {
            let at = t0.addingTimeInterval(Double(2500 + i * 2))
            _ = try db.updateSpace(
                space.id,
                SpaceChanges(resources: [.add(SpaceResourceInput(url: "https://offline\(i).example/r", title: "O\(i)"))]),
                at: at
            )
            let resID = try XCTUnwrap(try db.space(space.id)?.resources.first?.id)
            _ = try db.updateSpace(space.id, SpaceChanges(resources: [.remove(resID)]), at: at.addingTimeInterval(1))
        }
        let offlineSpaceStampSize = try stampByteLength(kind: ItemSyncKind.space, id: space.id.uuidString)
        XCTAssertLessThan(offlineSpaceStampSize, 256, "removed resource stamps must be pruned even before server confirmation")
        try server.push(from: store)
        XCTAssertEqual(try stampByteLength(kind: ItemSyncKind.space, id: space.id.uuidString), 2)

        // 2. Company domain add+remove cycles (confirmed every pair + offline burst) also stay bounded.
        for i in 0..<200 {
            let at = t0.addingTimeInterval(Double(3000 + i * 2))
            _ = try db.updateCompany(company.id, CompanyChanges(addDomains: ["dom\(i).example"]), at: at)
            try server.push(from: store)
            _ = try db.updateCompany(company.id, CompanyChanges(removeDomains: ["dom\(i).example"]), at: at.addingTimeInterval(1))
            try server.push(from: store)
        }
        XCTAssertEqual(try stampByteLength(kind: ItemSyncKind.company, id: company.id.uuidString), 2)
        for i in 0..<100 {
            let at = t0.addingTimeInterval(Double(4000 + i * 2))
            _ = try db.updateCompany(company.id, CompanyChanges(addDomains: ["offdom\(i).example"]), at: at)
            _ = try db.updateCompany(company.id, CompanyChanges(removeDomains: ["offdom\(i).example"]), at: at.addingTimeInterval(1))
        }
        let offlineCompanyStampSize = try stampByteLength(kind: ItemSyncKind.company, id: company.id.uuidString)
        XCTAssertLessThan(offlineCompanyStampSize, 256, "removed domain stamps must be pruned even before server confirmation")
        try server.push(from: store)
        XCTAssertEqual(try stampByteLength(kind: ItemSyncKind.company, id: company.id.uuidString), 2)
    }

    // MARK: - AC5: Process opened before first sync enablement writes stamps and wins later edits

    @MainActor
    func testAC5ProcessOpenedBeforeFirstSyncEnablementRecordsStampsAndBeatsEarlierPeerEdit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-items-ac5-helper-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for aUploadsFirst in [true, false] {
            let fileURL = dir.appendingPathComponent("mac-a-\(aUploadsFirst).sqlite")
            // 1. Helper process opens the database BEFORE item sync has ever been enabled.
            let helperDB = try AppDatabase(url: fileURL, syncClock: { t2 }, itemSyncEnabled: false)
            XCTAssertFalse(helperDB.isItemSyncTrackingEnabled)

            // 2. Main app enables item sync on the same database file and syncs initial records to Mac B.
            let appDB = try AppDatabase(url: fileURL, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: appDB, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let company = try appDB.createCompany(name: "Helios", description: "Initial co", domains: ["helios.example"], at: t0)
            let space = try appDB.createSpace(name: "Core", description: "Initial space", at: t0)
            let maya = try appDB.savePerson(
                email: "maya@helios.example",
                PersonChanges(name: "Maya Sato", role: "Initial role"),
                at: t0
            ).person
            let promise = try appDB.createPromise(
                PromiseDraft(title: "Deliver spec", status: .todo, direction: .owe, personID: maya.id, dueText: "next week"),
                at: t0
            ).promise
            try server.converge([storeA, storeB])

            // 3. Mac B edits the same fields at EARLIER timestamp t1.
            _ = try dbB.updatePerson(maya.id, PersonChanges(role: "Earlier B Role"), at: t1)
            _ = try dbB.updateCompany(company.id, CompanyChanges(description: "Earlier B Co"), at: t1)
            _ = try dbB.updateSpace(space.id, SpaceChanges(description: "Earlier B Space"), at: t1)
            _ = try dbB.updatePromise(promise.id, PromiseChanges(dueText: "earlier B"), at: t1)

            // 4. Helper handle (opened BEFORE first sync enablement, never reopened!) writes LATER edits at t2 > t1.
            _ = try helperDB.updatePerson(maya.id, PersonChanges(role: "Later Helper Role"), at: t2)
            _ = try helperDB.updateCompany(company.id, CompanyChanges(description: "Later Helper Co"), at: t2)
            _ = try helperDB.updateSpace(space.id, SpaceChanges(description: "Later Helper Space"), at: t2)
            _ = try helperDB.updatePromise(promise.id, PromiseChanges(dueText: "later helper"), at: t2)

            XCTAssertTrue(helperDB.isItemSyncTrackingEnabled, "helper handle must detect first sync enablement")
            let mayaState = try XCTUnwrap(appDB.syncItemState(kind: ItemSyncKind.person, id: maya.id.uuidString))
            XCTAssertEqual(mayaState.fieldStamps["role"], .edited(updatedAt: AppDatabase.syncMicroseconds(t2), writer: ""))

            // 5. Sync in requested order: helper's later edits (t2) must beat Mac B's earlier edits (t1) on BOTH Macs!
            if aUploadsFirst {
                try server.push(from: storeA)
                try server.pull(into: storeB)
            } else {
                try server.push(from: storeB)
                try server.pull(into: storeA)
            }
            try server.converge([storeA, storeB])

            XCTAssertEqual(try appDB.person(maya.id)?.role, "Later Helper Role", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try dbB.person(maya.id)?.role, "Later Helper Role", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try appDB.company(company.id)?.description, "Later Helper Co", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try dbB.company(company.id)?.description, "Later Helper Co", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try appDB.space(space.id)?.description, "Later Helper Space", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try dbB.space(space.id)?.description, "Later Helper Space", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try appDB.promise(promise.id)?.promise.dueText, "later helper", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try dbB.promise(promise.id)?.promise.dueText, "later helper", "aFirst=\(aUploadsFirst)")
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    // MARK: - AC6: Employee/company delivery order invariance & synced company survives intervening saves

    func testAC6PersonAndCompanyDeliveryOrderAndInterveningSaveKeepSingleCompanyLink() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // 1. Employee arrives BEFORE or AFTER named company whose domain moved to another company:
        //    both delivery orders converge identically (non-manual follows domain owner per AC12; manual stays pinned).
        for personFirst in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()

            let companyA = try dbA.createCompany(name: "Studio Alpha", domains: ["studio.example"], at: t0)
            let clara = try dbA.savePerson(email: "clara@studio.example", PersonChanges(name: "Clara"), at: t0).person
            let manual = try dbA.savePerson(email: "hugo@studio.example", PersonChanges(name: "Hugo", company: .id(companyA.id)), at: t0).person
            _ = try dbA.updateCompany(companyA.id, CompanyChanges(removeDomains: ["studio.example"]), at: t1)
            let companyB = try dbA.createCompany(name: "Studio Beta", domains: ["studio.example"], at: t1)

            let uploads = try storeA.preparePendingUploads()
            for u in uploads { try storeA.confirmUpload(u) }
            let byKey = Dictionary(uniqueKeysWithValues: uploads.map { (ItemSyncKey(kind: $0.kind, id: $0.id), $0) })
            let recCoA = try XCTUnwrap(byKey[ItemSyncKey(kind: ItemSyncKind.company, id: companyA.id.uuidString)])
            let recCoB = try XCTUnwrap(byKey[ItemSyncKey(kind: ItemSyncKind.company, id: companyB.id.uuidString)])
            let recClara = try XCTUnwrap(byKey[ItemSyncKey(kind: ItemSyncKind.person, id: clara.id.uuidString)])
            let recManual = try XCTUnwrap(byKey[ItemSyncKey(kind: ItemSyncKind.person, id: manual.id.uuidString)])

            // Deliver companyB first so studio.example is already owned by companyB when Clara arrives.
            _ = try storeB.applyRemote(recCoB)
            if personFirst {
                _ = try storeB.applyRemote(recClara)
                _ = try storeB.applyRemote(recManual)
                _ = try storeB.applyRemote(recCoA)
            } else {
                _ = try storeB.applyRemote(recCoA)
                _ = try storeB.applyRemote(recClara)
                _ = try storeB.applyRemote(recManual)
            }

            XCTAssertEqual(try dbB.person(clara.id)?.companyID, companyB.id, "personFirst=\(personFirst)")
            XCTAssertEqual(try dbB.person(manual.id)?.companyID, companyA.id, "personFirst=\(personFirst)")
            XCTAssertEqual(try dbB.company(companyB.id)?.domains, ["studio.example"])
        }

        // 2. Employee arrives BEFORE competing auto company: both orders yield identical single company.
        for personFirst in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()

            let alice = try dbA.savePerson(email: "alice@orbit.example", PersonChanges(name: "Alice"), at: t0).person
            let bob = try dbB.savePerson(email: "bob@orbit.example", PersonChanges(name: "Bob"), at: t0).person
            let coA = try XCTUnwrap(alice.companyID)
            let coB = try XCTUnwrap(bob.companyID)
            let expectedWinner = coA.uuidString < coB.uuidString ? coA : coB

            let uploadsA = try storeA.preparePendingUploads()
            for u in uploadsA { try storeA.confirmUpload(u) }
            let recCoA = try XCTUnwrap(uploadsA.first { $0.kind == ItemSyncKind.company && $0.id == coA.uuidString })
            let recAlice = try XCTUnwrap(uploadsA.first { $0.kind == ItemSyncKind.person && $0.id == alice.id.uuidString })

            if personFirst {
                _ = try storeB.applyRemote(recAlice)
                _ = try storeB.applyRemote(recCoA)
            } else {
                _ = try storeB.applyRemote(recCoA)
                _ = try storeB.applyRemote(recAlice)
            }

            XCTAssertEqual(try dbB.companies().count, 1, "personFirst=\(personFirst)")
            XCTAssertEqual(try dbB.companies().first?.id, expectedWinner, "personFirst=\(personFirst)")
            XCTAssertEqual(try dbB.person(alice.id)?.companyID, expectedWinner, "personFirst=\(personFirst)")
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, expectedWinner, "personFirst=\(personFirst)")
        }

        // 3. Auto company arrives BEFORE its employee, and Mac B saves an unrelated person (triggering
        //    linkCompanies) and then a colleague with the same domain before the employee arrives.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()

            let alice = try dbA.savePerson(email: "alice@vertex.example", PersonChanges(name: "Alice"), at: t0).person
            let companyID = try XCTUnwrap(alice.companyID)
            let uploadsA = try storeA.preparePendingUploads()
            for u in uploadsA { try storeA.confirmUpload(u) }
            let recCompany = try XCTUnwrap(uploadsA.first { $0.kind == ItemSyncKind.company && $0.id == companyID.uuidString })
            let recAlice = try XCTUnwrap(uploadsA.first { $0.kind == ItemSyncKind.person && $0.id == alice.id.uuidString })

            // Deliver ONLY the auto company to Mac B first: empty auto company is hidden until an employee needs it (AC1, AC6).
            _ = try storeB.applyRemote(recCompany)
            XCTAssertNil(try dbB.company(companyID), "empty auto company without employees should not stay visible")

            // Save an unrelated person on Mac B (calls linkCompanies): still no empty vertex company visible.
            _ = try dbB.savePerson(email: "dan@other.example", PersonChanges(name: "Dan"), at: t1)
            XCTAssertNil(try dbB.company(companyID))

            // Save a colleague on the same domain on Mac B: restores the synced company with the EXACT same ID (no second company!).
            let bob = try dbB.savePerson(email: "bob@vertex.example", PersonChanges(name: "Bob"), at: t1).person
            XCTAssertEqual(bob.companyID, companyID)
            XCTAssertNotNil(try dbB.company(companyID))

            // Deliver Alice: Alice links to the same restored company, and only one company exists for vertex.example.
            _ = try storeB.applyRemote(recAlice)
            XCTAssertEqual(try dbB.person(alice.id)?.companyID, companyID)
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, companyID)
            let vertexCompanies = try dbB.companies().filter { $0.domains.contains("vertex.example") }
            XCTAssertEqual(vertexCompanies.count, 1)
            XCTAssertEqual(vertexCompanies.first?.id, companyID)
            XCTAssertTrue(try storeB.preparePendingUploads().filter { $0.kind == ItemSyncKind.company && $0.id == companyID.uuidString }.isEmpty)
        }
    }

    // MARK: - AC7: Concurrent space resource URL edits always keep url and urlKey consistent

    func testAC7ConcurrentSpaceResourceURLEditsKeepURLAndURLKeyConsistent() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")

        // 1. Equal-timestamp concurrent URL edits (scheme/host inversion where raw url and urlKey
        //    would tie-break in opposite directions without alignment, plus preSync tie-break).
        for aFirst in [true, false] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let space = try dbA.createSpace(
                name: "Links",
                resources: [SpaceResourceInput(url: "https://docs.example/start", title: "Start")],
                at: t0
            )
            let resourceID = try XCTUnwrap(space.resources.first?.id)
            try server.converge([storeA, storeB])

            // Concurrent edits at the exact same timestamp t1.
            _ = try dbA.updateSpace(
                space.id,
                SpaceChanges(resources: [.update(resourceID, SpaceResourceInput(url: "http://z.example/path/", title: "Start"))]),
                at: t1
            )
            _ = try dbB.updateSpace(
                space.id,
                SpaceChanges(resources: [.update(resourceID, SpaceResourceInput(url: "https://a.example/path", title: "Start"))]),
                at: t1
            )

            if aFirst {
                try server.push(from: storeA)
                try server.pull(into: storeB)
            } else {
                try server.push(from: storeB)
                try server.pull(into: storeA)
            }
            try server.converge([storeA, storeB])

            for (label, db) in [("A", dbA), ("B", dbB)] {
                let row = try XCTUnwrap(try db.writer.read {
                    try Row.fetchOne($0, sql: "SELECT url, urlKey FROM spaceResources WHERE id = ?", arguments: [resourceID.uuidString])
                })
                let storedURL: String = row["url"]
                let storedKey: String = row["urlKey"]
                let expectedKey = try NormalizedNoteLink.normalize(storedURL).urlKey
                XCTAssertEqual(storedKey, expectedKey, "\(label) aFirst=\(aFirst): urlKey must match url")
            }
            XCTAssertEqual(try dbA.space(space.id), try dbB.space(space.id))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 2. Remote record arriving with mismatched url & urlKey stamps (e.g. from older client or
        //    preSync conflict where http://z.example vs https://a.example split url and urlKey) heals on both Macs.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let spaceID = UUID()
            let resID = UUID()
            var recA = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
            recA.setPreSyncField("name", value: .string("PreSyncLinks"), source: .owner, updatedAt: 100, writer: "mac-a")
            recA.setPreSyncField("position", value: .int(1), source: .owner, updatedAt: 100, writer: "mac-a")
            recA.upsertChild(
                "resources",
                strategy: .byIDAndSecondaryKey("urlKey"),
                row: ItemChildRow(
                    id: resID.uuidString,
                    fields: [
                        "url": ItemField(value: .string("http://z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                        "urlKey": ItemField(value: .string("https://z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                        "title": ItemField(value: .string("Doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                        "position": ItemField(value: .int(0), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a"))
                    ]
                )
            )
            var recB = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-b"))
            recB.setPreSyncField("name", value: .string("PreSyncLinks"), source: .owner, updatedAt: 100, writer: "mac-b")
            recB.setPreSyncField("position", value: .int(1), source: .owner, updatedAt: 100, writer: "mac-b")
            recB.upsertChild(
                "resources",
                strategy: .byIDAndSecondaryKey("urlKey"),
                row: ItemChildRow(
                    id: resID.uuidString,
                    fields: [
                        "url": ItemField(value: .string("https://a.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                        "urlKey": ItemField(value: .string("https://a.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                        "title": ItemField(value: .string("Doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                        "position": ItemField(value: .int(0), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b"))
                    ]
                )
            )

            // Seed A with recA, then deliver recB from server: url and urlKey must NOT split across versions!
            _ = try storeA.applyRemote(recA)
            recB.version = ItemSyncVersion(revision: 2, writer: "mac-b")
            server.records[ItemSyncKey(kind: ItemSyncKind.space, id: spaceID.uuidString)] = recB
            _ = try storeA.applyRemote(recB)
            _ = try storeB.applyRemote(recB)
            try server.converge([storeA, storeB])

            for (label, db) in [("A", dbA), ("B", dbB)] {
                let row = try XCTUnwrap(try db.writer.read {
                    try Row.fetchOne($0, sql: "SELECT url, urlKey FROM spaceResources WHERE id = ?", arguments: [resID.uuidString])
                })
                let storedURL: String = row["url"]
                let storedKey: String = row["urlKey"]
                XCTAssertEqual(storedKey, try NormalizedNoteLink.normalize(storedURL).urlKey, "\(label): url and urlKey must match")
            }
            XCTAssertEqual(try dbA.space(spaceID), try dbB.space(spaceID))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testManualPersonLinkToDisplacedAutoCompanyConvergesInAnyDeliveryOrder() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")

        for companyFirst in [true, false] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Mac A creates Alice (auto company A) and manually confirms A's auto company.
            let aliceCreated = try dbA.savePerson(email: "alice@quartz.example", PersonChanges(name: "Alice"), at: t0).person
            let autoCompanyID = try XCTUnwrap(aliceCreated.companyID)
            let alice = try dbA.updatePerson(aliceCreated.id, PersonChanges(company: .id(autoCompanyID)), at: t1)
            XCTAssertTrue(alice.companyManual)
            XCTAssertEqual(try dbA.company(autoCompanyID)?.auto, true)

            // Mac B has a named company owning quartz.example.
            let namedCompany = try dbB.createCompany(name: "Quartz Corp", domains: ["quartz.example"], at: t0)
            try server.push(from: storeA)
            try server.push(from: storeB)

            let recAutoCo = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.company, id: autoCompanyID.uuidString)])
            let recNamedCo = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.company, id: namedCompany.id.uuidString)])
            let recAlice = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.person, id: alice.id.uuidString)])

            // Deliver Mac A's records to Mac B in either order, and Mac B's named company to Mac A.
            if companyFirst {
                _ = try storeB.applyRemote(recAutoCo)
                _ = try storeB.applyRemote(recAlice)
            } else {
                _ = try storeB.applyRemote(recAlice)
                _ = try storeB.applyRemote(recAutoCo)
            }
            _ = try storeA.applyRemote(recNamedCo)
            try server.converge([storeA, storeB])

            // Both Macs must agree on Alice's manual company link and have no dangling companyID.
            for (label, db) in [("A", dbA), ("B", dbB)] {
                let p = try XCTUnwrap(db.person(alice.id), "\(label) companyFirst=\(companyFirst)")
                XCTAssertEqual(p.companyID, autoCompanyID, "\(label) companyFirst=\(companyFirst)")
                XCTAssertTrue(p.companyManual, "\(label) companyFirst=\(companyFirst)")
                XCTAssertNotNil(try db.company(autoCompanyID), "\(label) companyFirst=\(companyFirst): manually linked company must exist")
                XCTAssertEqual(try db.company(namedCompany.id)?.domains, ["quartz.example"], "\(label) companyFirst=\(companyFirst)")
                XCTAssertEqual(try db.company(autoCompanyID)?.domains, [], "\(label) companyFirst=\(companyFirst)")
            }
            XCTAssertEqual(
                Set(try dbA.companies().map(\.id)),
                Set(try dbB.companies().map(\.id)),
                "companyFirst=\(companyFirst)"
            )
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testPreSyncConcurrentResourceURLEditDoesNotMergeUnrelatedResource() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let spaceID = UUID()
        let sharedResID = UUID()
        let extraResID = UUID()

        // Equal preSync timestamp & source on shared resource R:
        // Mac A sets R.url = https://Z.example/doc (urlKey z.example/doc)
        // Mac B sets R.url = https://a.example/doc (urlKey a.example/doc) AND adds separate S = https://Z.example/doc.
        var recA = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        recA.setPreSyncField("name", value: .string("Shared"), source: .owner, updatedAt: 100, writer: "mac-a")
        recA.setPreSyncField("position", value: .int(1), source: .owner, updatedAt: 100, writer: "mac-a")
        recA.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: sharedResID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://Z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                    "urlKey": ItemField(value: .string("https://z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                    "title": ItemField(value: .string("R"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a")),
                    "position": ItemField(value: .int(0), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-a"))
                ]
            )
        )

        var recB = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-b"))
        recB.setPreSyncField("name", value: .string("Shared"), source: .owner, updatedAt: 100, writer: "mac-b")
        recB.setPreSyncField("position", value: .int(1), source: .owner, updatedAt: 100, writer: "mac-b")
        recB.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: sharedResID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://a.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "urlKey": ItemField(value: .string("https://a.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "title": ItemField(value: .string("R"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "position": ItemField(value: .int(0), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b"))
                ]
            )
        )
        recB.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: extraResID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://Z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "urlKey": ItemField(value: .string("https://z.example/doc"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "title": ItemField(value: .string("S"), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b")),
                    "position": ItemField(value: .int(1), stamp: .preSync(source: .owner, updatedAt: 100, writer: "mac-b"))
                ]
            )
        )

        // Merge directly via ItemSyncMerge and via storeA/storeB: BOTH R and S must survive!
        let merged = ItemSyncMerge.merge(baseline: nil, local: recB, server: recA).merged
        let mergedRows = try XCTUnwrap(merged.content.children["resources"]?.rows)
        XCTAssertEqual(mergedRows.count, 2, "aligning urlKey before deduplication must keep unrelated resource S")
        XCTAssertEqual(mergedRows[sharedResID.uuidString]?.fields["url"]?.value, .string("https://a.example/doc"))
        XCTAssertEqual(mergedRows[sharedResID.uuidString]?.fields["urlKey"]?.value, .string("https://a.example/doc"))
        XCTAssertEqual(mergedRows[extraResID.uuidString]?.fields["url"]?.value, .string("https://Z.example/doc"))
        XCTAssertEqual(mergedRows[extraResID.uuidString]?.fields["urlKey"]?.value, .string("https://z.example/doc"))

        // End-to-end across both databases:
        _ = try storeA.applyRemote(recA)
        server.records[ItemSyncKey(kind: ItemSyncKind.space, id: spaceID.uuidString)] = recB
        _ = try storeB.applyRemote(recB)
        _ = try storeA.applyRemote(recB)
        try server.converge([storeA, storeB])

        for (label, db) in [("A", dbA), ("B", dbB)] {
            let space = try XCTUnwrap(db.space(spaceID), label)
            XCTAssertEqual(space.resources.count, 2, "\(label): both R and S must survive")
            let urls = Set(space.resources.map(\.url))
            XCTAssertEqual(urls, ["https://a.example/doc", "https://Z.example/doc"], label)
        }
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testNewSpaceWithEmptyFieldsDoesNotReuploadAfterConfirm() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
        try store.activateAccount()
        let server = MemoryItemServer()

        let space = try db.createSpace(name: "EmptyMeta", description: "", context: "", at: t0)
        let firstUpload = try XCTUnwrap(try store.prepareUpload(kind: ItemSyncKind.space, id: space.id.uuidString))
        server.records[ItemSyncKey(kind: ItemSyncKind.space, id: space.id.uuidString)] = firstUpload
        try store.confirmUpload(firstUpload)

        // Confirming the first upload must NOT leave the space dirty or re-upload synthetic preSync stamps.
        XCTAssertTrue(try store.preparePendingUploads().isEmpty, "newly created space must not re-upload after confirmUpload")
        XCTAssertNil(try store.prepareUpload(kind: ItemSyncKind.space, id: space.id.uuidString))
    }

    // MARK: - Regression Repros: AC1/AC6/AC12 Companies & Review Findings

    @MainActor
    func testAC1SyncedEmptyAutoCompanyRemovedAfterDeleteTransferAndOwnerEmail() async throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let context = ReconcileContext(
            now: t2,
            timeZone: .gmt,
            firstLaunch: t0.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        // 1. Create employee -> sync -> delete employee -> save another person.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let alice = try dbA.savePerson(email: "alice@pine.example", PersonChanges(name: "Alice"), at: t0).person
            let autoID = try XCTUnwrap(alice.companyID)
            try server.converge([storeA, storeB])
            XCTAssertNotNil(try dbA.company(autoID))
            XCTAssertNotNil(try dbB.company(autoID))

            try dbA.deletePerson(alice.id)
            _ = try dbA.savePerson(email: "dan@other.example", PersonChanges(name: "Dan"), at: t1)
            XCTAssertNil(try dbA.company(autoID), "empty synced auto company must be removed after deleting its employee")

            // Deleting on B as well removes it on B too.
            try dbB.deletePerson(alice.id)
            XCTAssertNil(try dbB.company(autoID), "empty synced auto company must be removed on B after deleting its employee")
            try server.converge([storeA, storeB])
            XCTAssertNil(try dbA.company(autoID))
            XCTAssertNil(try dbB.company(autoID))
            XCTAssertEqual(try dbA.companies(), try dbB.companies())
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 2. Manual transfer to another company removes the empty synced auto company on both Macs.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let other = try dbA.createCompany(name: "Manual Target", at: t0)
            let alice = try dbA.savePerson(email: "alice@cedar.example", PersonChanges(name: "Alice"), at: t0).person
            let autoID = try XCTUnwrap(alice.companyID)
            try server.converge([storeA, storeB])

            _ = try dbA.updatePerson(alice.id, PersonChanges(company: .id(other.id)), at: t1)
            XCTAssertNil(try dbA.company(autoID), "empty synced auto company must be removed on A after manual transfer")

            try server.converge([storeA, storeB])
            XCTAssertNil(try dbA.company(autoID))
            XCTAssertNil(try dbB.company(autoID), "empty synced auto company must be removed on B after manual transfer syncs")
            XCTAssertEqual(try dbA.companies(), try dbB.companies())
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, other.id)
            XCTAssertEqual(try dbB.person(alice.id)?.companyID, other.id)
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 3. Owner's second address arriving first as guest, synced, then learned as owner removes its auto company on both Macs.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let guestEvt = peopleEvent(
                "evt-owner2-guest",
                t0,
                participants: [person("robin@second.example", "Robin")],
                owner: ["robin@primary.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([guestEvt]), database: dbA).reconcile(context)
            let autoID = try XCTUnwrap(try dbA.person(email: "robin@second.example")?.companyID)
            try server.converge([storeA, storeB])
            XCTAssertNotNil(try dbA.company(autoID))
            XCTAssertNotNil(try dbB.company(autoID))

            // Mac B learns robin@second.example is an owner address.
            let ownerEvt = peopleEvent(
                "evt-owner2-learned",
                t1,
                participants: [person("guest@third.example", "Guest")],
                owner: ["robin@primary.example", "robin@second.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([ownerEvt]), database: dbB).reconcile(context)
            XCTAssertNil(try dbB.person(email: "robin@second.example"))
            XCTAssertNil(try dbB.company(autoID), "auto company of owner second address must be removed on B")

            try server.converge([storeA, storeB])
            XCTAssertNil(try dbA.person(email: "robin@second.example"))
            XCTAssertNil(try dbA.company(autoID), "auto company of owner second address must be removed on A after ownerEmails syncs")
            XCTAssertEqual(try dbA.companies(), try dbB.companies())
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testAC12DomainRemovalFromManualCompanyConvergesAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Mac A creates a manual company with domain acme.example; Mac B creates an employee with acme.example.
            let manualCo = try dbA.createCompany(name: "Acme Manual", domains: ["acme.example"], at: t0)
            let bob = try dbB.savePerson(email: "bob@acme.example", PersonChanges(name: "Bob"), at: t0).person
            let bobAutoID = try XCTUnwrap(bob.companyID)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)
            XCTAssertEqual(try dbA.person(bob.id)?.companyID, manualCo.id)
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, manualCo.id)
            XCTAssertNil(try dbA.company(bobAutoID), "displaced empty auto company should be cleaned up")
            XCTAssertNil(try dbB.company(bobAutoID), "displaced empty auto company should be cleaned up")

            // Mac A removes acme.example from manualCo -> domain transfers back to bobAutoID on BOTH Macs!
            _ = try dbA.updateCompany(manualCo.id, CompanyChanges(removeDomains: ["acme.example"]), at: t1)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB), "reverse=\(reversePull)")
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1), "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.person(bob.id)?.companyID, bobAutoID, "reverse=\(reversePull)")
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, bobAutoID, "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(bobAutoID)?.domains, ["acme.example"], "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(manualCo.id)?.domains, [], "reverse=\(reversePull)")
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }

        // Variant without any prior auto company: removing the sole domain unlinks non-manual employee identically on both Macs.
        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let manualCo = try dbA.createCompany(name: "Sole Manual", domains: ["sole.example"], at: t0)
            let bob = try dbA.savePerson(email: "bob@sole.example", PersonChanges(name: "Bob"), at: t0).person
            try server.converge([storeA, storeB], reversePullOrder: reversePull)
            XCTAssertEqual(try dbA.person(bob.id)?.companyID, manualCo.id)
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, manualCo.id)

            _ = try dbA.updateCompany(manualCo.id, CompanyChanges(removeDomains: ["sole.example"]), at: t1)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB), "sole reverse=\(reversePull)")
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1), "sole reverse=\(reversePull)")
            XCTAssertNil(try dbA.person(bob.id)?.companyID, "sole reverse=\(reversePull)")
            XCTAssertNil(try dbB.person(bob.id)?.companyID, "sole reverse=\(reversePull)")
            XCTAssertEqual(try dbA.companies().count, 1)
            XCTAssertEqual(try dbB.companies().count, 1)
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }
    }

    func testAC12ManualTransferAndPeerEditLeavesNoEmptyAutoCompany() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for aFirst in [true, false] {
            for reversePull in [false, true] {
                let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                try storeA.activateAccount()
                try storeB.activateAccount()
                let server = MemoryItemServer()

                let manualTarget = try dbA.createCompany(name: "Target Corp", at: t0)
                let alice = try dbA.savePerson(email: "alice@maple.example", PersonChanges(name: "Alice"), at: t0).person
                let autoID = try XCTUnwrap(alice.companyID)
                try server.converge([storeA, storeB])

                // Offline: A manually transfers Alice to manualTarget; B edits Alice's role.
                _ = try dbA.updatePerson(alice.id, PersonChanges(company: .id(manualTarget.id)), at: t1)
                _ = try dbB.updatePerson(alice.id, PersonChanges(role: "Lead"), at: t2)

                if aFirst {
                    try server.push(from: storeA)
                    try server.pull(into: storeB, reverseOrder: reversePull)
                } else {
                    try server.push(from: storeB)
                    try server.pull(into: storeA, reverseOrder: reversePull)
                }
                try server.converge([storeA, storeB], reversePullOrder: reversePull)

                XCTAssertNil(try dbA.company(autoID), "aFirst=\(aFirst) rev=\(reversePull): empty auto company left on A")
                XCTAssertNil(try dbB.company(autoID), "aFirst=\(aFirst) rev=\(reversePull): empty auto company left on B")
                XCTAssertEqual(try dbA.companies(), try dbB.companies(), "aFirst=\(aFirst) rev=\(reversePull)")
                XCTAssertEqual(try dbA.person(alice.id), try dbB.person(alice.id), "aFirst=\(aFirst) rev=\(reversePull)")
                XCTAssertEqual(try dbA.person(alice.id)?.companyID, manualTarget.id)
                XCTAssertEqual(try dbA.person(alice.id)?.role, "Lead")
                XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
            }
        }
    }

    func testAC12CompetingNamedCompaniesWithLostResponseAndDomainRemovalConverge() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Both Macs independently create Alice (getting different auto companies) and name them!
            let aliceA = try dbA.savePerson(email: "alice@birch.example", PersonChanges(name: "Alice"), at: t0).person
            let aliceB = try dbB.savePerson(email: "alice@birch.example", PersonChanges(name: "Alice"), at: t0).person
            let coA = try XCTUnwrap(aliceA.companyID)
            let coB = try XCTUnwrap(aliceB.companyID)
            _ = try dbA.updateCompany(coA, CompanyChanges(name: "Birch A"), at: t1)
            _ = try dbB.updateCompany(coB, CompanyChanges(name: "Birch B"), at: t1)

            // Push A with lost response, push B, then converge.
            try server.push(from: storeA, loseResponse: true)
            try server.push(from: storeB, loseResponse: true)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let winnerID = coA.uuidString < coB.uuidString ? coA : coB
            let loserID = coA.uuidString < coB.uuidString ? coB : coA
            XCTAssertEqual(try dbA.companies(), try dbB.companies(), "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(winnerID)?.domains, ["birch.example"])
            XCTAssertEqual(try dbA.company(loserID)?.domains, [])
            XCTAssertEqual(try dbA.person(aliceA.id)?.companyID, winnerID)
            XCTAssertEqual(try dbB.person(aliceA.id)?.companyID, winnerID)

            // Edit loser's description (must NOT strip loser's dormant claim to birch.example!).
            _ = try dbB.updateCompany(loserID, CompanyChanges(description: "Still claims birch"), at: t2)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            // Now remove birch.example from winner: domain MUST transfer to loser on BOTH Macs!
            _ = try dbA.updateCompany(winnerID, CompanyChanges(removeDomains: ["birch.example"]), at: t3)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB), "reverse=\(reversePull)")
            XCTAssertEqual(try canonicalPeople(dbA, now: t3), try canonicalPeople(dbB, now: t3), "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(winnerID)?.domains, [], "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(loserID)?.domains, ["birch.example"], "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.person(aliceA.id)?.companyID, loserID, "reverse=\(reversePull)")
            XCTAssertEqual(try dbB.person(aliceA.id)?.companyID, loserID, "reverse=\(reversePull)")
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }
    }

    @MainActor
    func testAC12ThreeMacsSameDomainCompaniesAndCalendarEmployeeConverge() async throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let context = ReconcileContext(
            now: t0,
            timeZone: .gmt,
            firstLaunch: t0.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbC = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            try storeC.activateAccount()
            let server = MemoryItemServer()

            let coA = try dbA.createCompany(name: "Solstice A", domains: ["solstice.example"], at: t0)
            let coB = try dbB.createCompany(name: "Solstice B", domains: ["solstice.example"], at: t0)
            let evtC = peopleEvent(
                "evt-solstice",
                t0.addingTimeInterval(-3600),
                participants: [person("charlie@solstice.example", "Charlie")],
                owner: ["owner@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([evtC]), database: dbC).reconcile(context)
            let charlieID = AppDatabase.personID(for: "charlie@solstice.example")
            let autoC = try XCTUnwrap(try dbC.person(charlieID)?.companyID)

            // Push in different orders before full convergence.
            try server.push(from: storeC)
            try server.push(from: storeA)
            try server.pull(into: storeC, reverseOrder: reversePull)
            try server.push(from: storeB)
            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)

            let winnerID = coA.id.uuidString < coB.id.uuidString ? coA.id : coB.id
            let loserID = coA.id.uuidString < coB.id.uuidString ? coB.id : coA.id

            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertNil(try db.company(autoC), "\(label) rev=\(reversePull): empty auto company must be removed")
                XCTAssertEqual(try db.person(charlieID)?.companyID, winnerID, "\(label) rev=\(reversePull)")
                XCTAssertEqual(try db.company(winnerID)?.domains, ["solstice.example"], "\(label) rev=\(reversePull)")
                XCTAssertEqual(try db.company(loserID)?.domains, [], "\(label) rev=\(reversePull)")
            }
            XCTAssertEqual(try dbA.companies(), try dbB.companies())
            XCTAssertEqual(try dbB.companies(), try dbC.companies())
            XCTAssertEqual(try dbA.people(now: t0).map(\.person), try dbB.people(now: t0).map(\.person))
            XCTAssertEqual(try dbB.people(now: t0).map(\.person), try dbC.people(now: t0).map(\.person))

            // Winner removes domain -> transfers cleanly to loser across all 3 Macs!
            _ = try dbA.updateCompany(winnerID, CompanyChanges(removeDomains: ["solstice.example"]), at: t1)
            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)
            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertEqual(try db.person(charlieID)?.companyID, loserID, "\(label) after removal rev=\(reversePull)")
                XCTAssertEqual(try db.company(loserID)?.domains, ["solstice.example"], "\(label) after removal rev=\(reversePull)")
            }
            XCTAssertEqual(try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull), 0)
        }
    }

    func testSpaceResourceAndPromiseLinkWithoutURLKeySurviveFirstDeliveryAndNextEdit() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        // 1. Space resource arriving without `urlKey` on first delivery.
        let spaceID = UUID()
        let resourceID = UUID()
        var sparseSpace = ItemRecord(kind: ItemSyncKind.space, id: spaceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-remote"))
        sparseSpace.setField("name", value: .string("Docs Space"), at: 100, writer: "mac-remote")
        sparseSpace.upsertChild(
            "resources",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: resourceID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://docs.example/guide/"), stamp: .edited(updatedAt: 100, writer: "mac-remote")),
                    "title": ItemField(value: .string("Guide"), stamp: .edited(updatedAt: 100, writer: "mac-remote"))
                ]
            )
        )
        server.records[ItemSyncKey(kind: ItemSyncKind.space, id: spaceID.uuidString)] = sparseSpace

        // First & duplicate delivery: resource must exist locally and trigger zero uploads.
        let firstApply = try storeA.applyRemote(sparseSpace)
        XCTAssertTrue(firstApply.applied)
        XCTAssertFalse(firstApply.needsUpload)
        XCTAssertEqual(try dbA.space(spaceID)?.resources.map(\.url), ["https://docs.example/guide/"], "resource without urlKey must be recovered from url on first delivery")
        XCTAssertTrue(try storeA.preparePendingUploads().isEmpty)

        // Next local edit on space must NOT drop the resource!
        _ = try dbA.updateSpace(spaceID, SpaceChanges(description: "Updated description"), at: t1)
        try server.converge([storeA, storeB])
        XCTAssertEqual(try dbA.space(spaceID)?.resources.map(\.url), ["https://docs.example/guide/"])
        XCTAssertEqual(try dbB.space(spaceID)?.resources.map(\.url), ["https://docs.example/guide/"])
        XCTAssertEqual(try dbB.space(spaceID)?.description, "Updated description")

        // 2. Promise link arriving without `urlKey` on first delivery.
        let promiseID = UUID()
        let linkID = UUID()
        var sparsePromise = ItemRecord(kind: ItemSyncKind.promise, id: promiseID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-remote"))
        sparsePromise.setField("title", value: .string("Share guide"), at: 100, writer: "mac-remote")
        sparsePromise.setField("status", value: .string("todo"), at: 100, writer: "mac-remote")
        sparsePromise.setField("direction", value: .string("owe"), at: 100, writer: "mac-remote")
        sparsePromise.upsertChild(
            "links",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: linkID.uuidString,
                fields: [
                    "url": ItemField(value: .string("https://docs.example/spec/"), stamp: .edited(updatedAt: 100, writer: "mac-remote")),
                    "title": ItemField(value: .string("Spec"), stamp: .edited(updatedAt: 100, writer: "mac-remote"))
                ]
            )
        )
        server.records[ItemSyncKey(kind: ItemSyncKind.promise, id: promiseID.uuidString)] = sparsePromise

        let firstPromiseApply = try storeA.applyRemote(sparsePromise)
        XCTAssertTrue(firstPromiseApply.applied)
        XCTAssertFalse(firstPromiseApply.needsUpload)
        XCTAssertEqual(try dbA.promise(promiseID)?.links.map(\.url), ["https://docs.example/spec/"])
        XCTAssertTrue(try storeA.preparePendingUploads().isEmpty)

        _ = try dbA.updatePromise(promiseID, PromiseChanges(description: "Added notes"), at: t1)
        try server.converge([storeA, storeB])
        XCTAssertEqual(try dbA.promise(promiseID)?.links.map(\.url), ["https://docs.example/spec/"])
        XCTAssertEqual(try dbB.promise(promiseID)?.links.map(\.url), ["https://docs.example/spec/"])
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - Randomized Company & Person Sync Fuzzing (2 & 3 Databases, All Delivery Orders)

    private struct CanonicalCompany: Equatable {
        let id: UUID
        let name: String
        let description: String
        let auto: Bool
        let domains: [String]
        let logo: Data?
    }

    private struct CanonicalPerson: Equatable {
        let id: UUID
        let email: String
        let name: String
        let role: String
        let companyID: UUID?
        let companyManual: Bool
        let labelID: UUID?
        let about: String
        let hasPhoto: Bool
    }

    private func canonicalCompanies(_ db: AppDatabase) throws -> [CanonicalCompany] {
        try db.companies().map {
            CanonicalCompany(id: $0.id, name: $0.name, description: $0.description, auto: $0.auto, domains: $0.domains, logo: $0.logo)
        }
    }

    private func canonicalPeople(_ db: AppDatabase, now: Date) throws -> [CanonicalPerson] {
        try db.people(now: now).map(\.person).map {
            CanonicalPerson(
                id: $0.id,
                email: $0.email,
                name: $0.name,
                role: $0.role,
                companyID: $0.companyID,
                companyManual: $0.companyManual,
                labelID: $0.labelID,
                about: $0.about,
                hasPhoto: $0.hasPhoto
            )
        }
    }

    @MainActor
    func testAC12RandomizedCompanyAndPersonConvergenceAcrossTwoAndThreeDatabases() async throws {
        struct SplitMix64: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
            mutating func bool() -> Bool { (next() & 1) == 1 }
        }

        let seedCount = Int(ProcessInfo.processInfo.environment["SINCE_COMPANY_FUZZ_SEEDS"] ?? "") ?? 40
        let seedOffset = Int(ProcessInfo.processInfo.environment["SINCE_COMPANY_FUZZ_SEED_OFFSET"] ?? "") ?? 0
        let baseTime = calendarDate("2026-11-18T14:00:00Z")
        let context = ReconcileContext(
            now: baseTime,
            timeZone: .gmt,
            firstLaunch: baseTime.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        let domainPool = ["lumen.example", "harbor.example", "birch.example", "cedar.example", "voice.invalid"]
        let emailPool = [
            "ana@lumen.example", "ben@lumen.example",
            "cora@harbor.example", "dan@harbor.example",
            "eva@birch.example", "finn@cedar.example",
            "sky@www.lumen.example", "SKY@WWW.HARBOR.EXAMPLE",
            "Mixed.Case@Birch.Example",
            "someone.fictional@gmail.com",
            "speaker-one@voice.invalid", "speaker-two@voice.invalid",
            "owner.alt@second.example"
        ]

        var mergesCount = 0
        var manualDeletesCount = 0
        var domainRemovalsAfterMergeCount = 0
        var wwwEmailsCount = 0
        var mixedCaseEmailsCount = 0
        var clearedClaimStateTrials = 0
        var autoCompanyManualPinsCount = 0
        var newEmployeeAfterPinCount = 0
        var domainTransfersOnDeleteOrDropCount = 0
        var threeWaySameDomainTrialsCount = 0
        var threeWaySameDomainMergesCount = 0
        var deleteVsEditWithUnsentManualLinkCount = 0
        var deleteVsEditWithRestartCount = 0
        var mergeVsRemoteManualPinCount = 0
        var preSyncPeopleTrialsCount = 0
        var lateStartWithStaleLinksCount = 0
        var accountSwitchTrialsCount = 0
        var signOutUnboundReturnTrialsCount = 0
        var otherAccountLocalActionsTrialsCount = 0
        var calendarInOtherAccountTrialsCount = 0
        var calendarWhileSignedOutTrialsCount = 0
        var accountSwitchBeforeFirstPushTrialsCount = 0
        var sharedCrossAccountDomainTrialsCount = 0
        var sharedCrossAccountDomainRemovalsCount = 0
        var sharedCrossAccountDomainDeletesCount = 0
        var sharedCrossAccountDomainMergesCount = 0
        var voiceInvalidSpeakersCount = 0
        var fastVsFullParityChecksCount = 0
        var noOpSaveTrialsCount = 0
        var cardChangeQueueInvariantChecksCount = 0
        var foreignLogoOrDomainEditsCount = 0
        var syncOffMainParityChecksCount = 0
        var meetingImportParticipantsCount = 0
        var metadataOnlyPersonSavesCount = 0
        var sameNamePersonSavesCount = 0
        var existingDomainResavesCount = 0
        var savedPersonPeerParityChecksCount = 0
        var crossAccountPersonMetadataEditsCount = 0
        var realMeetingExportsImportsCount = 0
        var receiverUnlinkedPeerEditChecksCount = 0
        var deleteSpaceRestorablyTrialsCount = 0
        var undoSpaceRestoreTrialsCount = 0
        var deleteLabelTrialsCount = 0
        var fullSyncLinkParityChecksCount = 0

        /// Compares `companyID` and `companyManual` for every person belonging to `activeAccount`
        /// (or unbound) across all converged databases after a full sync.
        func assertAllPeopleCompanyLinksEqual(
            _ databases: [AppDatabase],
            activeAccount: String,
            excluding excludedPersonIDs: Set<UUID> = [],
            context: String
        ) throws {
            guard databases.count >= 2 else { return }
            let excludedRaw = Set(excludedPersonIDs.map(\.uuidString))
            func activePersonLinks(in db: AppDatabase) throws -> [String: String] {
                try db.writer.read { rawDB in
                    var map: [String: String] = [:]
                    let rows = try Row.fetchAll(
                        rawDB,
                        sql: """
                            SELECT p.id, p.email, p.companyID, p.companyManual
                            FROM people p
                            LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                            WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                            ORDER BY p.id
                            """,
                        arguments: [activeAccount, activeAccount]
                    )
                    for row in rows {
                        let pid: String = row["id"]
                        if excludedRaw.contains(pid) { continue }
                        let email: String = row["email"]
                        let cid: String = row["companyID"] ?? "nil"
                        let manual: Int = row["companyManual"]
                        map[pid] = "\(email)|\(cid)|m=\(manual)"
                    }
                    return map
                }
            }
            let reference = try activePersonLinks(in: databases[0])
            for idx in 1..<databases.count {
                let candidate = try activePersonLinks(in: databases[idx])
                XCTAssertEqual(
                    candidate,
                    reference,
                    "\(context): all people company links diverged between node 0 and node \(idx) after full sync"
                )
            }
            fullSyncLinkParityChecksCount += 1
        }

        /// Runs real `SyncMeetingTransfer.exportPackage` + `importPackage` to bring a meeting with
        /// `email` into `targetDB`.
        func exportAndImportMeeting(
            email: String,
            name: String,
            into targetDB: AppDatabase,
            accountHash: String,
            localWriter: String,
            tag: String,
            at date: Date
        ) async throws {
            let srcDB = try AppDatabase(url: nil, syncClock: { date }, itemSyncEnabled: false)
            let plaud = try PlaudRecording(id: "plaud-fuzz-\(tag)", name: "Meeting \(tag)", start: date, duration: 60)
            let savedNote = try XCTUnwrap(try srcDB.save(recording: plaud, transcript: "00:00 A: Hello \(tag)"))
            let evt = peopleEvent(
                "cal-fuzz-\(tag)",
                date,
                title: "Meeting \(tag)",
                participants: [person(email, name)],
                owner: ["owner@own.example"]
            )
            try await srcDB.link(noteID: savedNote.id, to: evt)
            let pkg = try await SyncMeetingTransfer(database: srcDB, store: nil)
                .exportPackage(noteID: savedNote.id, writer: "mac-src-\(tag)", revision: 1)
            let result = try await SyncMeetingTransfer(database: targetDB, store: nil)
                .importPackage(pkg, accountHash: accountHash, localWriter: localWriter, now: date)
            XCTAssertEqual(result, .applied(noteID: savedNote.id), "real meeting import failed for \(tag)")
            realMeetingExportsImportsCount += 1
        }

        /// Builds a fresh peer database in `activeAccount` containing all active/unbound companies
        /// (live, shadow, and tombstoned), owner emails, and other manually-pinned people from `db`,
        /// delivers `personID`'s card via `applyRemote`, and asserts that the resulting `companyID`
        /// matches `db.person(personID)?.companyID` (same link Mac 2 computes on receive).
        func assertSavedPersonMatchesPeerReceive(
            personID: UUID,
            on db: AppDatabase,
            activeAccount: String,
            at date: Date,
            context: String
        ) throws {
            guard let localPerson = try db.person(personID) else { return }
            let localAccountHash: String = try db.writer.read { rawDB in
                try String.fetchOne(
                    rawDB,
                    sql: "SELECT accountHash FROM syncItems WHERE kind = ? AND id = ?",
                    arguments: [ItemSyncKind.person, personID.uuidString]
                ) ?? ""
            }
            if !activeAccount.isEmpty && !localAccountHash.isEmpty && localAccountHash != activeAccount {
                // Unmodified foreign-account card never uploads to `activeAccount`.
                return
            }

            let peerDB = try AppDatabase(url: nil, syncClock: { date }, itemSyncEnabled: true)
            let peerStore = ItemSyncStore(database: peerDB, writer: "mac-peer-check", accountHash: activeAccount, enabled: true)
            try peerStore.activateAccount()

            let decoder = JSONDecoder()
            let (owners, liveCompanyRecs, extraCompanyRecs, otherManualPeopleRecs, savedPersonRec) = try db.writer.read {
                rawDB -> ([String], [ItemRecord], [ItemRecord], [ItemRecord], ItemRecord) in
                let owners = try String.fetchAll(rawDB, sql: "SELECT email FROM ownerEmails")

                var liveCompanyIDs: Set<String> = []
                var liveCompanyRecs: [ItemRecord] = []
                let liveRows = try Row.fetchAll(
                    rawDB,
                    sql: """
                        SELECT c.id, c.name, c.description, c.auto, c.createdAt, c.updatedAt
                        FROM companies c
                        LEFT JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                        WHERE COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?)
                        ORDER BY c.id
                        """,
                    arguments: [activeAccount, activeAccount]
                )
                for row in liveRows {
                    let cid: String = row["id"]
                    liveCompanyIDs.insert(cid)
                    let activeDoms = try String.fetchAll(
                        rawDB,
                        sql: "SELECT domain FROM companyDomains WHERE companyID = ? ORDER BY rowid",
                        arguments: [cid]
                    )
                    let claimed = try ItemSyncStore.loadEffectiveClaimedCompanyDomains(
                        for: cid,
                        activeDomains: activeDoms,
                        in: rawDB
                    )
                    let logoData = try Data.fetchOne(rawDB, sql: "SELECT image FROM companyLogos WHERE companyID = ?", arguments: [cid])
                    var rec = ItemRecord(kind: ItemSyncKind.company, id: cid, version: ItemSyncVersion(revision: 1, writer: "mac-src"))
                    rec.setField("name", value: .string(row["name"]), at: 1000, writer: "mac-src")
                    rec.setField("description", value: .string(row["description"]), at: 1000, writer: "mac-src")
                    rec.setField("auto", value: .bool((row["auto"] as Int) != 0), at: 1000, writer: "mac-src")
                    rec.setField("createdAt", value: .string(row["createdAt"]), at: 1000, writer: "mac-src")
                    if let logoData {
                        rec.setField("logo", value: .blob(logoData), at: 1000, writer: "mac-src")
                    }
                    for (pos, dom) in claimed.enumerated() {
                        rec.upsertChild(
                            "domains",
                            strategy: .byID,
                            row: ItemChildRow(
                                id: dom,
                                fields: [
                                    "domain": ItemField(value: .string(dom), stamp: .edited(updatedAt: 1000, writer: "mac-src")),
                                    "position": ItemField(value: .int(Int64(pos)), stamp: .edited(updatedAt: 1000, writer: "mac-src"))
                                ]
                            )
                        )
                    }
                    liveCompanyRecs.append(rec)
                }

                // Shadow auto companies and explicitly deleted (tombstoned) companies in `activeAccount`.
                var extraCompanyRecs: [ItemRecord] = []
                let syncCompanyRows = try Row.fetchAll(
                    rawDB,
                    sql: """
                        SELECT id, pendingDelete, acceptedSnapshot, pendingUpload, updatedAt
                        FROM syncItems
                        WHERE kind = 'company' AND (accountHash = '' OR (? <> '' AND accountHash = ?))
                        ORDER BY id
                        """,
                    arguments: [activeAccount, activeAccount]
                )
                for row in syncCompanyRows {
                    let cid: String = row["id"]
                    if liveCompanyIDs.contains(cid) { continue }
                    let pendingDelete = (row["pendingDelete"] as Int) != 0
                    if pendingDelete {
                        let rec = ItemRecord(
                            kind: ItemSyncKind.company,
                            id: cid,
                            version: ItemSyncVersion(revision: 2, writer: "mac-src"),
                            content: .empty,
                            tombstone: ItemTombstone(deletedAt: 2000, writer: "mac-src")
                        )
                        extraCompanyRecs.append(rec)
                    } else if let pendingRaw: String = row["pendingUpload"],
                              let pending = try? decoder.decode(ItemPendingUpload.self, from: Data(pendingRaw.utf8)) {
                        var snap = pending.snapshot
                        if snap.version == nil { snap.version = ItemSyncVersion(revision: 1, writer: "mac-src") }
                        extraCompanyRecs.append(snap)
                    } else if let accRaw: String = row["acceptedSnapshot"],
                              var acc = try? decoder.decode(ItemRecord.self, from: Data(accRaw.utf8)) {
                        if acc.version == nil { acc.version = ItemSyncVersion(revision: 1, writer: "mac-src") }
                        extraCompanyRecs.append(acc)
                    }
                }

                func buildPersonSnapshot(row: Row) throws -> ItemRecord {
                    let pid: String = row["id"]
                    var rec = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: 1, writer: "mac-src"))
                    rec.setField("email", value: .string(row["email"]), at: 1000, writer: "mac-src")
                    rec.setField("name", value: .string(row["name"]), at: 1000, writer: "mac-src")
                    rec.setField("role", value: .string(row["role"]), at: 1000, writer: "mac-src")
                    rec.setField("about", value: .string(row["about"]), at: 1000, writer: "mac-src")
                    if let lid: String = row["labelID"] {
                        rec.setField("labelID", value: .string(lid), at: 1000, writer: "mac-src")
                    }
                    if let cid: String = row["companyID"] {
                        rec.setField("companyID", value: .string(cid), at: 1000, writer: "mac-src")
                    } else {
                        rec.setField("companyID", value: .null, at: 1000, writer: "mac-src")
                    }
                    rec.setField("companyManual", value: .bool((row["companyManual"] as Int) != 0), at: 1000, writer: "mac-src")
                    rec.setField("createdAt", value: .string(row["createdAt"]), at: 1000, writer: "mac-src")
                    if let spaceID = try String.fetchOne(rawDB, sql: "SELECT spaceID FROM personSpaces WHERE personID = ?", arguments: [pid]) {
                        rec.setField("spaceID", value: .string(spaceID), at: 1000, writer: "mac-src")
                    }
                    return rec
                }

                var otherManualPeopleRecs: [ItemRecord] = []
                let manualRows = try Row.fetchAll(
                    rawDB,
                    sql: """
                        SELECT p.id, p.email, p.name, p.role, p.about, p.labelID, p.companyID, p.companyManual, p.createdAt
                        FROM people p
                        LEFT JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                        WHERE p.id <> ? AND p.companyManual = 1 AND p.companyID IS NOT NULL
                          AND (COALESCE(s.accountHash, '') = '' OR (? <> '' AND s.accountHash = ?))
                        ORDER BY p.id
                        """,
                    arguments: [personID.uuidString, activeAccount, activeAccount]
                )
                for row in manualRows {
                    otherManualPeopleRecs.append(try buildPersonSnapshot(row: row))
                }

                let targetRow = try XCTUnwrap(
                    Row.fetchOne(
                        rawDB,
                        sql: "SELECT id, email, name, role, about, labelID, companyID, companyManual, createdAt FROM people WHERE id = ?",
                        arguments: [personID.uuidString]
                    )
                )
                let savedPersonRec = try buildPersonSnapshot(row: targetRow)
                return (owners, liveCompanyRecs, extraCompanyRecs, otherManualPeopleRecs, savedPersonRec)
            }

            if !owners.isEmpty {
                var ownerRec = ItemRecord(kind: ItemSyncKind.ownerEmails, id: ItemSyncKind.ownerEmailsID, version: ItemSyncVersion(revision: 1, writer: "mac-src"))
                for email in owners {
                    ownerRec.upsertChild(
                        "emails",
                        strategy: .byID,
                        row: ItemChildRow(
                            id: email,
                            fields: ["email": ItemField(value: .string(email), stamp: .edited(updatedAt: 1000, writer: "mac-src"))]
                        )
                    )
                }
                _ = try peerStore.applyRemote(ownerRec)
            }
            for rec in liveCompanyRecs { _ = try peerStore.applyRemote(rec) }
            for rec in extraCompanyRecs { _ = try peerStore.applyRemote(rec) }
            for rec in otherManualPeopleRecs { _ = try peerStore.applyRemote(rec) }
            _ = try peerStore.applyRemote(savedPersonRec)

            let peerPerson = try peerDB.person(personID)
            if let peerPerson {
                XCTAssertEqual(
                    localPerson.companyID,
                    peerPerson.companyID,
                    "\(context): saved person \(localPerson.email) companyID on Mac 1 (\(String(describing: localPerson.companyID))) diverged from Mac 2 receive (\(String(describing: peerPerson.companyID)))"
                )
                XCTAssertEqual(
                    localPerson.companyManual,
                    peerPerson.companyManual,
                    "\(context): saved person \(localPerson.email) companyManual diverged from Mac 2 receive"
                )
                savedPersonPeerParityChecksCount += 1
            }
        }

        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-company-fuzz-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        var rngSeedList: [(index: Int, seed: UInt64)] = []
        for idx in seedOffset..<(seedOffset + seedCount) {
            let seed: UInt64 = idx == 0 ? 95863 : UInt64(100_000 + idx * 7919)
            rngSeedList.append((idx, seed))
        }

        for (seedIndex, seed) in rngSeedList {
            var rng = SplitMix64(state: seed)
            let dbCount = seedIndex.isMultiple(of: 2) ? 2 : 3
            let useDiskForRestart = seedIndex.isMultiple(of: 10) || (seedIndex % 18 == 3)
            let stripClaimStateMidTrial = seedIndex.isMultiple(of: 4)
            var mergedTargetsThisTrial: Set<UUID> = []
            var pinnedAutoDomainsThisTrial: Set<String> = []
            var strippedClaimStateThisTrial = false

            var urls: [URL?] = []
            var clocks: [ClockBox] = []
            var dbs: [AppDatabase] = []
            var stores: [ItemSyncStore] = []
            let server = MemoryItemServer()

            func openNode(_ index: Int) throws -> (AppDatabase, ItemSyncStore) {
                let clock = clocks[index]
                let db = try AppDatabase(url: urls[index], syncClock: { clock.now }, itemSyncEnabled: true)
                let store = ItemSyncStore(database: db, writer: "mac-\(index)", accountHash: "acct-1", enabled: true)
                try store.activateAccount()
                return (db, store)
            }

            let seedPreSyncPerson = (seedIndex % 6 == 4)
            for i in 0..<dbCount {
                urls.append(useDiskForRestart ? scratchDir.appendingPathComponent("s\(seed)-n\(i).sqlite") : nil)
                clocks.append(ClockBox(baseTime))
                if i == 0 && seedPreSyncPerson {
                    // Accumulate realistic sync-OFF data BEFORE first enablement:
                    // - a named company whose domain is removed while a non-manual person stays on it,
                    //   followed by a second person creating a new auto company on that domain,
                    // - a raw `www.` auto company,
                    // - a manual person link,
                    // - plus a pre-sync person whose auto company is merged after enablement.
                    let clock = clocks[0]
                    let db0 = try AppDatabase(url: urls[0], syncClock: { clock.now }, itemSyncEnabled: false)
                    let staleDom = domainPool[rng.int(4)]
                    let staleCo = try db0.createCompany(name: "LateOld-\(seed)", domains: [staleDom], at: baseTime)
                    _ = try db0.savePerson(email: "late1-\(seed)@\(staleDom)", PersonChanges(name: "Late One"), at: baseTime)
                    _ = try db0.savePerson(email: "lateman-\(seed)@\(staleDom)", PersonChanges(name: "Late Manual", company: .id(staleCo.id)), at: baseTime)
                    _ = try db0.updateCompany(staleCo.id, CompanyChanges(removeDomains: [staleDom]), at: baseTime.addingTimeInterval(0.2))
                    _ = try db0.savePerson(email: "late2-\(seed)@\(staleDom)", PersonChanges(name: "Late Two"), at: baseTime.addingTimeInterval(0.4))
                    _ = try db0.savePerson(email: "latewww-\(seed)@www.jade-\(seed).example", PersonChanges(name: "Late WWW"), at: baseTime.addingTimeInterval(0.5))
                    let preDom = domainPool[(rng.int(3) + 1) % 4]
                    let prePerson = try db0.savePerson(
                        email: "presync-\(seed)@\(preDom)",
                        PersonChanges(name: "PreSync \(seed)"),
                        at: baseTime.addingTimeInterval(0.6)
                    ).person
                    let preAutoID = try XCTUnwrap(prePerson.companyID)

                    // First enablement runs one-time full reconcile in a single transaction.
                    let store0 = ItemSyncStore(database: db0, writer: "mac-0", accountHash: "acct-1", enabled: true)
                    try store0.activateAccount()

                    // Upload all pre-sync items (plus merge preAutoID -> targetCo so pre-sync merge path is exercised too).
                    if try db0.company(preAutoID) != nil {
                        let targetCo = try db0.createCompany(name: "PreTarget-\(seed)", at: baseTime.addingTimeInterval(1))
                        _ = try db0.mergeCompanies(into: targetCo.id, from: preAutoID, at: baseTime.addingTimeInterval(2))
                        mergesCount += 1
                        mergedTargetsThisTrial.insert(targetCo.id)
                    }
                    // Queue remaining untouched pre-sync companies/people as an initial full-database upload.
                    for co in try db0.companies() {
                        if let rec = try store0.prepareUpload(kind: ItemSyncKind.company, id: co.id.uuidString) {
                            server.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                            try store0.confirmUpload(rec)
                        }
                    }
                    for p in try db0.people(now: baseTime).map(\.person) {
                        if let rec = try store0.prepareUpload(kind: ItemSyncKind.person, id: p.id.uuidString) {
                            server.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                            try store0.confirmUpload(rec)
                        }
                    }
                    preSyncPeopleTrialsCount += 1
                    lateStartWithStaleLinksCount += 1
                    dbs.append(db0)
                    stores.append(store0)
                } else {
                    let (db, store) = try openNode(i)
                    dbs.append(db)
                    stores.append(store)
                }
            }
            defer {
                if useDiskForRestart {
                    for url in urls.compactMap({ $0 }) {
                        try? FileManager.default.removeItem(at: url)
                        try? FileManager.default.removeItem(atPath: url.path + "-wal")
                        try? FileManager.default.removeItem(atPath: url.path + "-shm")
                    }
                }
            }

            let stepCount = 26
            let setupThreeWaySameDomain = dbCount == 3 && (seedIndex % 6 == 1)
            let setupDeleteVsEditWithUnsentLink = dbCount == 3 && (seedIndex % 6 == 3)
            let setupMergeVsRemoteManualPin = (seedIndex % 6 == 2)
            var ranThreeWayMerge = false
            var ranDeleteVsEditScenario = false
            var ranMergeVsRemoteManualPin = false
            var unlinkedImportedPeople: [(nodeIdx: Int, personID: UUID, email: String, name: String)] = []
            for step in 1...stepCount {
                let at = baseTime.addingTimeInterval(Double(step * 10 + rng.int(5)))
                let nodeIdx = rng.int(dbCount)
                clocks[nodeIdx].now = at
                let db = dbs[nodeIdx]

                // Stress 3+ competing named companies on the same domain + merge between them.
                if setupThreeWaySameDomain && !ranThreeWayMerge && step == 1 {
                    let dom = domainPool[rng.int(domainPool.count)]
                    let c0 = try? dbs[0].createCompany(name: "TriA-\(seed)", domains: [dom], at: at)
                    let c1 = try? dbs[1].createCompany(name: "TriB-\(seed)", domains: [dom], at: at)
                    let c2 = try? dbs[2].createCompany(name: "TriC-\(seed)", domains: rng.bool() ? [dom] : [], at: at)
                    _ = try? dbs[0].savePerson(email: "tri-\(seed)@\(dom)", PersonChanges(name: "Tri Emp"), at: at)
                    if let c0, let c1, let c2 {
                        threeWaySameDomainTrialsCount += 1
                        try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 8)
                        let triIDs = [c0.id, c1.id, c2.id].sorted { $0.uuidString < $1.uuidString }
                        let mergeNode = rng.int(dbCount)
                        let mergeAt = at.addingTimeInterval(3)
                        clocks[mergeNode].now = mergeAt
                        // Merge smallest ID (winner) into largest ID while middle ID competes on `dom`.
                        if (try? dbs[mergeNode].mergeCompanies(into: triIDs[2], from: triIDs[0], at: mergeAt)) != nil {
                            mergesCount += 1
                            threeWaySameDomainMergesCount += 1
                            mergedTargetsThisTrial.insert(triIDs[2])
                        }
                    }
                    ranThreeWayMerge = true
                    continue
                }

                // Stress delete vs concurrent edit on a synced company while a 3rd Mac holds an
                // unsent manual person link to that company (including across restart on disk trials).
                if setupDeleteVsEditWithUnsentLink && !ranDeleteVsEditScenario && step == 12 {
                    let setupAt = at
                    clocks[0].now = setupAt
                    if let targetCo = try? dbs[0].createCompany(name: "RaceCo-\(seed)", at: setupAt) {
                        try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 8)
                        let actionAt = setupAt.addingTimeInterval(2)
                        clocks[0].now = actionAt
                        clocks[1].now = actionAt
                        clocks[2].now = actionAt.addingTimeInterval(1)
                        try? dbs[0].deleteCompany(targetCo.id)
                        manualDeletesCount += 1
                        let pinnedPerson = try? dbs[1].savePerson(
                            email: "unsent-\(seed)@other.example",
                            PersonChanges(name: "Unsent Pin", company: .id(targetCo.id)),
                            at: actionAt
                        ).person
                        _ = try? dbs[2].updateCompany(
                            targetCo.id,
                            CompanyChanges(name: "RaceCo-Revived-\(seed)"),
                            at: actionAt.addingTimeInterval(1)
                        )
                        // Node 0 pushes deletion; Node 1 pulls deletion before pushing its unsent person.
                        try server.push(from: stores[0])
                        try server.pull(into: stores[1], reverseOrder: rng.bool())
                        if let pinnedPerson {
                            XCTAssertNil(try dbs[1].company(targetCo.id), "seed=\(seed): deleted company must disappear on node 1")
                            XCTAssertNil(try dbs[1].person(pinnedPerson.id)?.companyID, "seed=\(seed): no dangling link on node 1")
                        }
                        if useDiskForRestart {
                            let (reopenedDB, reopenedStore) = try openNode(1)
                            dbs[1] = reopenedDB
                            stores[1] = reopenedStore
                            deleteVsEditWithRestartCount += 1
                        }
                        if rng.bool() {
                            // Half the time, Node 1 even pushes its person while the company is still deleted.
                            try server.push(from: stores[1])
                        }
                        // Node 2 pulls deletion, merges its winning concurrent edit, and pushes the revived company;
                        // Node 1 pulls the revived company.
                        try server.pull(into: stores[2], reverseOrder: rng.bool())
                        try server.push(from: stores[2])
                        try server.pull(into: stores[1], reverseOrder: rng.bool())
                        if let pinnedPerson {
                            XCTAssertEqual(
                                try dbs[1].person(pinnedPerson.id)?.companyID,
                                targetCo.id,
                                "seed=\(seed): unsent manual link must return with revived company"
                            )
                        }
                        deleteVsEditWithUnsentManualLinkCount += 1
                    }
                    ranDeleteVsEditScenario = true
                    continue
                }

                // Stress concurrent manual pin on Mac 0 vs later merge of auto-linked company on Mac 1.
                if setupMergeVsRemoteManualPin && !ranMergeVsRemoteManualPin && step == 6 {
                    let setupAt = at
                    clocks[0].now = setupAt
                    let dom = "pinmerge-\(seed).example"
                    if let sourceCo = try? dbs[0].createCompany(name: "PinSrc-\(seed)", domains: [dom], at: setupAt),
                       let targetCo = try? dbs[0].createCompany(name: "PinDst-\(seed)", at: setupAt),
                       let acmeCo = try? dbs[0].createCompany(name: "PinAcme-\(seed)", at: setupAt),
                       let emp = try? dbs[0].savePerson(email: "emp-\(seed)@\(dom)", PersonChanges(name: "Emp"), at: setupAt).person {
                        try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 8)
                        let pinAt = setupAt.addingTimeInterval(2)
                        let mergeAt = setupAt.addingTimeInterval(6)
                        clocks[0].now = pinAt
                        clocks[1].now = mergeAt
                        _ = try? dbs[0].updatePerson(emp.id, PersonChanges(company: .id(acmeCo.id)), at: pinAt)
                        if (try? dbs[1].mergeCompanies(into: targetCo.id, from: sourceCo.id, at: mergeAt)) != nil {
                            mergesCount += 1
                            mergedTargetsThisTrial.insert(targetCo.id)
                            try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 8)
                            for idx in 0..<dbCount {
                                XCTAssertEqual(
                                    try dbs[idx].person(emp.id)?.companyID,
                                    acmeCo.id,
                                    "seed=\(seed) node=\(idx): merge must not overwrite remote manual company choice"
                                )
                                XCTAssertEqual(
                                    try dbs[idx].person(emp.id)?.companyManual,
                                    true,
                                    "seed=\(seed) node=\(idx): remote manual flag must survive merge"
                                )
                            }
                            mergeVsRemoteManualPinCount += 1
                        }
                    }
                    ranMergeVsRemoteManualPin = true
                    continue
                }

                // Simulate starting from an upgraded database without `syncCompanyDomainClaims`
                // once some synced state exists (verifying backfill from `companyDomains` + `syncItems`).
                if stripClaimStateMidTrial && !strippedClaimStateThisTrial && step == 10 {
                    try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 8)
                    for nodeDB in dbs {
                        try await nodeDB.writer.write { rawDB in
                            try rawDB.execute(sql: "DROP TABLE IF EXISTS syncCompanyDomainClaims")
                        }
                        try nodeDB.configureItemSyncTracking(enabled: true)
                    }
                    strippedClaimStateThisTrial = true
                    clearedClaimStateTrials += 1
                }

                switch rng.int(22) {
                case 0, 1:
                    // Create or edit person (including www., mixed case, voice.invalid speakers, and new employees after auto-pin).
                    let email: String
                    if !pinnedAutoDomainsThisTrial.isEmpty && rng.bool(),
                       let pinnedDom = pinnedAutoDomainsThisTrial.sorted().randomElement(using: &rng) {
                        email = "joiner-\(step)@\(rng.bool() ? "www." : "")\(pinnedDom)"
                        newEmployeeAfterPinCount += 1
                    } else {
                        email = emailPool[rng.int(emailPool.count)]
                    }
                    if email.lowercased().contains("@www.") { wwwEmailsCount += 1 }
                    if email != email.lowercased() { mixedCaseEmailsCount += 1 }
                    if email.lowercased().hasSuffix("@voice.invalid") { voiceInvalidSpeakersCount += 1 }
                    if let saved = try? db.savePerson(
                        email: email,
                        PersonChanges(name: "P-\(seed)-\(step)", role: rng.bool() ? "R-\(step)" : nil),
                        at: at
                    ).person {
                        unlinkedImportedPeople.removeAll { $0.nodeIdx == nodeIdx && $0.personID == saved.id }
                        try assertSavedPersonMatchesPeerReceive(
                            personID: saved.id,
                            on: db,
                            activeAccount: "acct-1",
                            at: at,
                            context: "seed=\(seed) step=\(step) case=savePerson"
                        )
                    }
                case 2:
                    // Manual company choice: assign existing company (favoring auto companies to stress Finding 5/6),
                    // create named, or clear (.none).
                    let existingPeople = try db.people(now: at).map(\.person)
                    if let victim = existingPeople.randomElement(using: &rng) {
                        let allCompanies = try db.companies()
                        let autoCompanies = allCompanies.filter(\.auto)
                        let choice: PersonCompanyChange
                        switch rng.int(4) {
                        case 0:
                            choice = .none
                        case 1:
                            if let autoCo = autoCompanies.randomElement(using: &rng) {
                                choice = .id(autoCo.id)
                                autoCompanyManualPinsCount += 1
                                for dom in autoCo.domains { pinnedAutoDomainsThisTrial.insert(dom) }
                            } else if let co = allCompanies.randomElement(using: &rng) {
                                choice = .id(co.id)
                            } else {
                                choice = .create("Pinned-\(seed)-\(step)")
                            }
                        case 2:
                            if let co = allCompanies.randomElement(using: &rng) {
                                choice = .id(co.id)
                                if co.auto {
                                    autoCompanyManualPinsCount += 1
                                    for dom in co.domains { pinnedAutoDomainsThisTrial.insert(dom) }
                                }
                            } else {
                                choice = .create("Pinned-\(seed)-\(step)")
                            }
                        default:
                            choice = .create("Pinned-\(seed)-\(step)")
                        }
                        if let updated = try? db.updatePerson(victim.id, PersonChanges(company: choice), at: at) {
                            unlinkedImportedPeople.removeAll { $0.nodeIdx == nodeIdx && $0.personID == updated.id }
                            try assertSavedPersonMatchesPeerReceive(
                                personID: updated.id,
                                on: db,
                                activeAccount: "acct-1",
                                at: at,
                                context: "seed=\(seed) step=\(step) case=manualCompany"
                            )
                        }
                    }
                case 3:
                    // Delete person: either an unsynced person that exists only on this node, or
                    // a settled synced person deleted on all nodes (no meetings, no in-flight upload).
                    let existingPeople = try db.people(now: at).map(\.person)
                    if let victim = existingPeople.randomElement(using: &rng) {
                        let key = ItemSyncKey(kind: ItemSyncKind.person, id: victim.id.uuidString)
                        let anyPendingOrDirtyElsewhere = try dbs.enumerated().contains { idx, nodeDB in
                            let st = try nodeDB.syncItemState(kind: ItemSyncKind.person, id: victim.id.uuidString)
                            if st?.baseline?.pendingUpload != nil { return true }
                            return idx != nodeIdx && (st?.dirty == true)
                        }
                        if server.records[key] == nil && !anyPendingOrDirtyElsewhere {
                            let existsElsewhere = try dbs.enumerated().contains { idx, nodeDB in
                                guard idx != nodeIdx else { return false }
                                return try nodeDB.person(victim.id) != nil
                            }
                            if !existsElsewhere {
                                try? db.deletePerson(victim.id)
                            }
                        } else if server.records[key] != nil && !anyPendingOrDirtyElsewhere {
                            let allCleanAndDeletable = try dbs.allSatisfy { nodeDB in
                                let st = try nodeDB.syncItemState(kind: ItemSyncKind.person, id: victim.id.uuidString)
                                if st?.dirty == true || st?.baseline?.pendingUpload != nil { return false }
                                return try nodeDB.writer.read { rawDB in
                                    (try Int.fetchOne(rawDB, sql: "SELECT count(*) FROM meetingPeople WHERE personID = ?", arguments: [victim.id.uuidString]) ?? 0) == 0
                                }
                            }
                            if allCleanAndDeletable {
                                for nodeDB in dbs {
                                    try? nodeDB.deletePerson(victim.id)
                                }
                                server.records.removeValue(forKey: key)
                            }
                        }
                    }
                case 4:
                    // Create manual company with name and 0-2 domains.
                    let domainCount = rng.int(3)
                    var domains: [String] = []
                    for _ in 0..<domainCount {
                        let d = domainPool[rng.int(domainPool.count)]
                        if !domains.contains(d) { domains.append(d) }
                    }
                    _ = try? db.createCompany(
                        name: "Co-\(seed)-\(nodeIdx)-\(step)",
                        description: rng.bool() ? "Desc-\(step)" : "",
                        domains: domains,
                        at: at
                    )
                case 5:
                    // Rename / describe existing company (including auto -> manual upgrade).
                    if let co = try db.companies().randomElement(using: &rng) {
                        _ = try? db.updateCompany(
                            co.id,
                            CompanyChanges(
                                name: rng.bool() ? "Named-\(seed)-\(nodeIdx)-\(step)" : nil,
                                description: "Updated-\(step)"
                            ),
                            at: at
                        )
                    }
                case 6:
                    // Add or remove a domain on an existing company (prefer merged targets to test domain removal after merge).
                    let allCompanies = try db.companies()
                    let mergedCandidate = allCompanies.first { mergedTargetsThisTrial.contains($0.id) && !$0.domains.isEmpty }
                    if let co = (mergedCandidate != nil && rng.bool()) ? mergedCandidate : allCompanies.randomElement(using: &rng) {
                        if !co.domains.isEmpty && (mergedTargetsThisTrial.contains(co.id) || rng.bool() || co.domains.count > 1) {
                            let target = co.domains[rng.int(co.domains.count)]
                            let fallbackName = co.name.isEmpty && co.domains.count == 1 ? "Kept-\(seed)-\(step)" : nil
                            let beforeOwners = Dictionary(uniqueKeysWithValues: allCompanies.flatMap { c in c.domains.map { ($0, c.id) } })
                            if (try? db.updateCompany(
                                co.id,
                                CompanyChanges(name: fallbackName, removeDomains: [target]),
                                at: at
                            )) != nil {
                                if mergedTargetsThisTrial.contains(co.id) {
                                    domainRemovalsAfterMergeCount += 1
                                }
                                let afterOwners = Dictionary(uniqueKeysWithValues: (try db.companies()).flatMap { c in c.domains.map { ($0, c.id) } })
                                if let newOwner = afterOwners[target], newOwner != beforeOwners[target] {
                                    domainTransfersOnDeleteOrDropCount += 1
                                }
                            }
                        } else {
                            let addDom = domainPool[rng.int(domainPool.count)]
                            _ = try? db.updateCompany(co.id, CompanyChanges(addDomains: [addDom]), at: at)
                        }
                    }
                case 7:
                    // Merge two companies (covering both manual->manual and auto->manual, both ID orders).
                    let allCompanies = try db.companies()
                    if allCompanies.count >= 2 {
                        let firstIdx = rng.int(allCompanies.count)
                        var secondIdx = rng.int(allCompanies.count - 1)
                        if secondIdx >= firstIdx { secondIdx += 1 }
                        let c1 = allCompanies[firstIdx]
                        let c2 = allCompanies[secondIdx]
                        let into = (!c1.auto && c2.auto) ? c1 : c2
                        let from = (into.id == c1.id) ? c2 : c1
                        if (try? db.mergeCompanies(into: into.id, from: from.id, at: at)) != nil {
                            mergesCount += 1
                            mergedTargetsThisTrial.insert(into.id)
                        }
                    }
                case 8:
                    // Manual deletion of an empty company (`deleteCompany`).
                    let allCompanies = try db.companies()
                    let peopleByCompany = Dictionary(grouping: try db.people(now: at).map(\.person), by: \.companyID)
                    let emptyCompanies = allCompanies.filter { (peopleByCompany[$0.id] ?? []).isEmpty }
                    if let victim = emptyCompanies.randomElement(using: &rng) {
                        let victimDomains = victim.domains
                        if (try? db.deleteCompany(victim.id)) != nil {
                            manualDeletesCount += 1
                            if !victimDomains.isEmpty {
                                let afterOwners = Dictionary(uniqueKeysWithValues: (try db.companies()).flatMap { c in c.domains.map { ($0, c.id) } })
                                if victimDomains.contains(where: { afterOwners[$0] != nil }) {
                                    domainTransfersOnDeleteOrDropCount += 1
                                }
                            }
                        }
                    }
                case 9:
                    // Calendar reconcile: discover participants (and occasionally learn owner's second address).
                    let email = emailPool[rng.int(emailPool.count)]
                    if email.lowercased().contains("@www.") { wwwEmailsCount += 1 }
                    if email != email.lowercased() { mixedCaseEmailsCount += 1 }
                    var owners = ["owner@own.example"]
                    if rng.int(5) == 0 {
                        owners.append("owner.alt@second.example")
                    }
                    let evt = peopleEvent(
                        "fuzz-cal-\(seed)-\(nodeIdx)-\(step)",
                        baseTime.addingTimeInterval(-Double(step * 600)),
                        participants: [person(email, "Cal \(step)")],
                        owner: owners
                    )
                    _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db).reconcile(context)
                case 10, 11, 12:
                    // Push from a random node (half with lost response!).
                    try server.push(from: stores[nodeIdx], loseResponse: rng.bool())
                case 13, 14:
                    // Pull into a random node in forward, reverse, or shuffled partial/full order.
                    var keys = Array(server.records.keys.sorted())
                    switch rng.int(3) {
                    case 0: break
                    case 1: keys.reverse()
                    default: keys.shuffle(using: &rng)
                    }
                    let limit = rng.bool() ? keys.count : max(1, keys.count / 2)
                    for key in keys.prefix(limit) {
                        if let rec = server.records[key] {
                            _ = try stores[nodeIdx].applyRemote(rec)
                        }
                    }
                case 15:
                    // Simulated restart on disk-backed trials (or partial pull on in-memory trials).
                    if useDiskForRestart {
                        let (reopenedDB, reopenedStore) = try openNode(nodeIdx)
                        dbs[nodeIdx] = reopenedDB
                        stores[nodeIdx] = reopenedStore
                    } else {
                        try server.pull(into: stores[nodeIdx], reverseOrder: rng.bool())
                    }
                case 16:
                    // Real SyncMeetingTransfer export + import introducing a participant on a work domain,
                    // followed by peer sync and peer role edit (including receiver-already-unlinked check).
                    let importDomains = domainPool.filter { $0 != "voice.invalid" }
                    let chosenDomain: String
                    if let existingCo = (try db.companies()).filter({ !$0.domains.isEmpty }).randomElement(using: &rng),
                       let coDom = existingCo.domains.randomElement(using: &rng),
                       rng.bool() {
                        chosenDomain = coDom
                    } else {
                        chosenDomain = importDomains[rng.int(importDomains.count)]
                    }
                    let importEmail = "imported-\(seed)-\(nodeIdx)-\(step)@\(chosenDomain)"
                    let importID = AppDatabase.personID(for: importEmail)
                    let importName = "Imported \(step)"
                    if try db.person(importID) == nil {
                        try await exportAndImportMeeting(
                            email: importEmail,
                            name: importName,
                            into: db,
                            accountHash: "acct-1",
                            localWriter: "mac-\(nodeIdx)",
                            tag: "\(seed)-\(nodeIdx)-\(step)",
                            at: at
                        )
                        meetingImportParticipantsCount += 1
                        let peerIdx = (nodeIdx + 1) % dbCount
                        if rng.bool() {
                            // Full sync, then peer edits role and full sync again (exact Blocker 1 flow),
                            // plus optionally test receiver-already-unlinked card before peer edit.
                            try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 10)
                            try assertAllPeopleCompanyLinksEqual(dbs, activeAccount: "acct-1", context: "seed=\(seed) step=\(step) afterImportSync")
                            if rng.bool(), try dbs[nodeIdx].person(importID)?.companyManual == false {
                                // Plant receiver `nodeIdx` with pre-existing unlinked local row (without
                                // altering acceptedSnapshot), then have peer edit role and sync.
                                try dbs[nodeIdx].writer.writeWithoutAutoPersonReconcile { rawDB in
                                    try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                                    defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                                    try rawDB.execute(sql: "UPDATE people SET companyID = NULL WHERE id = ?", arguments: [importID.uuidString])
                                }
                                receiverUnlinkedPeerEditChecksCount += 1
                            }
                            let peerAt = at.addingTimeInterval(2)
                            clocks[peerIdx].now = peerAt
                            _ = try dbs[peerIdx].updatePerson(importID, PersonChanges(role: "PeerRole-\(step)"), at: peerAt)
                            try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 10)
                            try assertAllPeopleCompanyLinksEqual(dbs, activeAccount: "acct-1", context: "seed=\(seed) step=\(step) afterPeerRoleEdit")
                        } else {
                            unlinkedImportedPeople.append((nodeIdx: nodeIdx, personID: importID, email: importEmail, name: importName))
                        }
                    }
                case 17:
                    // Edit ONLY role or ONLY about (note/description) on an existing person (preferring an imported person).
                    let candidate: PersonRecord?
                    if let pending = unlinkedImportedPeople.first(where: { $0.nodeIdx == nodeIdx }),
                       let found = try db.person(pending.personID) {
                        candidate = found
                    } else {
                        candidate = (try db.people(now: at).map(\.person)).randomElement(using: &rng)
                    }
                    if let target = candidate {
                        let editRoleOnly = rng.bool()
                        let changes = editRoleOnly
                            ? PersonChanges(role: "RoleOnly-\(seed)-\(step)")
                            : PersonChanges(about: "NoteOnly-\(seed)-\(step)")
                        let saved: PersonRecord?
                        if rng.bool() && !target.email.hasSuffix("@voice.invalid") {
                            saved = try? db.savePerson(email: target.email, changes, at: at).person
                        } else {
                            saved = try? db.updatePerson(target.id, changes, at: at)
                        }
                        if let saved {
                            unlinkedImportedPeople.removeAll { $0.nodeIdx == nodeIdx && $0.personID == saved.id }
                            metadataOnlyPersonSavesCount += 1
                            try assertSavedPersonMatchesPeerReceive(
                                personID: saved.id,
                                on: db,
                                activeAccount: "acct-1",
                                at: at,
                                context: "seed=\(seed) step=\(step) case=metadataOnly(\(editRoleOnly ? "role" : "about"))"
                            )
                        }
                    }
                case 19:
                    // UI path: assign a space, delete via `deleteSpaceRestorably`, and optionally Undo restore.
                    let existingPeople = try db.people(now: at).map(\.person)
                    if let target = existingPeople.randomElement(using: &rng),
                       let space = try? db.createSpace(name: "FuzzSp-\(seed)-\(nodeIdx)-\(step)", at: at) {
                        try? db.setPersonSpace(space.id, person: target.id)
                        if let restore = try? db.deleteSpaceRestorably(space.id) {
                            deleteSpaceRestorablyTrialsCount += 1
                            try assertSavedPersonMatchesPeerReceive(
                                personID: target.id,
                                on: db,
                                activeAccount: "acct-1",
                                at: at,
                                context: "seed=\(seed) step=\(step) case=deleteSpaceRestorably"
                            )
                            if rng.bool() {
                                clocks[nodeIdx].now = at.addingTimeInterval(1)
                                try? restore()
                                undoSpaceRestoreTrialsCount += 1
                                try assertSavedPersonMatchesPeerReceive(
                                    personID: target.id,
                                    on: db,
                                    activeAccount: "acct-1",
                                    at: at.addingTimeInterval(1),
                                    context: "seed=\(seed) step=\(step) case=undoDeleteSpaceRestorably"
                                )
                            }
                        }
                    }
                case 20:
                    // UI path: assign a label and delete it via `deleteLabel`.
                    let existingPeople = try db.people(now: at).map(\.person)
                    if let target = existingPeople.randomElement(using: &rng),
                       let label = try? db.createLabel(name: "FuzzLbl-\(seed)-\(nodeIdx)-\(step)", at: at) {
                        _ = try? db.updatePerson(target.id, PersonChanges(label: .id(label.id)), at: at)
                        try? db.deleteLabel(label.id)
                        deleteLabelTrialsCount += 1
                        try assertSavedPersonMatchesPeerReceive(
                            personID: target.id,
                            on: db,
                            activeAccount: "acct-1",
                            at: at,
                            context: "seed=\(seed) step=\(step) case=deleteLabel"
                        )
                    }
                default:
                    // Re-save the existing name on a person, OR re-save an existing domain on an own-account company.
                    let pendingOnNode = unlinkedImportedPeople.first(where: { $0.nodeIdx == nodeIdx })
                    if rng.int(3) == 0,
                       let co = (try db.companies()).filter({ !$0.domains.isEmpty }).randomElement(using: &rng),
                       let existingDom = co.domains.randomElement(using: &rng) {
                        _ = try? db.updateCompany(co.id, CompanyChanges(addDomains: [existingDom]), at: at)
                        existingDomainResavesCount += 1
                        // Any unlinked imported people on `existingDom` on this node are now linked by domain re-save.
                        for idx in stride(from: unlinkedImportedPeople.count - 1, through: 0, by: -1) {
                            let entry = unlinkedImportedPeople[idx]
                            if entry.nodeIdx == nodeIdx, ItemSyncStore.syncWorkDomain(email: entry.email) == existingDom {
                                unlinkedImportedPeople.remove(at: idx)
                                try assertSavedPersonMatchesPeerReceive(
                                    personID: entry.personID,
                                    on: db,
                                    activeAccount: "acct-1",
                                    at: at,
                                    context: "seed=\(seed) step=\(step) case=resaveExistingDomain"
                                )
                            }
                        }
                    } else {
                        let candidate: PersonRecord?
                        if let pendingOnNode, let found = try db.person(pendingOnNode.personID) {
                            candidate = found
                        } else {
                            candidate = (try db.people(now: at).map(\.person)).randomElement(using: &rng)
                        }
                        if let target = candidate {
                            let changes = PersonChanges(name: target.name)
                            let saved: PersonRecord?
                            if rng.bool() && !target.email.hasSuffix("@voice.invalid") {
                                saved = try? db.savePerson(email: target.email, changes, at: at).person
                            } else {
                                saved = try? db.updatePerson(target.id, changes, at: at)
                            }
                            if let saved {
                                unlinkedImportedPeople.removeAll { $0.nodeIdx == nodeIdx && $0.personID == saved.id }
                                sameNamePersonSavesCount += 1
                                try assertSavedPersonMatchesPeerReceive(
                                    personID: saved.id,
                                    on: db,
                                    activeAccount: "acct-1",
                                    at: at,
                                    context: "seed=\(seed) step=\(step) case=sameNameSave"
                                )
                            }
                        }
                    }
                }
            }

            // Any meeting-imported participant that was not saved during the random steps gets a
            // follow-up metadata/same-name save (or existing-domain re-save) before final convergence,
            // comparing its company link against peer receive immediately after saving.
            let flushAt = baseTime.addingTimeInterval(Double((stepCount + 1) * 10))
            for entry in unlinkedImportedPeople {
                let nodeDB = dbs[entry.nodeIdx]
                guard let current = try nodeDB.person(entry.personID) else { continue }
                clocks[entry.nodeIdx].now = flushAt
                let flushVariant = rng.int(3)
                if flushVariant == 0 {
                    _ = try nodeDB.updatePerson(current.id, PersonChanges(role: "FlushRole-\(seed)"), at: flushAt)
                    metadataOnlyPersonSavesCount += 1
                } else if flushVariant == 1 {
                    _ = try nodeDB.updatePerson(current.id, PersonChanges(about: "FlushNote-\(seed)"), at: flushAt)
                    metadataOnlyPersonSavesCount += 1
                } else {
                    _ = try nodeDB.savePerson(email: current.email, PersonChanges(name: current.name), at: flushAt)
                    sameNamePersonSavesCount += 1
                }
                try assertSavedPersonMatchesPeerReceive(
                    personID: current.id,
                    on: nodeDB,
                    activeAccount: "acct-1",
                    at: flushAt,
                    context: "seed=\(seed) flushImported variant=\(flushVariant)"
                )
            }

            // Final convergence across all nodes (using randomized pull order).
            try server.converge(stores, reversePullOrder: rng.bool(), maxRounds: 15)
            try assertAllPeopleCompanyLinksEqual(dbs, activeAccount: "acct-1", context: "seed=\(seed) finalConverge")

            // Verify invariants across every node.
            let refCompanies = try canonicalCompanies(dbs[0])
            let refPeople = try canonicalPeople(dbs[0], now: baseTime)
            let refOwners = try dbs[0].ownerProfile().emails

            for i in 0..<dbCount {
                let companies = try canonicalCompanies(dbs[i])
                let people = try canonicalPeople(dbs[i], now: baseTime)
                let owners = try dbs[i].ownerProfile().emails

                XCTAssertEqual(companies, refCompanies, "seed=\(seed) dbCount=\(dbCount) node=\(i): companies diverged")
                XCTAssertEqual(people, refPeople, "seed=\(seed) dbCount=\(dbCount) node=\(i): people diverged")
                XCTAssertEqual(owners, refOwners, "seed=\(seed) dbCount=\(dbCount) node=\(i): ownerEmails diverged")

                let byID = Dictionary(uniqueKeysWithValues: companies.map { ($0.id, $0) })
                var domainToCompany: [String: UUID] = [:]
                for co in companies {
                    for domain in co.domains {
                        XCTAssertNil(domainToCompany[domain], "seed=\(seed) node=\(i): duplicate domain \(domain)")
                        domainToCompany[domain] = co.id
                    }
                }

                var linkedCompanyIDs: Set<UUID> = []
                for p in people {
                    if let cid = p.companyID {
                        XCTAssertNotNil(byID[cid], "seed=\(seed) node=\(i): dangling companyID \(cid) on \(p.email)")
                        linkedCompanyIDs.insert(cid)
                    }
                    if !p.companyManual {
                        let expectedID = ItemSyncStore.syncWorkDomain(email: p.email).flatMap { domainToCompany[$0] }
                        XCTAssertEqual(p.companyID, expectedID, "seed=\(seed) node=\(i): AC12 violated for \(p.email)")
                    }
                }

                for co in companies where co.auto && co.name.isEmpty && co.description.isEmpty && co.logo == nil {
                    XCTAssertTrue(
                        linkedCompanyIDs.contains(co.id),
                        "seed=\(seed) node=\(i): empty auto company remained: \(co)"
                    )
                    if co.domains.isEmpty {
                        // A surviving auto company may only lack its domain if another surviving company owns it.
                        let claimed = try await dbs[i].writer.read { rawDB in
                            try ItemSyncStore.loadEffectiveClaimedCompanyDomains(
                                for: co.id.uuidString,
                                activeDomains: co.domains,
                                in: rawDB
                            )
                        }
                        for dom in claimed {
                            XCTAssertNotNil(
                                domainToCompany[dom],
                                "seed=\(seed) node=\(i): surviving auto company \(co.id) lost domain \(dom) with no surviving owner"
                            )
                        }
                    }
                }
            }

            // Quiescence: repeat sync must upload 0 records.
            XCTAssertEqual(
                try server.converge(stores, reversePullOrder: true),
                0,
                "seed=\(seed) dbCount=\(dbCount): repeat sync uploaded records"
            )

            // Delivery-order invariance & fast-vs-full parity: two fresh Macs receiving the final
            // server snapshot in identical shuffled order (one with fast paths, one forcing full
            // reconciliation) must arrive at the exact same database state without uploading.
            if seedIndex.isMultiple(of: 5) {
                let freshFastDB = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let freshFastStore = ItemSyncStore(database: freshFastDB, writer: "mac-fresh", accountHash: "acct-1", enabled: true, skipFastPaths: false)
                try freshFastStore.activateAccount()

                let freshFullDB = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let freshFullStore = ItemSyncStore(database: freshFullDB, writer: "mac-fresh", accountHash: "acct-1", enabled: true, skipFastPaths: true)
                try freshFullStore.activateAccount()

                var shuffledKeys = Array(server.records.keys.sorted())
                shuffledKeys.shuffle(using: &rng)
                for key in shuffledKeys {
                    if let rec = server.records[key] {
                        let resFast = try freshFastStore.applyRemote(rec)
                        let resFull = try freshFullStore.applyRemote(rec)
                        XCTAssertFalse(resFast.needsUpload, "seed=\(seed): fresh delivery should not echo")
                        XCTAssertEqual(resFast, resFull, "seed=\(seed): fast vs full applyRemote result diverged")
                    }
                }
                let fastCompanies = try canonicalCompanies(freshFastDB)
                let fullCompanies = try canonicalCompanies(freshFullDB)
                let fastPeople = try canonicalPeople(freshFastDB, now: baseTime)
                let fullPeople = try canonicalPeople(freshFullDB, now: baseTime)
                XCTAssertEqual(fastCompanies, refCompanies, "seed=\(seed): fresh shuffled delivery companies diverged")
                XCTAssertEqual(fastPeople, refPeople, "seed=\(seed): fresh shuffled delivery people diverged")
                XCTAssertEqual(fastCompanies, fullCompanies, "seed=\(seed): fast vs full companies diverged")
                XCTAssertEqual(fastPeople, fullPeople, "seed=\(seed): fast vs full people diverged")
                let fastClaims = try await freshFastDB.writer.read { rawDB in
                    try Row.fetchAll(rawDB, sql: "SELECT domain, companyID, position FROM syncCompanyDomainClaims ORDER BY domain, companyID")
                        .map { "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)" }
                }
                let fullClaims = try await freshFullDB.writer.read { rawDB in
                    try Row.fetchAll(rawDB, sql: "SELECT domain, companyID, position FROM syncCompanyDomainClaims ORDER BY domain, companyID")
                        .map { "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)" }
                }
                XCTAssertEqual(fastClaims, fullClaims, "seed=\(seed): fast vs full syncCompanyDomainClaims diverged")
                XCTAssertTrue(try freshFastStore.preparePendingUploads().isEmpty, "seed=\(seed): fresh shuffled delivery left pending uploads")
                XCTAssertTrue(try freshFullStore.preparePendingUploads().isEmpty, "seed=\(seed): full fresh delivery left pending uploads")
                fastVsFullParityChecksCount += 1
            }

            // Account switch X -> Y -> X -> Y isolation check on a subset of seeds:
            // verify foreign-account cards stay bit-for-bit untouched across account switches,
            // disable/re-enable full reconciliation, and peer sync.
            if seedIndex % 10 == 7 {
                let switchURL = scratchDir.appendingPathComponent("switch-\(seed).sqlite")
                defer {
                    try? FileManager.default.removeItem(at: switchURL)
                    try? FileManager.default.removeItem(atPath: switchURL.path + "-wal")
                    try? FileManager.default.removeItem(atPath: switchURL.path + "-shm")
                }
                let swDom = "switch-\(seed).example"
                let serverX = MemoryItemServer()
                let serverY = MemoryItemServer()

                let db1X = try AppDatabase(url: switchURL, syncClock: { baseTime }, itemSyncEnabled: true)
                let store1X = ItemSyncStore(database: db1X, writer: "mac-1", accountHash: "acct-x", enabled: true)
                try store1X.activateAccount()
                let pX = try db1X.savePerson(email: "xemp-\(seed)@\(swDom)", PersonChanges(name: "X Emp"), at: baseTime).person
                let autoXID = try XCTUnwrap(pX.companyID)
                try serverX.push(from: store1X)
                _ = try db1X.updatePerson(pX.id, PersonChanges(company: PersonCompanyChange.none), at: baseTime.addingTimeInterval(1))
                try serverX.push(from: store1X)

                // Account Y on Mac 2 creates a named company + employee on the same domain, then drops the domain.
                let db2Y = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let store2Y = ItemSyncStore(database: db2Y, writer: "mac-2", accountHash: "acct-y", enabled: true)
                try store2Y.activateAccount()
                let coY = try db2Y.createCompany(name: "Y Co \(seed)", domains: [swDom], at: baseTime)
                let pY = try db2Y.savePerson(email: "yemp-\(seed)@\(swDom)", PersonChanges(name: "Y Emp"), at: baseTime).person
                _ = try db2Y.updateCompany(coY.id, CompanyChanges(removeDomains: [swDom]), at: baseTime.addingTimeInterval(2))
                try serverY.push(from: store2Y)

                // Mac 1 switches X -> Y and pulls Y's records.
                let store1Y = ItemSyncStore(database: db1X, writer: "mac-1", accountHash: "acct-y", enabled: true)
                try store1Y.activateAccount()
                try serverY.pull(into: store1Y, reverseOrder: rng.bool())

                func dumpAccountYRows(_ db: AppDatabase) throws -> ([String], [String], [String]) {
                    try db.writer.read { rawDB in
                        let people = try Row.fetchAll(rawDB, sql: """
                            SELECT p.id, p.email, p.name, p.companyID, p.companyManual
                            FROM people p JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                            WHERE s.accountHash = 'acct-y' ORDER BY p.id
                            """).map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)" }
                        let companies = try Row.fetchAll(rawDB, sql: """
                            SELECT c.id, c.name, c.auto
                            FROM companies c JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                            WHERE s.accountHash = 'acct-y' ORDER BY c.id
                            """).map { "\($0["id"] as String)|\($0["name"] as String)|\($0["auto"] as Int)" }
                        let syncRows = try Row.fetchAll(rawDB, sql: """
                            SELECT kind, id, serverRevision, dirty, pendingDelete, fieldStamps, COALESCE(acceptedSnapshot, '') AS snap
                            FROM syncItems WHERE accountHash = 'acct-y' ORDER BY kind, id
                            """).map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["serverRevision"] as Int64)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)|\($0["snap"] as String)" }
                        return (people, companies, syncRows)
                    }
                }
                let beforeY = try dumpAccountYRows(db1X)

                // Switch Y -> X, disable, close, reopen ON (triggers full reconcile under X).
                try store1X.activateAccount()
                _ = ItemSyncStore(database: db1X, writer: "mac-1", accountHash: "acct-x", enabled: false)
                let db1Reopen = try AppDatabase(url: switchURL, syncClock: { baseTime.addingTimeInterval(5) }, itemSyncEnabled: true)
                let afterY = try dumpAccountYRows(db1Reopen)
                XCTAssertEqual(afterY.0, beforeY.0, "seed=\(seed): account Y people mutated during account X full reconcile")
                XCTAssertEqual(afterY.1, beforeY.1, "seed=\(seed): account Y companies mutated during account X full reconcile")
                XCTAssertEqual(afterY.2, beforeY.2, "seed=\(seed): account Y syncItems mutated during account X full reconcile")
                XCTAssertNil(try db1Reopen.company(autoXID), "seed=\(seed): shadowed auto company X must not resurrect for account Y person")

                // Switch X -> Y and sync with Mac 2.
                let store1YAfter = ItemSyncStore(database: db1Reopen, writer: "mac-1", accountHash: "acct-y", enabled: true)
                try store1YAfter.activateAccount()
                try serverY.converge([store1YAfter, store2Y], reversePullOrder: rng.bool())
                XCTAssertNil(try db1Reopen.person(pY.id)?.companyID, "seed=\(seed): Y person must stay unlinked on Mac 1")
                XCTAssertNil(try db2Y.person(pY.id)?.companyID, "seed=\(seed): Y person must stay unlinked on Mac 2")
                XCTAssertEqual(try serverY.converge([store1YAfter, store2Y]), 0)
                accountSwitchTrialsCount += 1
            }

            // Sign-out (`setActiveItemSyncAccount(nil)`), create unbound people & companies, and
            // sign back into X (with optional restart) -> verify full reconcile links unbound items
            // and both Macs converge in randomized delivery order.
            if seedIndex % 10 == 8 {
                let signOutURL = scratchDir.appendingPathComponent("signout-\(seed).sqlite")
                defer {
                    try? FileManager.default.removeItem(at: signOutURL)
                    try? FileManager.default.removeItem(atPath: signOutURL.path + "-wal")
                    try? FileManager.default.removeItem(atPath: signOutURL.path + "-shm")
                }
                let soDom = "signout-\(seed).example"
                let soNewDom = "signout-new-\(seed).example"
                let serverX = MemoryItemServer()

                let dbA = try AppDatabase(url: signOutURL, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAX.activateAccount()
                let dbB = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeBX = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-x", enabled: true)
                try storeBX.activateAccount()

                let coX = try dbA.createCompany(name: "SignOut X \(seed)", domains: [soDom], at: baseTime)
                let coXTarget = try dbA.createCompany(name: "SignOut Target \(seed)", at: baseTime)
                let empX = try dbA.savePerson(email: "xemp-\(seed)@\(soDom)", PersonChanges(name: "X Emp"), at: baseTime).person
                let autoEmpX = try dbA.savePerson(email: "xauto-\(seed)@soauto-\(seed).example", PersonChanges(name: "X Auto"), at: baseTime).person
                let autoCoXID = try XCTUnwrap(autoEmpX.companyID)
                try serverX.converge([storeAX, storeBX], reversePullOrder: rng.bool())

                // Sign out on Mac A, optionally restart while signed out, and exercise user actions
                // while signed out: immediate visible result matches main, zero dangling companyIDs,
                // and returning to X converges Mac A and Mac B.
                try dbA.setActiveItemSyncAccount(nil)
                let dbASignedOut: AppDatabase
                if rng.bool() {
                    dbASignedOut = try AppDatabase(url: signOutURL, syncClock: { baseTime.addingTimeInterval(2) }, itemSyncEnabled: true)
                } else {
                    dbASignedOut = dbA
                }
                let unboundPerson = try dbASignedOut.savePerson(
                    email: "unbound-\(seed)@\(soDom)",
                    PersonChanges(name: "Unbound Return"),
                    at: baseTime.addingTimeInterval(3)
                ).person
                XCTAssertEqual(unboundPerson.companyID, coX.id, "seed=\(seed): signed-out new contact must immediately link to last-account company")
                let unboundCo = try dbASignedOut.createCompany(
                    name: "Unbound Co \(seed)",
                    domains: [soNewDom],
                    at: baseTime.addingTimeInterval(3)
                )
                let unboundEmp2 = try dbASignedOut.savePerson(
                    email: "unbound2-\(seed)@\(soNewDom)",
                    PersonChanges(name: "Unbound Two"),
                    at: baseTime.addingTimeInterval(4)
                ).person
                XCTAssertEqual(unboundEmp2.companyID, unboundCo.id)

                var deletedPersonWhileSignedOut = false
                switch (seedIndex / 10) % 4 {
                case 0:
                    // Merge X companies while signed out: empX + unboundPerson move to coXTarget immediately.
                    _ = try dbASignedOut.mergeCompanies(into: coXTarget.id, from: coX.id, at: baseTime.addingTimeInterval(4.5))
                    XCTAssertNil(try dbASignedOut.company(coX.id))
                    XCTAssertEqual(try dbASignedOut.person(empX.id)?.companyID, coXTarget.id)
                    XCTAssertEqual(try dbASignedOut.person(unboundPerson.id)?.companyID, coXTarget.id)
                case 1:
                    // Remove domain from coX while signed out: empX + unboundPerson unlink immediately.
                    _ = try dbASignedOut.updateCompany(coX.id, CompanyChanges(removeDomains: [soDom]), at: baseTime.addingTimeInterval(4.5))
                    XCTAssertNil(try dbASignedOut.person(empX.id)?.companyID)
                    XCTAssertNil(try dbASignedOut.person(unboundPerson.id)?.companyID)
                case 2:
                    // Delete empty company coXTarget while signed out.
                    try dbASignedOut.deleteCompany(coXTarget.id)
                    XCTAssertNil(try dbASignedOut.company(coXTarget.id))
                default:
                    // Delete sole employee of auto company while signed out: autoCoX disappears immediately.
                    try dbASignedOut.deletePerson(autoEmpX.id)
                    XCTAssertNil(try dbASignedOut.company(autoCoXID))
                    deletedPersonWhileSignedOut = true
                }

                // Also exercise background calendar reconcile while signed out after X:
                // calendar participant on last-account domain links to coX (unless coX was merged/dropped),
                // and zero foreign-account rows are mutated.
                let calEvtSignedOut = peopleEvent(
                    "fuzz-cal-so-\(seed)",
                    baseTime.addingTimeInterval(-300),
                    participants: [person("calso-\(seed)@\(soNewDom)", "Cal SignedOut")],
                    owner: ["owner@own.example"]
                )
                _ = try await MeetingReconciler(source: MeetingTestSource([calEvtSignedOut]), database: dbASignedOut).reconcile(context)
                XCTAssertEqual(
                    try dbASignedOut.person(AppDatabase.personID(for: "calso-\(seed)@\(soNewDom)"))?.companyID,
                    unboundCo.id,
                    "seed=\(seed): calendar participant while signed out must link to unbound company"
                )
                calendarWhileSignedOutTrialsCount += 1

                // Zero dangling companyIDs while signed out.
                let signedOutCompanyIDs = Set((try dbASignedOut.companies()).map(\.id))
                for p in try dbASignedOut.people(now: baseTime).map(\.person) {
                    if let cid = p.companyID {
                        XCTAssertTrue(signedOutCompanyIDs.contains(cid), "seed=\(seed): dangling companyID \(cid) while signed out")
                    }
                }

                // Re-activate Account X on Mac A (optionally after restart) and sync with Mac B.
                let dbAReturn = rng.bool()
                    ? try AppDatabase(url: signOutURL, syncClock: { baseTime.addingTimeInterval(5) }, itemSyncEnabled: true)
                    : dbASignedOut
                let storeAXReturn = ItemSyncStore(database: dbAReturn, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAXReturn.activateAccount()

                try serverX.converge([storeAXReturn, storeBX], reversePullOrder: rng.bool())
                if !deletedPersonWhileSignedOut {
                    XCTAssertEqual(try canonicalCompanies(dbAReturn), try canonicalCompanies(dbB), "seed=\(seed): sign-out return companies diverged")
                    XCTAssertEqual(try canonicalPeople(dbAReturn, now: baseTime), try canonicalPeople(dbB, now: baseTime), "seed=\(seed): sign-out return people diverged")
                }
                XCTAssertEqual(try serverX.converge([storeAXReturn, storeBX], reversePullOrder: true), 0)
                signOutUnboundReturnTrialsCount += 1
            }

            // Local user actions performed while signed into another account Y on X's cards:
            // immediate visible result matches main with zero dangling companyIDs, changed cards
            // converge cleanly in Y with no dangling company references, and untouched X cards
            // stay bit-for-bit identical and never enter Y.
            if seedIndex % 10 == 4 {
                let otherAcctURL = scratchDir.appendingPathComponent("otheracct-\(seed).sqlite")
                defer {
                    try? FileManager.default.removeItem(at: otherAcctURL)
                    try? FileManager.default.removeItem(atPath: otherAcctURL.path + "-wal")
                    try? FileManager.default.removeItem(atPath: otherAcctURL.path + "-shm")
                }
                let dom1 = "oact1-\(seed).example"
                let domAuto = "oactauto-\(seed).example"
                let domKeep = "oactkeep-\(seed).example"
                let serverX = MemoryItemServer()
                let serverY = MemoryItemServer()

                let dbA = try AppDatabase(url: otherAcctURL, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAX.activateAccount()

                let fromCo = try dbA.createCompany(name: "OA From \(seed)", domains: [dom1], at: baseTime)
                let intoCo = try dbA.createCompany(name: "OA Into \(seed)", at: baseTime)
                let keepCo: CompanyRecord
                let empKeep: PersonRecord
                if rng.bool() {
                    // Named company in X on `domKeep` + noted employee.
                    keepCo = try dbA.createCompany(name: "OA Keep \(seed)", domains: [domKeep], at: baseTime)
                    empKeep = try dbA.savePerson(
                        email: "oakeep-\(seed)@\(domKeep)",
                        PersonChanges(name: "OA Keep Emp", about: "Secret X note \(seed)"),
                        at: baseTime
                    ).person
                } else {
                    // Auto company in X on `domKeep` + noted employee.
                    empKeep = try dbA.savePerson(
                        email: "oakeep-\(seed)@\(domKeep)",
                        PersonChanges(name: "OA Keep Emp", about: "Secret X note \(seed)"),
                        at: baseTime
                    ).person
                    keepCo = try XCTUnwrap(dbA.company(try XCTUnwrap(empKeep.companyID)))
                }
                let empFrom = try dbA.savePerson(email: "oafrom-\(seed)@\(dom1)", PersonChanges(name: "OA From Emp"), at: baseTime).person
                let empAuto = try dbA.savePerson(email: "oaauto-\(seed)@\(domAuto)", PersonChanges(name: "OA Auto Emp"), at: baseTime).person
                let autoCoID = try XCTUnwrap(empAuto.companyID)
                try serverX.push(from: storeAX)

                func snapshotUntouchedX(_ db: AppDatabase) throws -> ([String], [String], [String], [String], [String]) {
                    try db.writer.read { rawDB in
                        let people = try Row.fetchAll(rawDB, sql: """
                            SELECT id, email, name, role, about, labelID, companyID, companyManual, createdAt, updatedAt
                            FROM people WHERE id = ? ORDER BY id
                            """, arguments: [empKeep.id.uuidString]).map {
                            "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["role"] as String)|\($0["about"] as String)|\($0["labelID"] as String? ?? "nil")|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                        }
                        let companies = try Row.fetchAll(rawDB, sql: """
                            SELECT id, name, description, auto, createdAt, updatedAt
                            FROM companies WHERE id = ? ORDER BY id
                            """, arguments: [keepCo.id.uuidString]).map {
                            "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                        }
                        let domains = try Row.fetchAll(rawDB, sql: """
                            SELECT domain, companyID FROM companyDomains WHERE companyID = ? ORDER BY domain, companyID
                            """, arguments: [keepCo.id.uuidString]).map {
                            "\($0["domain"] as String)|\($0["companyID"] as String)"
                        }
                        let claims = try Row.fetchAll(rawDB, sql: """
                            SELECT domain, companyID, position FROM syncCompanyDomainClaims WHERE companyID = ? ORDER BY domain, companyID
                            """, arguments: [keepCo.id.uuidString]).map {
                            "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)"
                        }
                        let syncRows = try Row.fetchAll(rawDB, sql: """
                            SELECT kind, id, accountHash, serverRevision, serverWriter, pendingDelete, dirty, dirtyAt, fieldStamps,
                                   COALESCE(acceptedSnapshot, '') AS acc, COALESCE(pendingUpload, '') AS pend
                            FROM syncItems WHERE id IN (?, ?) ORDER BY kind, id
                            """, arguments: [keepCo.id.uuidString, empKeep.id.uuidString]).map {
                            "\($0["kind"] as String)|\($0["id"] as String)|\($0["accountHash"] as String)|\($0["serverRevision"] as Int64)|\($0["serverWriter"] as String)|\($0["pendingDelete"] as Int)|\($0["dirty"] as Int)|\($0["dirtyAt"] as String)|\($0["fieldStamps"] as String)|\($0["acc"] as String)|\($0["pend"] as String)"
                        }
                        return (people, companies, domains, claims, syncRows)
                    }
                }
                let keepBefore = try snapshotUntouchedX(dbA)

                let dbBY = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeBY = ItemSyncStore(database: dbBY, writer: "mac-by", accountHash: "acct-y", enabled: true)
                try storeBY.activateAccount()

                // Half the time Account Y ALSO has its own company on `domKeep` (shared domain with X's untouched card!).
                let shareKeepDomainWithY = rng.bool()
                var yKeepCoID: UUID?
                var yKeepEmpID: UUID?
                if shareKeepDomainWithY {
                    let yKeepCo = try dbBY.createCompany(name: "Y Keep \(seed)", domains: [domKeep], at: baseTime)
                    yKeepCoID = yKeepCo.id
                    let yKeepEmp = try dbBY.savePerson(email: "ykeep-\(seed)@\(domKeep)", PersonChanges(name: "Y Keep Emp"), at: baseTime).person
                    yKeepEmpID = yKeepEmp.id
                    try serverY.push(from: storeBY)
                }

                let storeAY = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-y", enabled: true)
                try storeAY.activateAccount()
                if shareKeepDomainWithY {
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                }

                // Helper to snapshot all visible card state + queue state for no-op & queue invariants.
                func snapshotAllTables(_ db: AppDatabase) throws -> ([String], [String], [String], [String], [String]) {
                    try db.writer.read { rawDB in
                        let p = try Row.fetchAll(rawDB, sql: """
                            SELECT id, email, name, role, about, labelID, companyID, companyManual, createdAt, updatedAt
                            FROM people ORDER BY id
                            """).map {
                            "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["role"] as String)|\($0["about"] as String)|\($0["labelID"] as String? ?? "nil")|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                        }
                        let c = try Row.fetchAll(rawDB, sql: """
                            SELECT id, name, description, auto, createdAt, updatedAt
                            FROM companies ORDER BY id
                            """).map {
                            "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                        }
                        let d = try Row.fetchAll(rawDB, sql: "SELECT domain, companyID FROM companyDomains ORDER BY domain, companyID").map {
                            "\($0["domain"] as String)|\($0["companyID"] as String)"
                        }
                        let cl = try Row.fetchAll(rawDB, sql: "SELECT domain, companyID, position FROM syncCompanyDomainClaims ORDER BY domain, companyID").map {
                            "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)"
                        }
                        let s = try Row.fetchAll(rawDB, sql: """
                            SELECT kind, id, accountHash, serverRevision, serverWriter, pendingDelete, dirty, dirtyAt, fieldStamps,
                                   COALESCE(acceptedSnapshot, '') AS acc, COALESCE(pendingUpload, '') AS pend
                            FROM syncItems ORDER BY kind, id
                            """).map {
                            "\($0["kind"] as String)|\($0["id"] as String)|\($0["accountHash"] as String)|\($0["serverRevision"] as Int64)|\($0["serverWriter"] as String)|\($0["pendingDelete"] as Int)|\($0["dirty"] as Int)|\($0["dirtyAt"] as String)|\($0["fieldStamps"] as String)|\($0["acc"] as String)|\($0["pend"] as String)"
                        }
                        return (p, c, d, cl, s)
                    }
                }
                func queuedItemCount(_ db: AppDatabase) throws -> Int {
                    try db.writer.read { rawDB in
                        try Int.fetchOne(rawDB, sql: "SELECT COUNT(*) FROM syncItems WHERE dirty = 1 OR pendingDelete = 1") ?? 0
                    }
                }

                // No-op saves of foreign manual and active-account manual cards must leave every
                // table bit-for-bit identical and add zero queue entries.
                let fullBeforeNoOp = try snapshotAllTables(dbA)
                let manualForeignCo = keepCo.auto ? fromCo : keepCo
                let manualForeignDom = keepCo.auto ? dom1 : domKeep
                _ = try dbA.updateCompany(manualForeignCo.id, CompanyChanges(addDomains: [manualForeignDom]), at: baseTime.addingTimeInterval(4))
                _ = try dbA.updateCompany(manualForeignCo.id, CompanyChanges(name: manualForeignCo.name), at: baseTime.addingTimeInterval(4))
                _ = try dbA.updatePerson(empKeep.id, PersonChanges(name: empKeep.name, about: empKeep.about), at: baseTime.addingTimeInterval(4))
                if let yCoID = yKeepCoID, let yCoRec = try dbA.company(yCoID), !yCoRec.auto {
                    _ = try dbA.updateCompany(yCoID, CompanyChanges(name: yCoRec.name, addDomains: [domKeep]), at: baseTime.addingTimeInterval(4))
                }
                if let yEmpID = yKeepEmpID, let yEmpRec = try dbA.person(yEmpID) {
                    _ = try dbA.updatePerson(yEmpID, PersonChanges(name: yEmpRec.name), originalName: yEmpRec.name, at: baseTime.addingTimeInterval(4))
                }
                let fullAfterNoOp = try snapshotAllTables(dbA)
                XCTAssertEqual(fullAfterNoOp.0, fullBeforeNoOp.0, "seed=\(seed): no-op save mutated people")
                XCTAssertEqual(fullAfterNoOp.1, fullBeforeNoOp.1, "seed=\(seed): no-op save mutated companies")
                XCTAssertEqual(fullAfterNoOp.2, fullBeforeNoOp.2, "seed=\(seed): no-op save mutated companyDomains")
                XCTAssertEqual(fullAfterNoOp.3, fullBeforeNoOp.3, "seed=\(seed): no-op save mutated syncCompanyDomainClaims")
                XCTAssertEqual(fullAfterNoOp.4, fullBeforeNoOp.4, "seed=\(seed): no-op save mutated syncItems")
                noOpSaveTrialsCount += 1

                let visibleBeforeAction = (fullAfterNoOp.0, fullAfterNoOp.1, fullAfterNoOp.2)
                let queuedBeforeAction = try queuedItemCount(dbA)

                let actionTime = baseTime.addingTimeInterval(5)
                let actionOrder = [0, 7, 8, 1, 2, 3, 4, 5, 6]
                let actionKind = actionOrder[(seedIndex / 10) % actionOrder.count]
                var createdPersonID: UUID?
                var isLocalOnlyPersonDelete = false
                var editedForeignCoID: UUID?
                var yAutoEmpForForeignEdit: (personID: UUID, autoCoID: UUID)?
                let fuzzPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, UInt8(seed & 0xFF)])
                switch actionKind {
                case 0:
                    _ = try dbA.mergeCompanies(into: intoCo.id, from: fromCo.id, at: actionTime)
                    XCTAssertNil(try dbA.company(fromCo.id))
                    XCTAssertEqual(try dbA.person(empFrom.id)?.companyID, intoCo.id)
                case 1:
                    _ = try dbA.updateCompany(fromCo.id, CompanyChanges(removeDomains: [dom1]), at: actionTime)
                    XCTAssertNil(try dbA.person(empFrom.id)?.companyID)
                case 2:
                    try dbA.deleteCompany(intoCo.id)
                    XCTAssertNil(try dbA.company(intoCo.id))
                case 3:
                    // Add new contact on `domKeep` (tests shared-domain AND X-only-domain without touching empKeep/keepCo!).
                    let np = try dbA.savePerson(email: "oanew-\(seed)@\(domKeep)", PersonChanges(name: "OA New"), at: actionTime).person
                    createdPersonID = np.id
                    XCTAssertEqual(np.companyID, shareKeepDomainWithY ? yKeepCoID : keepCo.id)
                case 4:
                    isLocalOnlyPersonDelete = true
                    try dbA.deletePerson(empAuto.id)
                    XCTAssertNil(try dbA.company(autoCoID))
                case 5:
                    // Delete Y contact on `domKeep` (or create another-domain company in Y).
                    if let yEmpID = yKeepEmpID {
                        isLocalOnlyPersonDelete = true
                        try dbA.deletePerson(yEmpID)
                    } else {
                        _ = try dbA.createCompany(name: "Y Fresh \(seed)", domains: ["yfresh-\(seed).example"], at: actionTime)
                    }
                case 6:
                    // Create company in Y on another domain and add another domain to it.
                    let yCo = try dbA.createCompany(name: "Y Other \(seed)", domains: ["yother1-\(seed).example"], at: actionTime)
                    _ = try dbA.updateCompany(yCo.id, CompanyChanges(addDomains: ["yother2-\(seed).example"]), at: actionTime.addingTimeInterval(1))
                case 7:
                    // Foreign company logo change in Account Y while Y has an auto company on the same domain `dom1`.
                    let yAutoEmp = try dbBY.savePerson(email: "yauto-logo-\(seed)@\(dom1)", PersonChanges(name: "Y Auto Logo"), at: baseTime).person
                    let yAutoCoID = try XCTUnwrap(yAutoEmp.companyID)
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    _ = try dbA.updateCompany(fromCo.id, CompanyChanges(logo: .set(fuzzPNG)), at: actionTime)
                    editedForeignCoID = fromCo.id
                    yAutoEmpForForeignEdit = (yAutoEmp.id, yAutoCoID)
                    foreignLogoOrDomainEditsCount += 1
                default:
                    // Foreign company domain add (+ optional logo/rename) in Account Y while Y has an auto company on `dom1`.
                    let yAutoEmp = try dbBY.savePerson(email: "yauto-dom-\(seed)@\(dom1)", PersonChanges(name: "Y Auto Dom"), at: baseTime).person
                    let yAutoCoID = try XCTUnwrap(yAutoEmp.companyID)
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    _ = try dbA.updateCompany(
                        fromCo.id,
                        CompanyChanges(
                            name: rng.bool() ? "From Renamed \(seed)" : nil,
                            addDomains: ["extra-foreign-\(seed).example"],
                            logo: rng.bool() ? .set(fuzzPNG) : nil
                        ),
                        at: actionTime
                    )
                    editedForeignCoID = fromCo.id
                    yAutoEmpForForeignEdit = (yAutoEmp.id, yAutoCoID)
                    foreignLogoOrDomainEditsCount += 1
                }

                // Invariant: for every synced write action (excluding local-only `deletePerson` per U8),
                // if any visible card row changed, there must be a queued sync entry (never silent mutation without queue).
                let fullAfterAction = try snapshotAllTables(dbA)
                let visibleAfterAction = (fullAfterAction.0, fullAfterAction.1, fullAfterAction.2)
                if !isLocalOnlyPersonDelete && visibleAfterAction != visibleBeforeAction {
                    let queuedAfterAction = try queuedItemCount(dbA)
                    XCTAssertGreaterThan(
                        queuedAfterAction,
                        queuedBeforeAction,
                        "seed=\(seed) action=\(actionKind): visible card state changed without adding a sync queue entry"
                    )
                    cardChangeQueueInvariantChecksCount += 1
                }

                // Zero dangling companyIDs on Mac A immediately after the action.
                let liveCIDs = Set((try dbA.companies()).map(\.id))
                for p in try dbA.people(now: baseTime).map(\.person) {
                    if let cid = p.companyID {
                        XCTAssertTrue(liveCIDs.contains(cid), "seed=\(seed) action=\(actionKind): dangling companyID \(cid) on Mac A")
                    }
                }

                try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())

                // Zero dangling companyIDs on Mac B in Y (and for mergeCompanies, Into uploads alongside empFrom).
                let liveBYCIDs = Set((try dbBY.companies()).map(\.id))
                for p in try dbBY.people(now: baseTime).map(\.person) {
                    if let cid = p.companyID {
                        XCTAssertTrue(liveBYCIDs.contains(cid), "seed=\(seed) action=\(actionKind): dangling companyID \(cid) on Mac B")
                    }
                }
                if actionKind == 0 {
                    XCTAssertNotNil(serverY.records[ItemSyncKey(kind: ItemSyncKind.company, id: intoCo.id.uuidString)])
                }

                switch actionKind {
                case 0:
                    XCTAssertEqual(try dbBY.person(empFrom.id)?.companyID, intoCo.id)
                    XCTAssertEqual(try dbBY.company(intoCo.id)?.domains, [dom1])
                case 1:
                    XCTAssertNil(try dbBY.person(empFrom.id)?.companyID)
                    XCTAssertEqual(try dbBY.company(fromCo.id)?.domains, [])
                case 2:
                    XCTAssertNil(try dbBY.company(intoCo.id))
                case 3:
                    let pid = try XCTUnwrap(createdPersonID)
                    XCTAssertNotNil(try dbBY.person(pid))
                    XCTAssertEqual(try dbBY.person(pid)?.companyID, shareKeepDomainWithY ? yKeepCoID : nil)
                    XCTAssertNil(try dbBY.company(keepCo.id), "untouched X company must not leak into Y")
                case 4:
                    XCTAssertNil(try dbBY.company(autoCoID))
                case 7, 8:
                    let cid = try XCTUnwrap(editedForeignCoID)
                    let yAuto = try XCTUnwrap(yAutoEmpForForeignEdit)
                    XCTAssertEqual(try dbA.person(yAuto.personID)?.companyID, cid, "seed=\(seed) action=\(actionKind): Mac A must move Y auto employee to rebound company")
                    XCTAssertEqual(try dbBY.person(yAuto.personID)?.companyID, cid, "seed=\(seed) action=\(actionKind): Mac B must move Y auto employee to rebound company")
                    XCTAssertNil(try dbA.company(yAuto.autoCoID), "seed=\(seed) action=\(actionKind): Mac A must prune empty Y auto company")
                    XCTAssertNil(try dbBY.company(yAuto.autoCoID), "seed=\(seed) action=\(actionKind): Mac B must prune empty Y auto company")
                default:
                    break
                }

                // Sync-OFF parity check (mirrors `main` behavior on identical actions):
                // auto-company pinning via existing domain, unlinked imported-person linking on
                // repeated company domain / person name save, and zero `syncItems` writes.
                do {
                    let offDB = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: false)
                    let offDom = "off-\(seed).example"
                    let offImpDom = "offimp-\(seed).example"
                    let offEmp = try offDB.savePerson(email: "emp@\(offDom)", PersonChanges(name: "Off Emp"), at: baseTime).person
                    let offAutoID = try XCTUnwrap(offEmp.companyID)
                    XCTAssertTrue(try XCTUnwrap(offDB.company(offAutoID)).auto)
                    _ = try offDB.updateCompany(offAutoID, CompanyChanges(addDomains: [offDom]), at: actionTime)
                    XCTAssertFalse(try XCTUnwrap(offDB.company(offAutoID)).auto, "seed=\(seed): sync-off save_company with existing domain must pin auto company")
                    try offDB.deletePerson(offEmp.id)
                    XCTAssertNotNil(try offDB.company(offAutoID), "seed=\(seed): pinned auto company must survive last person delete")

                    let impCo = try offDB.createCompany(name: "Off Imp \(seed)", domains: [offImpDom], at: baseTime)
                    let impEmail = "imp-\(seed)@\(offImpDom)"
                    let impID = AppDatabase.personID(for: impEmail)
                    let stamp = AppDatabase.timestamp(baseTime)
                    try await offDB.writer.write { rawDB in
                        try rawDB.execute(
                            sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                            arguments: [impID.uuidString, impEmail, "Imported", stamp, stamp]
                        )
                    }
                    XCTAssertNil(try offDB.person(impID)?.companyID)
                    if rng.bool() {
                        _ = try offDB.updateCompany(impCo.id, CompanyChanges(addDomains: [offImpDom]), at: actionTime)
                    } else {
                        _ = try offDB.updatePerson(impID, PersonChanges(name: "Imported"), at: actionTime)
                    }
                    XCTAssertEqual(try offDB.person(impID)?.companyID, impCo.id, "seed=\(seed): sync-off no-op save must link unlinked imported person like main")
                    let syncRowCount = try await offDB.writer.read { rawDB in
                        try Int.fetchOne(rawDB, sql: "SELECT COUNT(*) FROM syncItems") ?? 0
                    }
                    XCTAssertEqual(syncRowCount, 0)
                    syncOffMainParityChecksCount += 1
                }

                // Also exercise Scenario 1 & Scenario 2 after account switch (acct-x -> acct-y):
                // - Imported unlinked participant in Account Y saved with role/about/same-name
                //   or existing-domain re-save matches peer receive and Mac B.
                // - Foreign Account X named company & auto-linked employee competing with Account Y
                //   named company (with smaller or larger ID) edited in both orders (rename first vs
                //   edit person role/about first) matches peer receive and Mac B, while foreign no-op
                //   same-name save stays untouched.
                do {
                    let s2Dom = "s2switch-\(seed).example"
                    let s2Time0 = baseTime.addingTimeInterval(20)
                    let s2Time1 = baseTime.addingTimeInterval(25)
                    let s2Time2 = baseTime.addingTimeInterval(30)

                    // Seed a named company (or auto company on UI-path trials) + auto employee with space & label in Account X.
                    try storeAX.activateAccount()
                    let coX2ID = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", UInt64(seed * 2 + 2)))!
                    let coY2ID = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", UInt64(seed * 2 + 1)))!
                    let xWins = rng.bool()
                    let actualXID = xWins ? coY2ID : coX2ID
                    let actualYID = xWins ? coX2ID : coY2ID
                    let spaceX2 = try dbA.createSpace(name: "S2 Space X \(seed)", at: s2Time0)
                    let labelX2 = try dbA.createLabel(name: "S2 Label X \(seed)", at: s2Time0)
                    let s2PathOrder = [3, 4, 0, 1, 2]
                    let s2PathKind = s2PathOrder[(seedIndex / 10) % s2PathOrder.count] // 3=deleteSpaceRestorably+Undo, 4=deleteLabel, 0=updatePerson, 1=savePerson, 2=setPersonSpace
                    let useAutoCompanyInX = (s2PathKind == 3 || s2PathKind == 4) && rng.bool()
                    let coX2: CompanyRecord
                    let empX2: PersonRecord
                    if useAutoCompanyInX {
                        empX2 = try dbA.savePerson(
                            email: "s2emp-\(seed)@\(s2Dom)",
                            PersonChanges(name: "S2 Emp \(seed)", label: .id(labelX2.id), space: .id(spaceX2.id)),
                            at: s2Time0
                        ).person
                        coX2 = try XCTUnwrap(dbA.company(try XCTUnwrap(empX2.companyID)))
                    } else {
                        coX2 = try dbA.createCompany(name: "S2 X \(seed)", domains: [s2Dom], at: s2Time0, id: actualXID)
                        empX2 = try dbA.savePerson(
                            email: "s2emp-\(seed)@\(s2Dom)",
                            PersonChanges(name: "S2 Emp \(seed)", label: .id(labelX2.id), space: .id(spaceX2.id)),
                            at: s2Time0
                        ).person
                        XCTAssertEqual(empX2.companyID, coX2.id)
                    }
                    try serverX.push(from: storeAX)

                    // Seed competing named company in Account Y on Mac B.
                    let coY2 = try dbBY.createCompany(name: "S2 Y \(seed)", domains: [s2Dom], at: s2Time0, id: actualYID)
                    let spaceY2 = try dbBY.createSpace(name: "S2 Space Y \(seed)", at: s2Time0)
                    try serverY.push(from: storeBY)

                    let localOnlyDeletedIDs: Set<UUID> = (isLocalOnlyPersonDelete && actionKind == 5)
                        ? Set([yKeepEmpID].compactMap { $0 })
                        : []

                    // Switch Mac A back to Account Y and pull Y.
                    try storeAY.activateAccount()
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) s2InitialConverge")

                    // Foreign same-name no-op save on empX2 in Y must leave everything untouched.
                    let beforeForeignNoOp = try snapshotAllTables(dbA)
                    _ = try dbA.savePerson(email: empX2.email, PersonChanges(name: empX2.name), at: s2Time1)
                    XCTAssertEqual(try snapshotAllTables(dbA).0, beforeForeignNoOp.0, "seed=\(seed): foreign same-name save mutated people")
                    XCTAssertEqual(try snapshotAllTables(dbA).4, beforeForeignNoOp.4, "seed=\(seed): foreign same-name save mutated syncItems")

                    // Real SyncMeetingTransfer export/import in Account Y on `s2Dom`, converge, and verify peer role edit (Blocker 1 in cross-account DB).
                    let impYEmail = "impy-\(seed)@\(s2Dom)"
                    let impYID = AppDatabase.personID(for: impYEmail)
                    try await exportAndImportMeeting(
                        email: impYEmail,
                        name: "Imp Y",
                        into: dbA,
                        accountHash: "acct-y",
                        localWriter: "mac-a",
                        tag: "cross-\(seed)",
                        at: s2Time1
                    )
                    meetingImportParticipantsCount += 1
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) crossAccountRealImport")
                    switch rng.int(3) {
                    case 0:
                        _ = try dbBY.updatePerson(impYID, PersonChanges(role: "Y Peer Role"), at: s2Time1)
                        metadataOnlyPersonSavesCount += 1
                    case 1:
                        _ = try dbA.savePerson(email: impYEmail, PersonChanges(about: "Y Note"), at: s2Time1)
                        metadataOnlyPersonSavesCount += 1
                    default:
                        _ = try dbA.updatePerson(impYID, PersonChanges(name: "Imp Y"), at: s2Time1)
                        sameNamePersonSavesCount += 1
                    }
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) crossAccountImportedAfterEdit")

                    // Exercise Scenario 2 & Blocker 2 across ALL UI/person-write paths in both edit orders.
                    let renameFirst = !useAutoCompanyInX && rng.bool()
                    let editWithAbout = rng.bool()
                    let personEditChanges = editWithAbout
                        ? PersonChanges(about: "Edited Note in Y \(seed)")
                        : PersonChanges(role: "Edited Role in Y \(seed)")
                    var undoSpaceRestore: UndoRestore?
                    func triggerPersonPath(at time: Date) throws {
                        switch s2PathKind {
                        case 0:
                            _ = try dbA.updatePerson(empX2.id, personEditChanges, at: time)
                        case 1:
                            _ = try dbA.savePerson(email: empX2.email, personEditChanges, at: time)
                        case 2:
                            try dbA.setPersonSpace(spaceY2.id, person: empX2.id)
                        case 3:
                            undoSpaceRestore = try dbA.deleteSpaceRestorably(spaceX2.id)
                            deleteSpaceRestorablyTrialsCount += 1
                        default:
                            try dbA.deleteLabel(labelX2.id)
                            deleteLabelTrialsCount += 1
                        }
                    }

                    if renameFirst {
                        _ = try dbA.updateCompany(coX2.id, CompanyChanges(name: "S2 X Renamed \(seed)"), at: s2Time1)
                        try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                        try triggerPersonPath(at: s2Time2)
                        try assertSavedPersonMatchesPeerReceive(
                            personID: empX2.id,
                            on: dbA,
                            activeAccount: "acct-y",
                            at: s2Time2,
                            context: "seed=\(seed) crossAccountRenameFirst path=\(s2PathKind)"
                        )
                    } else {
                        try triggerPersonPath(at: s2Time1)
                        if useAutoCompanyInX {
                            XCTAssertNil(try dbA.company(coX2.id), "seed=\(seed) path=\(s2PathKind): empty foreign auto company must be pruned immediately")
                        }
                        try assertSavedPersonMatchesPeerReceive(
                            personID: empX2.id,
                            on: dbA,
                            activeAccount: "acct-y",
                            at: s2Time1,
                            context: "seed=\(seed) crossAccountEditPersonFirst path=\(s2PathKind)"
                        )
                        try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                        try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) crossAccountEditFirstConverge path=\(s2PathKind)")
                        XCTAssertEqual(try dbA.person(empX2.id)?.companyID, coY2.id, "seed=\(seed) path=\(s2PathKind): edit-first Mac A must link to Y owner")
                        XCTAssertEqual(try dbBY.person(empX2.id)?.companyID, coY2.id, "seed=\(seed) path=\(s2PathKind): edit-first Mac B must link to Y owner")
                        if !useAutoCompanyInX {
                            _ = try dbA.updateCompany(coX2.id, CompanyChanges(name: "S2 X Renamed \(seed)"), at: s2Time2)
                        }
                    }

                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) s2FinalConverge path=\(s2PathKind)")
                    let expectedS2Owner = (!useAutoCompanyInX && xWins) ? coX2.id : coY2.id
                    XCTAssertEqual(try dbA.person(empX2.id)?.companyID, expectedS2Owner, "seed=\(seed): Mac A S2 final link")
                    XCTAssertEqual(try dbBY.person(empX2.id)?.companyID, expectedS2Owner, "seed=\(seed): Mac B S2 final link")
                    XCTAssertEqual(try dbA.person(impYID)?.companyID, expectedS2Owner, "seed=\(seed): Mac A imported Y final link")
                    XCTAssertEqual(try dbBY.person(impYID)?.companyID, expectedS2Owner, "seed=\(seed): Mac B imported Y final link")
                    if let undoSpaceRestore {
                        try undoSpaceRestore()
                        undoSpaceRestoreTrialsCount += 1
                        try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                        try assertAllPeopleCompanyLinksEqual([dbA, dbBY], activeAccount: "acct-y", excluding: localOnlyDeletedIDs, context: "seed=\(seed) s2AfterUndoRestore")
                    }
                    XCTAssertEqual(try serverY.converge([storeAY, storeBY], reversePullOrder: true), 0)
                    crossAccountPersonMetadataEditsCount += 1
                }

                // Untouched X sentinel cards remain bit-for-bit unchanged across ALL 5 tables and absent from Y.
                let keepAfter = try snapshotUntouchedX(dbA)
                XCTAssertEqual(keepAfter.0, keepBefore.0, "seed=\(seed) action=\(actionKind): untouched X people mutated")
                XCTAssertEqual(keepAfter.1, keepBefore.1, "seed=\(seed) action=\(actionKind): untouched X companies mutated")
                XCTAssertEqual(keepAfter.2, keepBefore.2, "seed=\(seed) action=\(actionKind): untouched X companyDomains mutated")
                XCTAssertEqual(keepAfter.3, keepBefore.3, "seed=\(seed) action=\(actionKind): untouched X syncCompanyDomainClaims mutated")
                XCTAssertEqual(keepAfter.4, keepBefore.4, "seed=\(seed) action=\(actionKind): untouched X syncItems mutated")
                XCTAssertNil(try dbBY.company(keepCo.id))
                XCTAssertNil(try dbBY.person(empKeep.id))
                XCTAssertEqual(try serverY.converge([storeAY, storeBY], reversePullOrder: true), 0)

                // Background calendar arrival while signed into Y: neither a shared-domain company in Y
                // nor an X-only domain may mutate or leak untouched X cards, and X-only participants
                // must not link into X's company.
                let calYDomain = rng.bool() ? domKeep : "caly-shared-\(seed).example"
                var expectedCalYCompanyID: UUID?
                if calYDomain == domKeep {
                    expectedCalYCompanyID = shareKeepDomainWithY ? yKeepCoID : nil
                } else {
                    // Shared domain: X has a company + noted employee on calYDomain, Y has its own company.
                    try storeAX.activateAccount()
                    let coXCal = try dbA.createCompany(name: "CalX \(seed)", domains: [calYDomain], at: baseTime)
                    let empXCal = try dbA.savePerson(
                        email: "oldx-\(seed)@\(calYDomain)",
                        PersonChanges(name: "Old X", about: "Private X note \(seed)"),
                        at: baseTime
                    ).person
                    try serverX.push(from: storeAX)

                    let coYCal = try dbBY.createCompany(name: "CalY \(seed)", domains: [calYDomain], at: baseTime)
                    expectedCalYCompanyID = coYCal.id

                    try storeAY.activateAccount()
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())

                    let calSharedEvt = peopleEvent(
                        "fuzz-cal-y-shared-\(seed)",
                        baseTime.addingTimeInterval(-200),
                        participants: [person("newy-\(seed)@\(calYDomain)", "New Y")],
                        owner: ["owner@own.example"]
                    )
                    _ = try await MeetingReconciler(source: MeetingTestSource([calSharedEvt]), database: dbA).reconcile(context)
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())

                    XCTAssertEqual(try dbA.person(empXCal.id)?.companyID, coXCal.id, "seed=\(seed): calendar in Y must not move X employee")
                    XCTAssertEqual(try dbA.person(empXCal.id)?.about, "Private X note \(seed)")
                    XCTAssertEqual(try dbA.syncItemState(kind: ItemSyncKind.person, id: empXCal.id.uuidString)?.accountHash, "acct-x")
                    XCTAssertNil(try dbBY.person(empXCal.id), "seed=\(seed): calendar in Y must not leak X employee to Y")
                    let newYID = AppDatabase.personID(for: "newy-\(seed)@\(calYDomain)")
                    XCTAssertEqual(try dbA.person(newYID)?.companyID, expectedCalYCompanyID)
                    XCTAssertEqual(try dbBY.person(newYID)?.companyID, expectedCalYCompanyID)
                }
                if calYDomain == domKeep {
                    let calDomKeepEvt = peopleEvent(
                        "fuzz-cal-y-xonly-\(seed)",
                        baseTime.addingTimeInterval(-200),
                        participants: [person("newy-xonly-\(seed)@\(domKeep)", "New Y KeepDom")],
                        owner: ["owner@own.example"]
                    )
                    _ = try await MeetingReconciler(source: MeetingTestSource([calDomKeepEvt]), database: dbA).reconcile(context)
                    try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                    let newYID = AppDatabase.personID(for: "newy-xonly-\(seed)@\(domKeep)")
                    XCTAssertEqual(try dbA.person(newYID)?.companyID, expectedCalYCompanyID, "seed=\(seed): background calendar in Y must respect account boundary")
                    XCTAssertEqual(try dbBY.person(newYID)?.companyID, expectedCalYCompanyID)
                }
                let keepAfterCal = try snapshotUntouchedX(dbA)
                XCTAssertEqual(keepAfterCal.0, keepBefore.0, "seed=\(seed): calendar in Y mutated untouched X people")
                XCTAssertEqual(keepAfterCal.1, keepBefore.1, "seed=\(seed): calendar in Y mutated untouched X companies")
                XCTAssertEqual(keepAfterCal.2, keepBefore.2, "seed=\(seed): calendar in Y mutated untouched X companyDomains")
                XCTAssertEqual(keepAfterCal.3, keepBefore.3, "seed=\(seed): calendar in Y mutated untouched X syncCompanyDomainClaims")
                XCTAssertEqual(keepAfterCal.4, keepBefore.4, "seed=\(seed): calendar in Y mutated untouched X syncItems")
                calendarInOtherAccountTrialsCount += 1
                otherAccountLocalActionsTrialsCount += 1
            }

            // Account switch X -> Y before first push, then return to X: verify Y cards stay
            // bit-for-bit untouched and X converges cleanly with Mac 2.
            if seedIndex % 10 == 9 {
                let prePushURL = scratchDir.appendingPathComponent("prepush-\(seed).sqlite")
                defer {
                    try? FileManager.default.removeItem(at: prePushURL)
                    try? FileManager.default.removeItem(atPath: prePushURL.path + "-wal")
                    try? FileManager.default.removeItem(atPath: prePushURL.path + "-shm")
                }
                let domX = "prepushx-\(seed).example"
                let domY = "prepushy-\(seed).example"
                let serverX = MemoryItemServer()
                let serverY = MemoryItemServer()

                let dbA = try AppDatabase(url: prePushURL, syncClock: { baseTime }, itemSyncEnabled: false)
                let preCoX = try dbA.createCompany(name: "PrePush X \(seed)", domains: [domX], at: baseTime)
                let preEmpX = try dbA.savePerson(email: "ppx-\(seed)@\(domX)", PersonChanges(name: "PPX"), at: baseTime).person
                _ = try dbA.updateCompany(preCoX.id, CompanyChanges(removeDomains: [domX]), at: baseTime.addingTimeInterval(1))
                let preEmpX2 = try dbA.savePerson(email: "ppx2-\(seed)@\(domX)", PersonChanges(name: "PPX2"), at: baseTime.addingTimeInterval(2)).person
                let expectedAutoX = try XCTUnwrap(preEmpX2.companyID)

                // Enable sync, switch immediately to Y BEFORE pushing X, pull Y data, then switch back to X.
                let dbAOn = try AppDatabase(url: prePushURL, syncClock: { baseTime.addingTimeInterval(3) }, itemSyncEnabled: true)
                let dbBY = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeBY = ItemSyncStore(database: dbBY, writer: "mac-by", accountHash: "acct-y", enabled: true)
                try storeBY.activateAccount()
                _ = try dbBY.createCompany(name: "Y PrePush \(seed)", domains: [domY], at: baseTime)
                _ = try dbBY.savePerson(email: "ppy-\(seed)@\(domY)", PersonChanges(name: "PPY"), at: baseTime)
                try serverY.push(from: storeBY)

                let storeAY = ItemSyncStore(database: dbAOn, writer: "mac-a", accountHash: "acct-y", enabled: true)
                try storeAY.activateAccount()
                try serverY.pull(into: storeAY, reverseOrder: rng.bool())

                func dumpY(_ db: AppDatabase) throws -> ([String], [String], [String]) {
                    try db.writer.read { rawDB in
                        let people = try Row.fetchAll(rawDB, sql: """
                            SELECT p.id, p.email, p.name, p.companyID, p.companyManual
                            FROM people p JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                            WHERE s.accountHash = 'acct-y' ORDER BY p.id
                            """).map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)" }
                        let companies = try Row.fetchAll(rawDB, sql: """
                            SELECT c.id, c.name, c.auto
                            FROM companies c JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                            WHERE s.accountHash = 'acct-y' ORDER BY c.id
                            """).map { "\($0["id"] as String)|\($0["name"] as String)|\($0["auto"] as Int)" }
                        let syncRows = try Row.fetchAll(rawDB, sql: """
                            SELECT kind, id, serverRevision, dirty, pendingDelete, fieldStamps, COALESCE(acceptedSnapshot, '') AS snap
                            FROM syncItems WHERE accountHash = 'acct-y' ORDER BY kind, id
                            """).map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["serverRevision"] as Int64)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)|\($0["snap"] as String)" }
                        return (people, companies, syncRows)
                    }
                }
                let ySnapBefore = try dumpY(dbAOn)

                let dbABack = rng.bool()
                    ? try AppDatabase(url: prePushURL, syncClock: { baseTime.addingTimeInterval(4) }, itemSyncEnabled: true)
                    : dbAOn
                let storeAX = ItemSyncStore(database: dbABack, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAX.activateAccount()

                // Upload all X/unbound items (since pre-sync rows were reconciled before first push).
                for co in try dbABack.companies() {
                    if let rec = try storeAX.prepareUpload(kind: ItemSyncKind.company, id: co.id.uuidString) {
                        serverX.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                        try storeAX.confirmUpload(rec)
                    }
                }
                for p in try dbABack.people(now: baseTime).map(\.person) {
                    if let rec = try storeAX.prepareUpload(kind: ItemSyncKind.person, id: p.id.uuidString) {
                        serverX.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                        try storeAX.confirmUpload(rec)
                    }
                }
                let dbBX = try AppDatabase(url: nil, syncClock: { baseTime.addingTimeInterval(4) }, itemSyncEnabled: true)
                let storeBX = ItemSyncStore(database: dbBX, writer: "mac-bx", accountHash: "acct-x", enabled: true)
                try storeBX.activateAccount()
                try serverX.converge([storeAX, storeBX], reversePullOrder: rng.bool())

                XCTAssertEqual(try dbABack.person(preEmpX.id)?.companyID, expectedAutoX, "seed=\(seed): pre-push switch X->Y->X must reconcile preEmpX")
                XCTAssertEqual(try dbBX.person(preEmpX.id)?.companyID, expectedAutoX, "seed=\(seed): Mac B must match preEmpX")
                let ySnapAfter = try dumpY(dbABack)
                XCTAssertEqual(ySnapAfter.0, ySnapBefore.0, "seed=\(seed): Y people mutated during X return")
                XCTAssertEqual(ySnapAfter.1, ySnapBefore.1, "seed=\(seed): Y companies mutated during X return")
                XCTAssertEqual(ySnapAfter.2, ySnapBefore.2, "seed=\(seed): Y syncItems mutated during X return")
                accountSwitchBeforeFirstPushTrialsCount += 1
            }

            // Shared domain occupied in `companyDomains` by Account X while Account Y removes
            // the domain, deletes the company, or merges it (with randomized delivery order + restart).
            if seedIndex % 10 == 3 {
                let sharedURL = scratchDir.appendingPathComponent("shared-\(seed).sqlite")
                defer {
                    try? FileManager.default.removeItem(at: sharedURL)
                    try? FileManager.default.removeItem(atPath: sharedURL.path + "-wal")
                    try? FileManager.default.removeItem(atPath: sharedURL.path + "-shm")
                }
                let shDom = "shared-\(seed).example"
                let serverX = MemoryItemServer()
                let serverY = MemoryItemServer()

                let dbA = try AppDatabase(url: sharedURL, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAX.activateAccount()
                let coX = try dbA.createCompany(name: "Owner X \(seed)", domains: [shDom], at: baseTime)
                _ = try dbA.savePerson(email: "xsh-\(seed)@\(shDom)", PersonChanges(name: "X Shared"), at: baseTime)
                try serverX.push(from: storeAX)

                func dumpX(_ db: AppDatabase) throws -> ([String], [String], [String], [String]) {
                    try db.writer.read { rawDB in
                        let people = try Row.fetchAll(rawDB, sql: """
                            SELECT p.id, p.email, p.name, p.companyID, p.companyManual
                            FROM people p JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                            WHERE s.accountHash = 'acct-x' ORDER BY p.id
                            """).map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)" }
                        let companies = try Row.fetchAll(rawDB, sql: """
                            SELECT c.id, c.name, c.auto
                            FROM companies c JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                            WHERE s.accountHash = 'acct-x' ORDER BY c.id
                            """).map { "\($0["id"] as String)|\($0["name"] as String)|\($0["auto"] as Int)" }
                        let domains = try Row.fetchAll(rawDB, sql: """
                            SELECT cd.domain, cd.companyID
                            FROM companyDomains cd JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                            WHERE s.accountHash = 'acct-x' ORDER BY cd.domain, cd.companyID
                            """).map { "\($0["domain"] as String)|\($0["companyID"] as String)" }
                        let syncRows = try Row.fetchAll(rawDB, sql: """
                            SELECT kind, id, serverRevision, dirty, pendingDelete, fieldStamps, COALESCE(acceptedSnapshot, '') AS snap
                            FROM syncItems WHERE accountHash = 'acct-x' ORDER BY kind, id
                            """).map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["serverRevision"] as Int64)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)|\($0["snap"] as String)" }
                        return (people, companies, domains, syncRows)
                    }
                }
                let xSnapBefore = try dumpX(dbA)

                let dbB = try AppDatabase(url: nil, syncClock: { baseTime }, itemSyncEnabled: true)
                let storeBY = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-y", enabled: true)
                try storeBY.activateAccount()
                let coY = try dbB.createCompany(name: "Y Shared \(seed)", domains: [shDom], at: baseTime)
                let empY = try dbB.savePerson(email: "ysh-\(seed)@\(shDom)", PersonChanges(name: "Y Shared Emp"), at: baseTime).person
                XCTAssertEqual(empY.companyID, coY.id)

                let storeAY = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-y", enabled: true)
                try storeAY.activateAccount()
                try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                XCTAssertEqual(try dbA.person(empY.id)?.companyID, coY.id, "seed=\(seed): Y employee must link to coY despite X holding companyDomains")

                let opTime = baseTime.addingTimeInterval(5)
                let expectedCompanyID: UUID?
                switch (seedIndex / 10) % 3 {
                case 0:
                    // Domain removal on Mac B.
                    _ = try dbB.updateCompany(coY.id, CompanyChanges(removeDomains: [shDom]), at: opTime)
                    expectedCompanyID = nil
                    sharedCrossAccountDomainRemovalsCount += 1
                case 1:
                    // Delete coY on Mac B (after temporarily moving empY to a manual company? No, delete an empty contender or delete coY via manual unlink of another person?
                    // Create a second Y company on a separate Mac or delete coY after clearing empY on Mac B, OR delete empty coY when a 2nd Y company also claims shDom!).
                    let dbB2 = try AppDatabase(url: nil, syncClock: { baseTime.addingTimeInterval(1) }, itemSyncEnabled: true)
                    let storeB2Y = ItemSyncStore(database: dbB2, writer: "mac-b2", accountHash: "acct-y", enabled: true)
                    try storeB2Y.activateAccount()
                    let contenderID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                    _ = try dbB2.createCompany(name: "Y Contender \(seed)", domains: [shDom], at: baseTime.addingTimeInterval(1), id: contenderID)
                    try serverY.converge([storeAY, storeBY, storeB2Y], reversePullOrder: rng.bool())
                    // Now contenderID (< coY) owns shDom; coY is empty -> delete coY on Mac B, then remove shDom from contenderID or delete contenderID after clearing!
                    // Better: delete coY (empty), then remove shDom from contenderID so empY unlinks too; or keep contenderID!
                    try dbB.deleteCompany(coY.id)
                    expectedCompanyID = contenderID
                    sharedCrossAccountDomainDeletesCount += 1
                default:
                    // Merge coY into a new Y target company on Mac B.
                    let targetY = try dbB.createCompany(name: "Y Target \(seed)", at: opTime)
                    _ = try dbB.mergeCompanies(into: targetY.id, from: coY.id, at: opTime.addingTimeInterval(1))
                    expectedCompanyID = targetY.id
                    sharedCrossAccountDomainMergesCount += 1
                }

                try serverY.converge([storeAY, storeBY], reversePullOrder: rng.bool())
                let dbARestart = try AppDatabase(url: sharedURL, syncClock: { baseTime.addingTimeInterval(10) }, itemSyncEnabled: true)
                let storeAYRestart = ItemSyncStore(database: dbARestart, writer: "mac-a", accountHash: "acct-y", enabled: true)
                try storeAYRestart.activateAccount()

                XCTAssertEqual(try dbARestart.person(empY.id)?.companyID, expectedCompanyID, "seed=\(seed): Mac A Y employee diverged under foreign-occupied domain")
                XCTAssertEqual(try dbB.person(empY.id)?.companyID, expectedCompanyID, "seed=\(seed): Mac B Y employee mismatch")
                XCTAssertEqual(try serverY.converge([storeAYRestart, storeBY], reversePullOrder: true), 0)

                // Account X rows must remain bit-for-bit untouched including `companyDomains`.
                let xSnapAfter = try dumpX(dbARestart)
                XCTAssertEqual(xSnapAfter.0, xSnapBefore.0, "seed=\(seed): X people mutated")
                XCTAssertEqual(xSnapAfter.1, xSnapBefore.1, "seed=\(seed): X companies mutated")
                XCTAssertEqual(xSnapAfter.2, xSnapBefore.2, "seed=\(seed): X companyDomains mutated")
                XCTAssertEqual(xSnapAfter.3, xSnapBefore.3, "seed=\(seed): X syncItems mutated")
                XCTAssertEqual(try dbARestart.company(coX.id)?.domains, [shDom])
                sharedCrossAccountDomainTrialsCount += 1
            }
        }

        print(
            "COMPANY_FUZZ_COUNTERS seeds=\(seedCount) merges=\(mergesCount) manualDeletes=\(manualDeletesCount) "
                + "domainRemovalsAfterMerge=\(domainRemovalsAfterMergeCount) wwwEmails=\(wwwEmailsCount) "
                + "mixedCaseEmails=\(mixedCaseEmailsCount) clearedClaimStateTrials=\(clearedClaimStateTrials) "
                + "autoCompanyManualPins=\(autoCompanyManualPinsCount) newEmployeeAfterPin=\(newEmployeeAfterPinCount) "
                + "domainTransfersOnDeleteOrDrop=\(domainTransfersOnDeleteOrDropCount) "
                + "threeWaySameDomainTrials=\(threeWaySameDomainTrialsCount) "
                + "threeWaySameDomainMerges=\(threeWaySameDomainMergesCount) "
                + "deleteVsEditWithUnsentManualLink=\(deleteVsEditWithUnsentManualLinkCount) "
                + "deleteVsEditWithRestart=\(deleteVsEditWithRestartCount) "
                + "mergeVsRemoteManualPin=\(mergeVsRemoteManualPinCount) "
                + "preSyncPeopleTrials=\(preSyncPeopleTrialsCount) "
                + "lateStartWithStaleLinks=\(lateStartWithStaleLinksCount) "
                + "accountSwitchTrials=\(accountSwitchTrialsCount) "
                + "signOutUnboundReturnTrials=\(signOutUnboundReturnTrialsCount) "
                + "otherAccountLocalActionsTrials=\(otherAccountLocalActionsTrialsCount) "
                + "calendarInOtherAccountTrials=\(calendarInOtherAccountTrialsCount) "
                + "calendarWhileSignedOutTrials=\(calendarWhileSignedOutTrialsCount) "
                + "accountSwitchBeforeFirstPushTrials=\(accountSwitchBeforeFirstPushTrialsCount) "
                + "sharedCrossAccountDomainTrials=\(sharedCrossAccountDomainTrialsCount) "
                + "sharedCrossAccountDomainRemovals=\(sharedCrossAccountDomainRemovalsCount) "
                + "sharedCrossAccountDomainDeletes=\(sharedCrossAccountDomainDeletesCount) "
                + "sharedCrossAccountDomainMerges=\(sharedCrossAccountDomainMergesCount) "
                + "voiceInvalidSpeakers=\(voiceInvalidSpeakersCount) "
                + "fastVsFullParityChecks=\(fastVsFullParityChecksCount) "
                + "noOpSaveTrials=\(noOpSaveTrialsCount) "
                + "cardChangeQueueInvariantChecks=\(cardChangeQueueInvariantChecksCount) "
                + "foreignLogoOrDomainEdits=\(foreignLogoOrDomainEditsCount) "
                + "syncOffMainParityChecks=\(syncOffMainParityChecksCount) "
                + "meetingImportParticipants=\(meetingImportParticipantsCount) "
                + "metadataOnlyPersonSaves=\(metadataOnlyPersonSavesCount) "
                + "sameNamePersonSaves=\(sameNamePersonSavesCount) "
                + "existingDomainResaves=\(existingDomainResavesCount) "
                + "savedPersonPeerParityChecks=\(savedPersonPeerParityChecksCount) "
                + "crossAccountPersonMetadataEdits=\(crossAccountPersonMetadataEditsCount) "
                + "realMeetingExportsImports=\(realMeetingExportsImportsCount) "
                + "receiverUnlinkedPeerEditChecks=\(receiverUnlinkedPeerEditChecksCount) "
                + "deleteSpaceRestorablyTrials=\(deleteSpaceRestorablyTrialsCount) "
                + "undoSpaceRestoreTrials=\(undoSpaceRestoreTrialsCount) "
                + "deleteLabelTrials=\(deleteLabelTrialsCount) "
                + "fullSyncLinkParityChecks=\(fullSyncLinkParityChecksCount)"
        )
        XCTAssertGreaterThan(realMeetingExportsImportsCount, 0)
        XCTAssertGreaterThan(receiverUnlinkedPeerEditChecksCount, 0)
        XCTAssertGreaterThan(deleteSpaceRestorablyTrialsCount, 0)
        XCTAssertGreaterThan(undoSpaceRestoreTrialsCount, 0)
        XCTAssertGreaterThan(deleteLabelTrialsCount, 0)
        XCTAssertGreaterThan(fullSyncLinkParityChecksCount, 0)
        XCTAssertGreaterThan(mergesCount, 0)
        XCTAssertGreaterThan(manualDeletesCount, 0)
        XCTAssertGreaterThan(domainRemovalsAfterMergeCount, 0)
        XCTAssertGreaterThan(wwwEmailsCount, 0)
        XCTAssertGreaterThan(mixedCaseEmailsCount, 0)
        XCTAssertGreaterThan(clearedClaimStateTrials, 0)
        XCTAssertGreaterThan(autoCompanyManualPinsCount, 0)
        XCTAssertGreaterThan(newEmployeeAfterPinCount, 0)
        XCTAssertGreaterThan(threeWaySameDomainTrialsCount, 0)
        XCTAssertGreaterThan(threeWaySameDomainMergesCount, 0)
        XCTAssertGreaterThan(deleteVsEditWithUnsentManualLinkCount, 0)
        XCTAssertGreaterThan(mergeVsRemoteManualPinCount, 0)
        XCTAssertGreaterThan(preSyncPeopleTrialsCount, 0)
        XCTAssertGreaterThan(lateStartWithStaleLinksCount, 0)
        XCTAssertGreaterThan(accountSwitchTrialsCount, 0)
        XCTAssertGreaterThan(signOutUnboundReturnTrialsCount, 0)
        XCTAssertGreaterThan(otherAccountLocalActionsTrialsCount, 0)
        XCTAssertGreaterThan(calendarInOtherAccountTrialsCount, 0)
        XCTAssertGreaterThan(calendarWhileSignedOutTrialsCount, 0)
        XCTAssertGreaterThan(accountSwitchBeforeFirstPushTrialsCount, 0)
        XCTAssertGreaterThan(sharedCrossAccountDomainTrialsCount, 0)
        XCTAssertGreaterThan(sharedCrossAccountDomainRemovalsCount, 0)
        XCTAssertGreaterThan(sharedCrossAccountDomainDeletesCount, 0)
        XCTAssertGreaterThan(sharedCrossAccountDomainMergesCount, 0)
        XCTAssertGreaterThan(voiceInvalidSpeakersCount, 0)
        XCTAssertGreaterThan(fastVsFullParityChecksCount, 0)
        XCTAssertGreaterThan(noOpSaveTrialsCount, 0)
        XCTAssertGreaterThan(cardChangeQueueInvariantChecksCount, 0)
        XCTAssertGreaterThan(foreignLogoOrDomainEditsCount, 0)
        XCTAssertGreaterThan(syncOffMainParityChecksCount, 0)
        XCTAssertGreaterThan(meetingImportParticipantsCount, 0)
        XCTAssertGreaterThan(metadataOnlyPersonSavesCount, 0)
        XCTAssertGreaterThan(sameNamePersonSavesCount, 0)
        XCTAssertGreaterThan(existingDomainResavesCount, 0)
        XCTAssertGreaterThan(savedPersonPeerParityChecksCount, 0)
        XCTAssertGreaterThan(crossAccountPersonMetadataEditsCount, 0)
    }

    // MARK: - Company Sync Regression Tests (Merge, Resurrect, Upgraded DB, www., Immediate Transfer)

    func testMergeNamedCompanyIntoLargerIDConvergesAcrossBothDeliveryOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Guarantee id(S) < id(T).
            let id1 = UUID(), id2 = UUID()
            let sID = id1.uuidString < id2.uuidString ? id1 : id2
            let tID = id1.uuidString < id2.uuidString ? id2 : id1

            _ = try dbA.createCompany(name: "Source S", domains: ["merge-repro.example"], at: t0, id: sID)
            _ = try dbA.createCompany(name: "Target T", at: t0, id: tID)
            let alice = try dbA.savePerson(email: "alice@merge-repro.example", PersonChanges(name: "Alice"), at: t0).person
            XCTAssertEqual(alice.companyID, sID)
            try server.converge([storeA, storeB])

            // Merge S into T on Mac A.
            _ = try dbA.mergeCompanies(into: tID, from: sID, at: t1)
            XCTAssertNil(try dbA.company(sID))
            XCTAssertEqual(try dbA.company(tID)?.domains, ["merge-repro.example"])
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, tID)

            // Sync to Mac B in both delivery orders.
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertNil(try dbB.company(sID), "reverse=\(reversePull): merged company S must be deleted on B")
            XCTAssertEqual(try dbB.company(tID)?.domains, ["merge-repro.example"], "reverse=\(reversePull)")
            XCTAssertEqual(try dbB.person(alice.id)?.companyID, tID, "reverse=\(reversePull): B must link Alice to T")
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB), "reverse=\(reversePull)")
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1), "reverse=\(reversePull)")
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }
    }

    func testMergedAutoCompanyNeverResurrectsWhenTargetRemovesDomainAndDeleteReturnsDomainImmediately() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // 1. Server-accepted auto company merged into manual company must NEVER resurrect when target removes domain (even offline).
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let alice = try dbA.savePerson(email: "alice@no-revive.example", PersonChanges(name: "Alice"), at: t0).person
            let autoID = try XCTUnwrap(alice.companyID)
            let manualT = try dbA.createCompany(name: "Manual Target", at: t0)
            try server.converge([storeA, storeB])

            _ = try dbA.mergeCompanies(into: manualT.id, from: autoID, at: t1)
            XCTAssertNil(try dbA.company(autoID))

            // Remove domain from manualT without syncing first: merged autoID must NOT resurrect!
            _ = try dbA.updateCompany(manualT.id, CompanyChanges(removeDomains: ["no-revive.example"]), at: t2)
            XCTAssertNil(try dbA.company(autoID), "explicitly merged auto company must never resurrect on local domain removal")
            XCTAssertNil(try dbA.person(alice.id)?.companyID)

            // Sync to Mac B: autoID stays gone on both Macs and both converge identically.
            try server.converge([storeA, storeB])
            XCTAssertNil(try dbA.company(autoID))
            XCTAssertNil(try dbB.company(autoID), "merged auto company must not resurrect on B")
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalPeople(dbA, now: t2), try canonicalPeople(dbB, now: t2))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 2. Deleting a winning company immediately returns the domain to a displaced loser in the same operation.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let id1 = UUID(), id2 = UUID()
            let winID = id1.uuidString < id2.uuidString ? id1 : id2
            let loseID = id1.uuidString < id2.uuidString ? id2 : id1

            _ = try dbA.createCompany(name: "Winner", domains: ["handoff.example"], at: t0, id: winID)
            _ = try dbB.createCompany(name: "Loser", domains: ["handoff.example"], at: t0, id: loseID)
            try server.converge([storeA, storeB])
            XCTAssertEqual(try dbA.company(winID)?.domains, ["handoff.example"])
            XCTAssertEqual(try dbA.company(loseID)?.domains, [])

            // Delete Winner on A (0 people): Loser must IMMEDIATELY regain handoff.example in the same call!
            try dbA.deleteCompany(winID)
            XCTAssertNil(try dbA.company(winID))
            XCTAssertEqual(try dbA.company(loseID)?.domains, ["handoff.example"], "loser must regain domain immediately upon winner deletion")

            // Sync to B: B also deletes Winner and returns handoff.example to Loser.
            try server.converge([storeA, storeB])
            XCTAssertNil(try dbB.company(winID))
            XCTAssertEqual(try dbB.company(loseID)?.domains, ["handoff.example"])
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testUpgradedDatabaseWithoutSyncCompanyDomainsTransfersDomainOnWinnerRemoval() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let id1 = UUID(), id2 = UUID()
        let winID = id1.uuidString < id2.uuidString ? id1 : id2
        let loseID = id1.uuidString < id2.uuidString ? id2 : id1

        _ = try dbA.createCompany(name: "Legacy Win", domains: ["legacy-claim.example"], at: t0, id: winID)
        _ = try dbB.createCompany(name: "Legacy Lose", domains: ["legacy-claim.example"], at: t0, id: loseID)
        try server.converge([storeA, storeB])

        // Simulate an upgraded database on Mac A without `syncCompanyDomainClaims`;
        // loser's domain claim exists ONLY in `syncItems.acceptedSnapshot`.
        try dbA.writer.write { rawDB in
            try rawDB.execute(sql: "DROP TABLE IF EXISTS syncCompanyDomainClaims")
        }
        try dbA.configureItemSyncTracking(enabled: true)

        // Remove domain from Winner on Mac A; add employee on Mac B (a fresh/new Mac).
        _ = try dbA.updateCompany(winID, CompanyChanges(removeDomains: ["legacy-claim.example"]), at: t1)
        let eve = try dbB.savePerson(email: "eve@legacy-claim.example", PersonChanges(name: "Eve"), at: t1).person
        try server.converge([storeA, storeB])

        XCTAssertEqual(try dbA.company(loseID)?.domains, ["legacy-claim.example"], "upgraded DB without sync_company_domains must still transfer domain to loser")
        XCTAssertEqual(try dbB.company(loseID)?.domains, ["legacy-claim.example"])
        XCTAssertEqual(try dbA.person(eve.id)?.companyID, loseID, "upgraded DB must link Eve to loser, not nil")
        XCTAssertEqual(try dbB.person(eve.id)?.companyID, loseID)
        XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
        XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1))
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testWWWSubdomainEmailConvergesWithNormalizedCompanyDomain() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")

        // Sync OFF behavior remains unchanged.
        XCTAssertEqual(CompanyDomain.work(email: "sky@www.jade.example"), "www.jade.example")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let sky = try dbA.savePerson(email: "Sky@WWW.Jade.Example", PersonChanges(name: "Sky"), at: t0).person
            let companyID = try XCTUnwrap(sky.companyID)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertNotNil(try dbA.company(companyID), "reverse=\(reversePull)")
            XCTAssertNotNil(try dbB.company(companyID), "reverse=\(reversePull): company for www. email must exist on B")
            XCTAssertEqual(try dbA.person(sky.id)?.companyID, companyID, "reverse=\(reversePull)")
            XCTAssertEqual(try dbB.person(sky.id)?.companyID, companyID, "reverse=\(reversePull): Sky must stay linked on B")
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB), "reverse=\(reversePull)")
            XCTAssertEqual(try canonicalPeople(dbA, now: t0), try canonicalPeople(dbB, now: t0), "reverse=\(reversePull)")
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }
    }

    func testIncrementalReconcileBenchmark500And4000People() throws {
        let now = calendarDate("2026-11-18T14:00:00Z")

        func measure(peopleCount: Int, companyCount: Int) throws -> Double {
            let db = try AppDatabase(url: nil, syncClock: { now }, itemSyncEnabled: true)
            let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try store.activateAccount()

            let stamp = AppDatabase.timestamp(now)
            var companyIDs: [String] = []
            companyIDs.reserveCapacity(companyCount)
            try db.writer.write { rawDB in
                try rawDB.execute(
                    sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                    arguments: [AppDatabase.syncItemsApplyingKey, Data([1])]
                )
                defer {
                    try? rawDB.execute(
                        sql: "DELETE FROM syncState WHERE key = ?",
                        arguments: [AppDatabase.syncItemsApplyingKey]
                    )
                }
                for c in 0..<companyCount {
                    let cid = UUID().uuidString
                    companyIDs.append(cid)
                    let dom = "benchco\(c).example"
                    try rawDB.execute(
                        sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, ?, '', 0, ?, ?)",
                        arguments: [cid, "BenchCo \(c)", stamp, stamp]
                    )
                    try rawDB.execute(
                        sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)",
                        arguments: [dom, cid]
                    )
                    var snap = ItemRecord(kind: ItemSyncKind.company, id: cid, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
                    snap.setField("name", value: .string("BenchCo \(c)"), at: 1000, writer: "mac-a")
                    snap.setField("auto", value: .bool(false), at: 1000, writer: "mac-a")
                    snap.upsertChild(
                        "domains",
                        strategy: .byID,
                        row: ItemChildRow(
                            id: dom,
                            fields: [
                                "domain": ItemField(value: .string(dom), stamp: .edited(updatedAt: 1000, writer: "mac-a")),
                                "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 1000, writer: "mac-a"))
                            ]
                        )
                    )
                    let snapJSON = try AppDatabase.encodeSyncJSON(snap)
                    try rawDB.execute(
                        sql: """
                            INSERT INTO syncItems(kind, id, accountHash, serverRevision, serverWriter, acceptedSnapshot, dirty, dirtyAt, fieldStamps, updatedAt)
                            VALUES (?, ?, 'acct-1', 1, 'mac-a', ?, 0, '', '{}', ?)
                            """,
                        arguments: [ItemSyncKind.company, cid, snapJSON, stamp]
                    )
                }
                for p in 0..<peopleCount {
                    let domainIdx = p % companyCount
                    let email = p.isMultiple(of: 5) ? "personal\(p)@gmail.com" : "emp\(p)@benchco\(domainIdx).example"
                    let pid = AppDatabase.personID(for: email).uuidString
                    let cid: String? = p.isMultiple(of: 5) ? nil : companyIDs[domainIdx]
                    try rawDB.execute(
                        sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, ?, ?, ?, 0, ?, ?)",
                        arguments: [pid, email, "Emp \(p)", cid, stamp, stamp]
                    )
                }
            }

            // Build 30 incoming records: 15 companies + 15 people.
            var incoming: [ItemRecord] = []
            for i in 0..<15 {
                let cid = UUID().uuidString
                var co = ItemRecord(kind: ItemSyncKind.company, id: cid, version: ItemSyncVersion(revision: 1, writer: "mac-b"))
                co.setField("name", value: .string("Incoming Co \(i)"), at: 1000, writer: "mac-b")
                co.setField("auto", value: .bool(false), at: 1000, writer: "mac-b")
                co.upsertChild(
                    "domains",
                    strategy: .byID,
                    row: ItemChildRow(
                        id: "incoming\(i).example",
                        fields: [
                            "domain": ItemField(value: .string("incoming\(i).example"), stamp: .edited(updatedAt: 1000, writer: "mac-b")),
                            "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 1000, writer: "mac-b"))
                        ]
                    )
                )
                incoming.append(co)

                let email = "new\(i)@incoming\(i).example"
                let pid = AppDatabase.personID(for: email).uuidString
                var person = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: 1, writer: "mac-b"))
                person.setField("email", value: .string(email), at: 1000, writer: "mac-b")
                person.setField("name", value: .string("New \(i)"), at: 1000, writer: "mac-b")
                person.setField("companyID", value: .string(cid), at: 1000, writer: "mac-b")
                person.setField("companyManual", value: .bool(false), at: 1000, writer: "mac-b")
                incoming.append(person)
            }

            let tStart = ContinuousClock.now
            for rec in incoming {
                _ = try store.applyRemote(rec)
            }
            let dur = ContinuousClock.now - tStart
            return Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
        }

        let ms500 = try measure(peopleCount: 500, companyCount: 100)
        let ms4000 = try measure(peopleCount: 4000, companyCount: 300)
        print(String(format: "RECONCILE_SCALE_BENCH 30_records(500p/100c=%.2fms 4000p/300c=%.2fms ratio=%.2fx)", ms500, ms4000, ms4000 / max(0.01, ms500)))
        XCTAssertGreaterThan(ms500, 0)
        XCTAssertGreaterThan(ms4000, 0)
    }

    // MARK: - Surviving Company Ownership & Dangling-Link Regression Tests

    func testEmptyAutoCompanyNeverStealsDomainFromSurvivingAutoCompanyAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // Repeat 20 times with fresh random UUIDs to hit both `id(A) < id(B)` and `id(B) < id(A)`
        // and both delivery orders.
        var sawALessThanB = false
        var sawBLessThanA = false
        for iteration in 0..<20 {
            let reversePull = iteration.isMultiple(of: 2)
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Both Macs create an @alpha.example person and their own auto company.
            let annA = try dbA.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann"), at: t0).person
            let annB = try dbB.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann"), at: t0).person
            let autoA = try XCTUnwrap(annA.companyID)
            let autoB = try XCTUnwrap(annB.companyID)
            if autoA.uuidString < autoB.uuidString { sawALessThanB = true } else { sawBLessThanA = true }

            // On B, pin Ann manually to B's auto company and push B first.
            _ = try dbB.updatePerson(annB.id, PersonChanges(company: .id(autoB)), at: t1)
            try server.push(from: storeB)

            // Converge A and B: A's auto company has 0 people and is pruned; B's surviving auto
            // company must keep `alpha.example` identically on BOTH Macs.
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let coOnA = try XCTUnwrap(dbA.company(autoB), "iter=\(iteration): surviving company missing on A")
            let coOnB = try XCTUnwrap(dbB.company(autoB), "iter=\(iteration): surviving company missing on B")
            XCTAssertEqual(coOnA.domains, ["alpha.example"], "iter=\(iteration): domain disappeared on A")
            XCTAssertEqual(coOnB.domains, ["alpha.example"], "iter=\(iteration): domain disappeared on B")
            XCTAssertNil(try dbA.company(autoA), "iter=\(iteration): empty auto company must be pruned on A")
            XCTAssertNil(try dbB.company(autoA), "iter=\(iteration): empty auto company must be pruned on B")
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)

            // Also test moving A's sole employee to a brand-new named company while B has another
            // employee on @beta.example (same domain on both Macs, A empties its auto company).
            let pA = try dbA.savePerson(email: "one@beta.example", PersonChanges(name: "One"), at: t0).person
            let pB = try dbB.savePerson(email: "two@beta.example", PersonChanges(name: "Two"), at: t0).person
            _ = try dbA.updatePerson(pA.id, PersonChanges(company: .named("Other Beta")), at: t1)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let betaOnA = try XCTUnwrap(dbA.person(pB.id)?.companyID.flatMap { try dbA.company($0) })
            let betaOnB = try XCTUnwrap(dbB.person(pB.id)?.companyID.flatMap { try dbB.company($0) })
            XCTAssertEqual(betaOnA.id, betaOnB.id)
            XCTAssertEqual(betaOnA.domains, ["beta.example"], "iter=\(iteration): beta.example missing on A")
            XCTAssertEqual(betaOnB.domains, ["beta.example"], "iter=\(iteration): beta.example missing on B")
        }
        XCTAssertTrue(sawALessThanB && sawBLessThanA, "expected both UUID orderings across 20 runs")
    }

    func testPinnedAutoCompanyKeepsDomainAndReceivesNewDomainEmployeesWithoutShadowDuplicate() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // Ann exists on both Macs with separate auto companies; B pins Ann to B's auto
        // company; both push & converge; then a new @alpha.example employee is added.
        // Regardless of whether id(autoA) < id(autoB), shadow autoA must NEVER steal alpha.example
        // or create a second company leaving Ann's company unnamed and domainless.
        var sawALessThanB = false
        var sawBLessThanA = false
        for iteration in 0..<20 {
            let reversePull = iteration.isMultiple(of: 2)
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let annA = try dbA.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann"), at: t0).person
            let annB = try dbB.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann"), at: t0).person
            let autoA = try XCTUnwrap(annA.companyID)
            let autoB = try XCTUnwrap(annB.companyID)
            if autoA.uuidString < autoB.uuidString { sawALessThanB = true } else { sawBLessThanA = true }

            _ = try dbB.updatePerson(annB.id, PersonChanges(company: .id(autoB)), at: t1)

            // Both push (so BOTH autoA and autoB exist on the server and in syncItems!).
            try server.push(from: storeA)
            try server.push(from: storeB)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertEqual(try dbA.companies().map(\.id), [autoB], "iter=\(iteration): only B's surviving company should remain on A")
            XCTAssertEqual(try dbB.companies().map(\.id), [autoB], "iter=\(iteration): only B's surviving company should remain on B")
            XCTAssertEqual(try dbA.company(autoB)?.domains, ["alpha.example"])
            XCTAssertEqual(try dbB.company(autoB)?.domains, ["alpha.example"])

            // Add a brand-new employee @alpha.example on A (where shadow autoA exists in syncItems!).
            let ben = try dbA.savePerson(email: "ben@alpha.example", PersonChanges(name: "Ben"), at: t2).person
            XCTAssertEqual(ben.companyID, autoB, "iter=\(iteration): new employee must join Ann's company, not resurrect shadow autoA")
            XCTAssertEqual(try dbA.companies().count, 1, "iter=\(iteration): must not create a second company on A")

            try server.converge([storeA, storeB], reversePullOrder: !reversePull)
            XCTAssertEqual(try dbA.companies().map(\.id), [autoB])
            XCTAssertEqual(try dbB.companies().map(\.id), [autoB])
            XCTAssertEqual(try dbA.company(autoB)?.domains, ["alpha.example"])
            XCTAssertEqual(try dbB.company(autoB)?.domains, ["alpha.example"])
            XCTAssertEqual(try dbA.person(ben.id)?.companyID, autoB)
            XCTAssertEqual(try dbB.person(ben.id)?.companyID, autoB)
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
        XCTAssertTrue(sawALessThanB && sawBLessThanA, "expected both UUID orderings across 20 runs")
    }

    func testManualDeleteOfSyncedCompanyLeavesNoDanglingPersonLinkAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let co = try dbA.createCompany(name: "TempCo", domains: ["tempco.example"], at: t0)
            try server.converge([storeA, storeB])

            // Offline: A manually deletes empty TempCo while B manually pins Pat to TempCo.
            try dbA.deleteCompany(co.id)
            let pat = try dbB.savePerson(
                email: "pat@other.example",
                PersonChanges(name: "Pat", company: .id(co.id)),
                at: t1
            ).person
            XCTAssertEqual(pat.companyID, co.id)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            // Neither Mac has TempCo, and neither Mac has a dangling `people.companyID`.
            XCTAssertNil(try dbA.company(co.id))
            XCTAssertNil(try dbB.company(co.id))
            let patA = try XCTUnwrap(dbA.person(pat.id))
            let patB = try XCTUnwrap(dbB.person(pat.id))
            XCTAssertNil(patA.companyID, "reverse=\(reversePull): dangling companyID must be cleared on A")
            XCTAssertNil(patB.companyID, "reverse=\(reversePull): dangling companyID must be cleared on B")
            XCTAssertTrue(patA.companyManual)
            XCTAssertTrue(patB.companyManual)
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testMergeWithThirdClaimantTransfersDomainToMiddleNamedCompanyAcrossThreeMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbC = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            try storeC.activateAccount()
            let server = MemoryItemServer()

            // Guarantee id(S) < id(T) < id(U).
            let sortedIDs = [UUID(), UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let sID = sortedIDs[0]
            let tID = sortedIDs[1]
            let uID = sortedIDs[2]

            _ = try dbA.createCompany(name: "Company S", domains: ["triad.example"], at: t0, id: sID)
            _ = try dbA.createCompany(name: "Company U", at: t0, id: uID)
            let alice = try dbA.savePerson(email: "alice@triad.example", PersonChanges(name: "Alice"), at: t0).person
            _ = try dbB.createCompany(name: "Company T", domains: ["triad.example"], at: t0, id: tID)

            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)
            XCTAssertEqual(try dbA.company(sID)?.domains, ["triad.example"])
            XCTAssertEqual(try dbA.company(tID)?.domains, [])
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, sID)

            // Merge S into U on Mac A: T (middle ID) must win triad.example immediately on A as well as on B and C.
            _ = try dbA.mergeCompanies(into: uID, from: sID, at: t1)
            XCTAssertNil(try dbA.company(sID), "reverse=\(reversePull)")
            XCTAssertEqual(try dbA.company(tID)?.domains, ["triad.example"], "reverse=\(reversePull): T must win triad.example on A immediately")
            XCTAssertEqual(try dbA.company(uID)?.domains, [], "reverse=\(reversePull): U must not beat T on A")
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, tID, "reverse=\(reversePull): Alice must link to T on A")

            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)
            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertNil(try db.company(sID), "reverse=\(reversePull) \(label)")
                XCTAssertEqual(try db.company(tID)?.domains, ["triad.example"], "reverse=\(reversePull) \(label)")
                XCTAssertEqual(try db.company(uID)?.domains, [], "reverse=\(reversePull) \(label)")
                XCTAssertEqual(try db.person(alice.id)?.companyID, tID, "reverse=\(reversePull) \(label)")
            }
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbC))
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1))
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbC, now: t1))
            XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)

            // U kept its dormant claim to triad.example: if T later drops triad.example, U gets it everywhere.
            _ = try dbB.updateCompany(tID, CompanyChanges(removeDomains: ["triad.example"]), at: t2)
            XCTAssertEqual(try dbB.company(uID)?.domains, ["triad.example"])
            try server.converge([storeA, storeB, storeC], reversePullOrder: !reversePull)
            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertEqual(try db.company(uID)?.domains, ["triad.example"], "reverse=\(reversePull) \(label)")
                XCTAssertEqual(try db.person(alice.id)?.companyID, uID, "reverse=\(reversePull) \(label)")
            }
            XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)
        }
    }

    func testUnsentManualPersonLinkSurvivesDeleteAndConcurrentRevivalAcrossRestart() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-unsent-manual-link-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        for pushBeforeRevival in [false, true] {
            let urlB = scratchDir.appendingPathComponent("mac-b-\(pushBeforeRevival).sqlite")
            let clockA = ClockBox(t0)
            let clockB = ClockBox(t0)
            let clockC = ClockBox(t0)

            let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
            var dbB = try AppDatabase(url: urlB, syncClock: { clockB.now }, itemSyncEnabled: true)
            let dbC = try AppDatabase(url: nil, syncClock: { clockC.now }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            var storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            try storeC.activateAccount()
            let server = MemoryItemServer()

            // Empty company exists on all three Macs.
            let co = try dbA.createCompany(name: "Harbor Labs", at: t0)
            try server.converge([storeA, storeB, storeC])

            // Offline: A deletes it, B creates Pat manually pinned to it (UNSENT), C renames it.
            clockA.now = t1
            clockB.now = t1
            clockC.now = t1.addingTimeInterval(5)
            try dbA.deleteCompany(co.id)
            let pat = try dbB.savePerson(
                email: "pat@other.example",
                PersonChanges(name: "Pat", company: .id(co.id)),
                at: t1
            ).person
            XCTAssertEqual(pat.companyID, co.id)
            _ = try dbC.updateCompany(co.id, CompanyChanges(name: "Harbor Labs Renamed"), at: t1.addingTimeInterval(5))

            // A pushes deletion, B receives it: no dangling pointer in Pat's card.
            try server.push(from: storeA)
            try server.pull(into: storeB)
            XCTAssertNil(try dbB.company(co.id))
            XCTAssertNil(try dbB.person(pat.id)?.companyID, "no dangling companyID while company is deleted")
            XCTAssertEqual(try dbB.person(pat.id)?.companyManual, true)

            // Restart Mac B from disk before the concurrent edit arrives.
            dbB = try AppDatabase(url: urlB, syncClock: { clockB.now }, itemSyncEnabled: true)
            storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeB.activateAccount()

            if pushBeforeRevival {
                try server.push(from: storeB)
            }

            // C pulls deletion, merges its winning rename (live edit beats delete), and pushes revived rev 3;
            // B pulls the revived company.
            try server.pull(into: storeC)
            try server.push(from: storeC)
            try server.pull(into: storeB)
            XCTAssertEqual(try dbB.company(co.id)?.name, "Harbor Labs Renamed")
            XCTAssertEqual(try dbB.person(pat.id)?.companyID, co.id, "pushBeforeRevival=\(pushBeforeRevival): unsent manual link must return with revived company after restart")

            // Converge all three Macs: company is revived and Pat is manually linked to it everywhere.
            try server.converge([storeA, storeB, storeC])
            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertEqual(try db.company(co.id)?.name, "Harbor Labs Renamed", "pushBeforeRevival=\(pushBeforeRevival) \(label)")
                XCTAssertEqual(try db.person(pat.id)?.companyID, co.id, "pushBeforeRevival=\(pushBeforeRevival) \(label)")
                XCTAssertEqual(try db.person(pat.id)?.companyManual, true, "pushBeforeRevival=\(pushBeforeRevival) \(label)")
            }
            XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)
        }

        // Explicit user change to `.none` while company is deleted must NOT be overridden on revival.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbC = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            try storeC.activateAccount()
            let server = MemoryItemServer()

            let co = try dbA.createCompany(name: "Clearable Co", at: t0)
            try server.converge([storeA, storeB, storeC])

            try dbA.deleteCompany(co.id)
            let quinn = try dbB.savePerson(
                email: "quinn@other.example",
                PersonChanges(name: "Quinn", company: .id(co.id)),
                at: t1
            ).person
            _ = try dbC.updateCompany(co.id, CompanyChanges(name: "Clearable Co v2"), at: t1.addingTimeInterval(5))

            try server.push(from: storeA)
            try server.pull(into: storeB)
            XCTAssertNil(try dbB.person(quinn.id)?.companyID)

            // User on B explicitly clears Quinn's company while co is deleted.
            _ = try dbB.updatePerson(quinn.id, PersonChanges(company: PersonCompanyChange.none), at: t2)

            try server.pull(into: storeC)
            try server.push(from: storeC)
            try server.converge([storeA, storeB, storeC])
            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertEqual(try db.company(co.id)?.name, "Clearable Co v2", label)
                XCTAssertNil(try db.person(quinn.id)?.companyID, "\(label): explicit .none choice must stay cleared after company revival (co=\(co.id))")
                XCTAssertEqual(try db.person(quinn.id)?.companyManual, true, label)
            }
            XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)
        }
    }

    func testMergeDoesNotOverwriteRemoteManualCompanyChoice() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for reversePull in [false, true] {
            for autoSource in [true, false] {
                let clockA = ClockBox(t0)
                let clockB = ClockBox(t0)
                let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
                let dbB = try AppDatabase(url: nil, syncClock: { clockB.now }, itemSyncEnabled: true)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                try storeA.activateAccount()
                try storeB.activateAccount()
                let server = MemoryItemServer()

                let acme = try dbA.createCompany(name: "Acme", at: t0)
                let target = try dbA.createCompany(name: "Target Corp", at: t0)
                let sourceID: UUID
                let alice: PersonRecord
                if autoSource {
                    alice = try dbA.savePerson(email: "alice@oldco.example", PersonChanges(name: "Alice"), at: t0).person
                    sourceID = try XCTUnwrap(alice.companyID)
                } else {
                    let src = try dbA.createCompany(name: "OldCo", domains: ["oldco.example"], at: t0)
                    sourceID = src.id
                    alice = try dbA.savePerson(email: "alice@oldco.example", PersonChanges(name: "Alice"), at: t0).person
                }
                let bobAuto = try dbA.savePerson(email: "bob@oldco.example", PersonChanges(name: "Bob"), at: t0).person
                let caraManual = try dbA.savePerson(
                    email: "cara@other.example",
                    PersonChanges(name: "Cara", company: .id(sourceID)),
                    at: t0
                ).person
                XCTAssertEqual(alice.companyID, sourceID)
                XCTAssertFalse(alice.companyManual)
                XCTAssertEqual(bobAuto.companyID, sourceID)
                XCTAssertFalse(bobAuto.companyManual)
                XCTAssertEqual(caraManual.companyID, sourceID)
                XCTAssertTrue(caraManual.companyManual)
                try server.converge([storeA, storeB])

                // At t1 on Mac A: user manually moves Alice to Acme.
                clockA.now = t1
                _ = try dbA.updatePerson(alice.id, PersonChanges(company: .id(acme.id)), at: t1)

                // Later at t2 > t1 on Mac B (where Alice is still auto-linked to sourceID): merge sourceID into target.
                clockB.now = t2
                _ = try dbB.mergeCompanies(into: target.id, from: sourceID, at: t2)

                // Alice's row on Mac B must NOT have been stamped as edited by the merge (she was auto-linked).
                let aliceStateOnB = try dbB.syncItemState(kind: ItemSyncKind.person, id: alice.id.uuidString)
                XCTAssertNil(aliceStateOnB?.fieldStamps["companyID"], "merge must not stamp companyID on auto-linked people")
                XCTAssertNil(aliceStateOnB?.fieldStamps["companyManual"], "merge must not stamp companyManual on auto-linked people")
                // Cara WAS manually pinned to sourceID, so her move to target MUST be stamped.
                let caraStateOnB = try dbB.syncItemState(kind: ItemSyncKind.person, id: caraManual.id.uuidString)
                XCTAssertNotNil(caraStateOnB?.fieldStamps["companyID"], "merge must stamp companyID on already-manual people")
                XCTAssertNotNil(caraStateOnB?.fieldStamps["companyManual"], "merge must stamp companyManual on already-manual people")

                // Converge in both delivery orders: Alice MUST stay manually pinned to Acme on both Macs!
                try server.converge([storeA, storeB], reversePullOrder: reversePull)

                for (label, db) in [("A", dbA), ("B", dbB)] {
                    XCTAssertNil(try db.company(sourceID), "reverse=\(reversePull) auto=\(autoSource) \(label)")
                    XCTAssertEqual(try db.company(target.id)?.domains, ["oldco.example"], "reverse=\(reversePull) auto=\(autoSource) \(label)")

                    let a = try XCTUnwrap(db.person(alice.id))
                    XCTAssertEqual(a.companyID, acme.id, "reverse=\(reversePull) auto=\(autoSource) \(label): Alice must stay in Acme")
                    XCTAssertTrue(a.companyManual, "reverse=\(reversePull) auto=\(autoSource) \(label): Alice must remain manual")

                    let b = try XCTUnwrap(db.person(bobAuto.id))
                    XCTAssertEqual(b.companyID, target.id, "reverse=\(reversePull) auto=\(autoSource) \(label): auto-linked Bob follows domain to target")
                    XCTAssertFalse(b.companyManual, "reverse=\(reversePull) auto=\(autoSource) \(label): Bob stays non-manual")

                    let c = try XCTUnwrap(db.person(caraManual.id))
                    XCTAssertEqual(c.companyID, target.id, "reverse=\(reversePull) auto=\(autoSource) \(label): manually pinned Cara moves to target")
                    XCTAssertTrue(c.companyManual, "reverse=\(reversePull) auto=\(autoSource) \(label): Cara stays manual")
                }
                XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
                XCTAssertEqual(try canonicalPeople(dbA, now: t2), try canonicalPeople(dbB, now: t2))
                XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
            }
        }
    }

    func testCompanyDeletionTombstoneUploadsAndDeletesCompanyOnPeerMac() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // 1. Plain manual delete of a synced company emits a tombstone through normal upload and deletes it on Mac B.
        do {
            let clockA = ClockBox(t0)
            let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let co = try dbA.createCompany(name: "Solstice", domains: ["solstice.example"], at: t0)
            try server.converge([storeA, storeB])
            XCTAssertNotNil(try dbB.company(co.id))

            clockA.now = t1
            try dbA.deleteCompany(co.id)
            XCTAssertNil(try dbA.company(co.id))

            let coKey = ItemSyncKey(kind: ItemSyncKind.company, id: co.id.uuidString)
            XCTAssertTrue(try storeA.dirtyItemKeys().contains(coKey), "company deletion must mark item dirty for normal upload")
            let uploads = try storeA.preparePendingUploads()
            let tombstone = try XCTUnwrap(uploads.first { $0.kind == ItemSyncKind.company && $0.id == co.id.uuidString })
            XCTAssertTrue(tombstone.isDeleted, "normal upload must emit a deleted tombstone for deleted company")
            XCTAssertNotNil(tombstone.tombstone)

            // Confirm on Mac A and deliver that exact tombstone to Mac B.
            try storeA.confirmUpload(tombstone)
            XCTAssertTrue(try storeA.preparePendingUploads().isEmpty)
            XCTAssertEqual(try dbA.syncItemState(kind: ItemSyncKind.company, id: co.id.uuidString)?.baseline?.accepted?.isDeleted, true)

            let applyResult = try storeB.applyRemote(tombstone)
            XCTAssertTrue(applyResult.applied)
            XCTAssertFalse(applyResult.needsUpload)
            XCTAssertNil(try dbB.company(co.id), "delivered company tombstone must delete the company on Mac B")
            XCTAssertTrue(try storeB.preparePendingUploads().isEmpty)
        }

        // 2. Delete while initial create upload is still in flight (unconfirmed): once create confirms,
        //    the follow-up upload still sends the tombstone and deletes the company on Mac B.
        do {
            let clockA = ClockBox(t0)
            let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()

            let co = try dbA.createCompany(name: "InFlight Co", domains: ["inflight.example"], at: t0)
            let initialUploads = try storeA.preparePendingUploads()
            let createRecord = try XCTUnwrap(initialUploads.first { $0.kind == ItemSyncKind.company && $0.id == co.id.uuidString })
            XCTAssertFalse(createRecord.isDeleted)

            // Deliver rev 1 to Mac B before Mac A's confirmation arrives, and delete locally on Mac A in the meantime.
            _ = try storeB.applyRemote(createRecord)
            XCTAssertNotNil(try dbB.company(co.id))
            clockA.now = t1
            try dbA.deleteCompany(co.id)

            // Now rev 1 confirmation arrives on Mac A: pending tombstone must stay dirty and upload next.
            try storeA.confirmUpload(createRecord)
            let followUpUploads = try storeA.preparePendingUploads()
            let tombstone = try XCTUnwrap(followUpUploads.first { $0.kind == ItemSyncKind.company && $0.id == co.id.uuidString })
            XCTAssertTrue(tombstone.isDeleted, "delete made while create upload was in flight must emit tombstone after confirm")

            try storeA.confirmUpload(tombstone)
            _ = try storeB.applyRemote(tombstone)
            XCTAssertNil(try dbB.company(co.id), "tombstone after in-flight create must delete company on Mac B")
            XCTAssertTrue(try storeA.preparePendingUploads().isEmpty)
            XCTAssertTrue(try storeB.preparePendingUploads().isEmpty)
        }

        // 3. Merging a synced company also uploads its deletion tombstone through normal upload to Mac B.
        do {
            let clockA = ClockBox(t0)
            let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let src = try dbA.createCompany(name: "Source Co", domains: ["srcmerge.example"], at: t0)
            let dst = try dbA.createCompany(name: "Dest Co", at: t0)
            try server.converge([storeA, storeB])

            clockA.now = t2
            _ = try dbA.mergeCompanies(into: dst.id, from: src.id, at: t2)
            let uploads = try storeA.preparePendingUploads()
            let srcTombstone = try XCTUnwrap(uploads.first { $0.kind == ItemSyncKind.company && $0.id == src.id.uuidString })
            XCTAssertTrue(srcTombstone.isDeleted, "merge must emit deletion tombstone for source company")
            for rec in uploads {
                try storeA.confirmUpload(rec)
                _ = try storeB.applyRemote(rec)
            }
            XCTAssertNil(try dbB.company(src.id))
            XCTAssertEqual(try dbB.company(dst.id)?.domains, ["srcmerge.example"])
            XCTAssertTrue(try storeA.preparePendingUploads().isEmpty)
            XCTAssertTrue(try storeB.preparePendingUploads().isEmpty)
        }
    }

    func testSyncedManualPersonLinkRestoredAcrossThreeMacsWhenThirdMacRevivesDeletedCompany() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for reversePull in [false, true] {
            let clockA = ClockBox(t0)
            let clockB = ClockBox(t0)
            let clockC = ClockBox(t0)

            let dbA = try AppDatabase(url: nil, syncClock: { clockA.now }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { clockB.now }, itemSyncEnabled: true)
            let dbC = try AppDatabase(url: nil, syncClock: { clockC.now }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            try storeC.activateAccount()
            let server = MemoryItemServer()

            // Empty company synced across all three Macs.
            let co = try dbA.createCompany(name: "Aurora Labs", at: t0)
            try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull)

            // Mac B manually links Pat to `co` AND pushes it to the server (already synced & clean on B).
            clockB.now = t1
            let pat = try dbB.savePerson(
                email: "pat@elsewhere.example",
                PersonChanges(name: "Pat", company: .id(co.id)),
                at: t1
            ).person
            XCTAssertEqual(pat.companyID, co.id)
            try server.push(from: storeB)
            XCTAssertTrue(try storeB.preparePendingUploads().isEmpty, "Pat's manual link must already be synced")
            XCTAssertEqual(try dbB.syncItemState(kind: ItemSyncKind.person, id: pat.id.uuidString)?.dirty, false)

            // Mac A (before pulling Pat, so `co` is still empty there) deletes `co` and pushes the tombstone.
            clockA.now = t1.addingTimeInterval(1)
            try dbA.deleteCompany(co.id)
            try server.push(from: storeA)

            // Mac C concurrently edits `co` at a later timestamp so its live edit beats the deletion.
            clockC.now = t2
            _ = try dbC.updateCompany(co.id, CompanyChanges(name: "Aurora Labs Revived"), at: t2)

            // Both Mac A and Mac B now observe Pat + the deletion tombstone before revival:
            // neither Mac has a dangling `people.companyID`, and neither re-uploads Pat.
            try server.pull(into: storeA, reverseOrder: reversePull)
            try server.pull(into: storeB, reverseOrder: reversePull)
            for (label, db, store) in [("A", dbA, storeA), ("B", dbB, storeB)] {
                XCTAssertNil(try db.company(co.id), "reverse=\(reversePull) \(label): company must be deleted before revival")
                XCTAssertNil(try db.person(pat.id)?.companyID, "reverse=\(reversePull) \(label): no dangling link while deleted")
                XCTAssertEqual(try db.person(pat.id)?.companyManual, true, "reverse=\(reversePull) \(label)")
                XCTAssertTrue(try store.preparePendingUploads().isEmpty, "reverse=\(reversePull) \(label): synced person must not echo")
            }

            // Mac C pulls deletion + Pat, revives `co` via its winning edit, and pushes rev 3.
            try server.pull(into: storeC, reverseOrder: reversePull)
            try server.push(from: storeC)

            // Mac A and Mac B pull ONLY the revived company (Pat was never re-uploaded!).
            try server.pull(into: storeA, reverseOrder: reversePull)
            try server.pull(into: storeB, reverseOrder: reversePull)

            for (label, db) in [("A", dbA), ("B", dbB), ("C", dbC)] {
                XCTAssertEqual(try db.company(co.id)?.name, "Aurora Labs Revived", "reverse=\(reversePull) \(label)")
                XCTAssertEqual(
                    try db.person(pat.id)?.companyID,
                    co.id,
                    "reverse=\(reversePull) \(label): already-synced manual link must be restored when third Mac revives deleted company"
                )
                XCTAssertEqual(try db.person(pat.id)?.companyManual, true, "reverse=\(reversePull) \(label)")
            }
            XCTAssertEqual(try server.converge([storeA, storeB, storeC], reversePullOrder: reversePull), 0)
        }
    }

    func testFreshMacIngestAndSinglePersonEditBenchmark() throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let fullScale = ProcessInfo.processInfo.environment["SINCE_BENCH_5000"] == "1"
        let companyCount = fullScale ? 1000 : 40
        let peopleCount = fullScale ? 5000 : 200
        let editCount = fullScale ? 200 : 20

        // Build server records: `companyCount` companies + `peopleCount` people.
        var companyRecords: [ItemRecord] = []
        companyRecords.reserveCapacity(companyCount)
        var companyIDs: [String] = []
        companyIDs.reserveCapacity(companyCount)
        for c in 0..<companyCount {
            let cid = UUID().uuidString
            companyIDs.append(cid)
            let dom = "scale\(c).example"
            var co = ItemRecord(kind: ItemSyncKind.company, id: cid, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
            co.setField("name", value: .string("Scale Co \(c)"), at: 1000, writer: "mac-a")
            co.setField("auto", value: .bool(false), at: 1000, writer: "mac-a")
            co.upsertChild(
                "domains",
                strategy: .byID,
                row: ItemChildRow(
                    id: dom,
                    fields: [
                        "domain": ItemField(value: .string(dom), stamp: .edited(updatedAt: 1000, writer: "mac-a")),
                        "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 1000, writer: "mac-a"))
                    ]
                )
            )
            companyRecords.append(co)
        }
        var personRecords: [ItemRecord] = []
        personRecords.reserveCapacity(peopleCount)
        for p in 0..<peopleCount {
            let domIdx = p % companyCount
            let email = p.isMultiple(of: 5) ? "free\(p)@gmail.com" : "user\(p)@scale\(domIdx).example"
            let pid = AppDatabase.personID(for: email).uuidString
            var person = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
            person.setField("email", value: .string(email), at: 1000, writer: "mac-a")
            person.setField("name", value: .string("User \(p)"), at: 1000, writer: "mac-a")
            if !p.isMultiple(of: 5) {
                person.setField("companyID", value: .string(companyIDs[domIdx]), at: 1000, writer: "mac-a")
            }
            person.setField("companyManual", value: .bool(false), at: 1000, writer: "mac-a")
            personRecords.append(person)
        }

        func measureIngest(peopleFirst: Bool) throws -> (ingestMs: Double, singleEditMs: Double) {
            let db = try AppDatabase(url: nil, syncClock: { now }, itemSyncEnabled: true)
            let store = ItemSyncStore(database: db, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try store.activateAccount()

            let t0 = ContinuousClock.now
            var coDur: Duration = .zero
            var peDur: Duration = .zero
            if peopleFirst {
                let pStart = ContinuousClock.now
                for rec in personRecords { _ = try store.applyRemote(rec) }
                peDur = ContinuousClock.now - pStart
                let cStart = ContinuousClock.now
                for rec in companyRecords { _ = try store.applyRemote(rec) }
                coDur = ContinuousClock.now - cStart
            } else {
                let cStart = ContinuousClock.now
                for rec in companyRecords { _ = try store.applyRemote(rec) }
                coDur = ContinuousClock.now - cStart
                let pStart = ContinuousClock.now
                for rec in personRecords { _ = try store.applyRemote(rec) }
                peDur = ContinuousClock.now - pStart
            }
            let ingestDur = ContinuousClock.now - t0
            let ingestMs = Double(ingestDur.components.seconds) * 1000.0 + Double(ingestDur.components.attoseconds) / 1e15
            let coMs = Double(coDur.components.seconds) * 1000.0 + Double(coDur.components.attoseconds) / 1e15
            let peMs = Double(peDur.components.seconds) * 1000.0 + Double(peDur.components.attoseconds) / 1e15

            // Verify every work-domain person is linked to their expected company.
            let linkedCount = try db.writer.read { rawDB in
                try Int.fetchOne(rawDB, sql: "SELECT count(*) FROM people WHERE companyID IS NOT NULL") ?? 0
            }
            XCTAssertEqual(linkedCount, peopleCount - (peopleCount + 4) / 5)

            // Measure single-person metadata edits on the populated DB.
            let editStart = ContinuousClock.now
            for i in 0..<editCount {
                var edited = personRecords[i % personRecords.count]
                let rev = Int64(2 + i / personRecords.count)
                edited.version = ItemSyncVersion(revision: rev, writer: "mac-a")
                edited.setField("role", value: .string("Role \(i)"), at: Int64(2000 + i), writer: "mac-a")
                _ = try store.applyRemote(edited)
            }
            let editDur = ContinuousClock.now - editStart
            let singleEditMs = (Double(editDur.components.seconds) * 1000.0 + Double(editDur.components.attoseconds) / 1e15) / Double(editCount)
            print(String(format: "  phase(peopleFirst=%@) companies=%.1fms people=%.1fms total=%.1fms edit=%.3fms", peopleFirst ? "true" : "false", coMs, peMs, ingestMs, singleEditMs))
            return (ingestMs, singleEditMs)
        }

        let coFirst = try measureIngest(peopleFirst: false)
        let pFirst = try measureIngest(peopleFirst: true)
        print(
            String(
                format: "FRESH_MAC_BENCH(%dp/%dc) companiesFirst=%.1fms peopleFirst=%.1fms avgSingleEdit=%.3fms",
                peopleCount, companyCount, coFirst.ingestMs, pFirst.ingestMs, (coFirst.singleEditMs + pFirst.singleEditMs) / 2.0
            )
        )
        XCTAssertGreaterThan(coFirst.ingestMs, 0)
        XCTAssertGreaterThan(pFirst.ingestMs, 0)
    }

    func testPreSyncPersonUploadsAfterMergeDomainRemovalAndCompanyDeletion() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // 1. Merge: person + auto company created BEFORE first sync enablement. Enable sync, create target, merge.
        //    Person moves locally into target AND must enter the upload queue so Mac B receives the person card.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let alice = try dbA.savePerson(email: "alice@presync-merge.example", PersonChanges(name: "Alice"), at: t0).person
            let autoID = try XCTUnwrap(alice.companyID)

            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let target = try dbA.createCompany(name: "Merged Target", at: t1)
            _ = try dbA.mergeCompanies(into: target.id, from: autoID, at: t1)
            XCTAssertEqual(try dbA.person(alice.id)?.companyID, target.id)
            XCTAssertTrue(
                try storeA.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.person, id: alice.id.uuidString)),
                "pre-sync person moved by merge must be queued for upload"
            )
            XCTAssertNil(
                try dbA.syncItemState(kind: ItemSyncKind.person, id: alice.id.uuidString)?.fieldStamps["companyID"],
                "pre-sync non-manual person must not stamp companyID as a manual edit"
            )

            try server.converge([storeA, storeB])
            let aliceOnB = try XCTUnwrap(dbB.person(alice.id), "Mac B must receive pre-sync person after merge")
            XCTAssertEqual(aliceOnB.companyID, target.id)
            XCTAssertFalse(aliceOnB.companyManual)
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 2. Domain removal: pre-sync person linked to a pre-sync company -> enable sync -> remove domain -> person queues & syncs.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let co = try dbA.createCompany(name: "Drop Co", domains: ["presync-drop.example"], at: t0)
            let bob = try dbA.savePerson(email: "bob@presync-drop.example", PersonChanges(name: "Bob"), at: t0).person
            XCTAssertEqual(bob.companyID, co.id)

            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            _ = try dbA.updateCompany(co.id, CompanyChanges(removeDomains: ["presync-drop.example"]), at: t1)
            XCTAssertNil(try dbA.person(bob.id)?.companyID)
            XCTAssertTrue(
                try storeA.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.person, id: bob.id.uuidString)),
                "pre-sync person unlinked by domain removal must be queued for upload"
            )

            try server.converge([storeA, storeB])
            let bobOnB = try XCTUnwrap(dbB.person(bob.id), "Mac B must receive pre-sync person after domain removal")
            XCTAssertNil(bobOnB.companyID)
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalPeople(dbA, now: t1), try canonicalPeople(dbB, now: t1))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 3. Company deletion: pre-sync person on Mac A linked to a company whose deletion arrives from Mac B -> person queues & syncs.
        do {
            let coID = UUID()
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            _ = try dbA.createCompany(name: "Deleted Co", domains: ["presync-del.example"], at: t0, id: coID)
            let cara = try dbA.savePerson(email: "cara@presync-del.example", PersonChanges(name: "Cara"), at: t0).person
            XCTAssertEqual(cara.companyID, coID)

            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeB.activateAccount()
            let server = MemoryItemServer()
            _ = try dbB.createCompany(name: "Deleted Co", domains: ["presync-del.example"], at: t0, id: coID)
            try server.push(from: storeB)

            // Enable sync on Mac A (Cara has never been sent to server), then Mac B deletes the empty company.
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try server.pull(into: storeA)
            try dbB.deleteCompany(coID)
            try server.push(from: storeB)
            try server.pull(into: storeA)

            XCTAssertNil(try dbA.company(coID))
            XCTAssertNil(try dbA.person(cara.id)?.companyID)
            XCTAssertTrue(
                try storeA.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.person, id: cara.id.uuidString)),
                "pre-sync person unlinked by company deletion must be queued for upload"
            )

            try server.converge([storeA, storeB])
            let caraOnB = try XCTUnwrap(dbB.person(cara.id), "Mac B must receive pre-sync person after company deletion")
            XCTAssertNil(caraOnB.companyID)
            XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbB))
            XCTAssertEqual(try canonicalPeople(dbA, now: t2), try canonicalPeople(dbB, now: t2))
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testRemovingAllDomainsUsesSingleClaimTableAndNeverResurrectsStaleSyncStateKey() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let co = try dbA.createCompany(name: "SingleSource Co", domains: ["singlesource.example"], at: t0)
        try server.converge([storeA, storeB])

        // Even if a leftover `sync_company_domains:<id>` key existed in `syncState`, removing the
        // company's last domain must rely solely on `syncCompanyDomainClaims` and upload 0 domains.
        try dbA.writer.write { rawDB in
            let staleData = try JSONEncoder().encode(["singlesource.example"])
            try rawDB.execute(
                sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)",
                arguments: ["sync_company_domains:\(co.id.uuidString)", staleData]
            )
        }

        _ = try dbA.updateCompany(co.id, CompanyChanges(removeDomains: ["singlesource.example"]), at: t1)
        let uploads = try storeA.preparePendingUploads()
        let coUpload = try XCTUnwrap(uploads.first { $0.kind == ItemSyncKind.company && $0.id == co.id.uuidString })
        XCTAssertTrue(
            (coUpload.content.children["domains"]?.rows ?? [:]).isEmpty,
            "removed domain must not be resurrected from stale sync_company_domains state key"
        )
        try storeA.confirmUpload(coUpload)
        _ = try storeB.applyRemote(coUpload)
        XCTAssertEqual(try dbA.company(co.id)?.domains, [])
        XCTAssertEqual(try dbB.company(co.id)?.domains, [])
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testFastCompanyImportNeverLinksVoiceInvalidSpeakersOrPersonalEmails() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")

        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeB.activateAccount()

        // Create a speaker without email (@voice.invalid), a personal mailbox, a remote non-person
        // calendar resource address, and a normal work person before any companies arrive.
        let speaker = try dbB.savePerson(email: "guest@voice.invalid", PersonChanges(name: "Speaker One"), at: t0).person
        let personal = try dbB.savePerson(email: "someone.fictional@gmail.com", PersonChanges(name: "Personal"), at: t0).person
        let resourceID = AppDatabase.personID(for: "room@resource.calendar.google.com")
        var remoteResource = ItemRecord(kind: ItemSyncKind.person, id: resourceID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        remoteResource.setField("email", value: .string("room@resource.calendar.google.com"), at: 900, writer: "mac-a")
        remoteResource.setField("name", value: .string("Room"), at: 900, writer: "mac-a")
        remoteResource.setField("companyManual", value: .bool(false), at: 900, writer: "mac-a")
        _ = try storeB.applyRemote(remoteResource)
        let worker = try dbB.savePerson(email: "dana@acme-fast.example", PersonChanges(name: "Dana"), at: t0).person
        XCTAssertNil(speaker.companyID)
        XCTAssertNil(personal.companyID)
        XCTAssertNil(try dbB.person(resourceID)?.companyID)

        // Deliver fresh uncontested manual companies (hitting the fast company import path) for
        // `voice.invalid`, `gmail.com`, `resource.calendar.google.com`, and `acme-fast.example`.
        func makeCompanyRecord(id: UUID, name: String, domain: String) -> ItemRecord {
            var co = ItemRecord(kind: ItemSyncKind.company, id: id.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-a"))
            co.setField("name", value: .string(name), at: 1000, writer: "mac-a")
            co.setField("auto", value: .bool(false), at: 1000, writer: "mac-a")
            co.upsertChild(
                "domains",
                strategy: .byID,
                row: ItemChildRow(
                    id: domain,
                    fields: [
                        "domain": ItemField(value: .string(domain), stamp: .edited(updatedAt: 1000, writer: "mac-a")),
                        "position": ItemField(value: .int(0), stamp: .edited(updatedAt: 1000, writer: "mac-a"))
                    ]
                )
            )
            return co
        }

        let voiceCoID = UUID()
        let gmailCoID = UUID()
        let calCoID = UUID()
        let acmeCoID = UUID()
        _ = try storeB.applyRemote(makeCompanyRecord(id: voiceCoID, name: "Voice Co", domain: "voice.invalid"))
        _ = try storeB.applyRemote(makeCompanyRecord(id: gmailCoID, name: "Mail Co", domain: "gmail.com"))
        _ = try storeB.applyRemote(makeCompanyRecord(id: calCoID, name: "Cal Co", domain: "resource.calendar.google.com"))
        _ = try storeB.applyRemote(makeCompanyRecord(id: acmeCoID, name: "Acme Fast", domain: "acme-fast.example"))

        XCTAssertNil(try dbB.person(speaker.id)?.companyID, "fast path must never link @voice.invalid speaker to a company")
        XCTAssertNil(try dbB.person(personal.id)?.companyID, "fast path must never link personal email to a company")
        XCTAssertNil(try dbB.person(resourceID)?.companyID, "fast path must never link non-person calendar resource to a company")
        XCTAssertEqual(try dbB.person(worker.id)?.companyID, acmeCoID, "real work email must link to Acme Fast")
    }

    func testFastPathsMatchFullReconcileBitForBit() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let clockFast = ClockBox(t0)
        let clockFull = ClockBox(t0)
        let dbFast = try AppDatabase(url: nil, syncClock: { clockFast.now }, itemSyncEnabled: false)
        let dbFull = try AppDatabase(url: nil, syncClock: { clockFull.now }, itemSyncEnabled: false)

        // Seed identical pre-sync local people (including an unlinked work person, a @voice.invalid
        // speaker, a personal mailbox, and a calendar resource) on both DBs BEFORE enabling item sync.
        let stamp0 = AppDatabase.timestamp(t0)
        let preLocalID = AppDatabase.personID(for: "pre@prelocal.example").uuidString
        let preRoomID = AppDatabase.personID(for: "room@resource.calendar.google.com").uuidString
        for db in [dbFast, dbFull] {
            try db.writer.write { rawDB in
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, ?, ?, NULL, 0, ?, ?)",
                    arguments: [preLocalID, "pre@prelocal.example", "Pre Local", stamp0, stamp0]
                )
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, ?, ?, NULL, 0, ?, ?)",
                    arguments: [preRoomID, "room@resource.calendar.google.com", "Room", stamp0, stamp0]
                )
            }
            _ = try db.savePerson(email: "voice-guest@voice.invalid", PersonChanges(name: "Guest"), at: t0)
            _ = try db.savePerson(email: "someone.fictional@gmail.com", PersonChanges(name: "Free"), at: t0)
        }

        let storeFast = ItemSyncStore(database: dbFast, writer: "mac-b", accountHash: "acct-1", enabled: true, skipFastPaths: false)
        let storeFull = ItemSyncStore(database: dbFull, writer: "mac-b", accountHash: "acct-1", enabled: true, skipFastPaths: true)
        try storeFast.activateAccount()
        try storeFull.activateAccount()

        // Also seed a foreign-account unlinked person on `prelocal.example` and a foreign-account
        // company on `foreign-only.example` to verify neither fast paths nor full reconcile touch them.
        let foreignPersonID = AppDatabase.personID(for: "foreign@prelocal.example").uuidString
        let foreignCompanyID = UUID().uuidString
        for db in [dbFast, dbFull] {
            try db.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, ?, ?, NULL, 0, ?, ?)",
                    arguments: [foreignPersonID, "foreign@prelocal.example", "Foreign Person", stamp0, stamp0]
                )
                try rawDB.execute(
                    sql: "INSERT INTO syncItems(kind, id, accountHash, serverRevision, serverWriter, dirty, dirtyAt, fieldStamps, updatedAt) VALUES ('person', ?, 'acct-foreign', 1, 'mac-f', 0, '', '{}', ?)",
                    arguments: [foreignPersonID, stamp0]
                )
                try rawDB.execute(
                    sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, 'Foreign Co', '', 0, ?, ?)",
                    arguments: [foreignCompanyID, stamp0, stamp0]
                )
                try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('foreign-only.example', ?)", arguments: [foreignCompanyID])
                try rawDB.execute(sql: "INSERT INTO syncCompanyDomainClaims(domain, companyID, position) VALUES ('foreign-only.example', ?, 0)", arguments: [foreignCompanyID])
                try rawDB.execute(
                    sql: "INSERT INTO syncItems(kind, id, accountHash, serverRevision, serverWriter, dirty, dirtyAt, fieldStamps, updatedAt) VALUES ('company', ?, 'acct-foreign', 1, 'mac-f', 0, '', '{}', ?)",
                    arguments: [foreignCompanyID, stamp0]
                )
            }
        }

        // Build a representative sequence exercising every fast path and fallback:
        // 1. Fresh uncontested manual companies (prelocal.example, alpha.example, voice.invalid)
        // 2. Fresh people arriving BEFORE and AFTER their company (including www., personal, voice.invalid)
        // 3. Pure metadata edit on an existing person
        // 4. Contested second company on alpha.example + deletion of winner
        func coRec(_ id: UUID, rev: Int64, name: String, domain: String, at micros: Int64) -> ItemRecord {
            var r = ItemRecord(kind: ItemSyncKind.company, id: id.uuidString, version: ItemSyncVersion(revision: rev, writer: "mac-a"))
            r.setField("name", value: .string(name), at: micros, writer: "mac-a")
            r.setField("auto", value: .bool(false), at: micros, writer: "mac-a")
            r.upsertChild(
                "domains",
                strategy: .byID,
                row: ItemChildRow(
                    id: domain,
                    fields: [
                        "domain": ItemField(value: .string(domain), stamp: .edited(updatedAt: micros, writer: "mac-a")),
                        "position": ItemField(value: .int(0), stamp: .edited(updatedAt: micros, writer: "mac-a"))
                    ]
                )
            )
            return r
        }
        func personRec(_ email: String, rev: Int64, name: String, role: String = "", companyID: UUID? = nil, at micros: Int64) -> ItemRecord {
            let pid = AppDatabase.personID(for: email).uuidString
            var r = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: rev, writer: "mac-a"))
            r.setField("email", value: .string(email), at: micros, writer: "mac-a")
            r.setField("name", value: .string(name), at: micros, writer: "mac-a")
            if !role.isEmpty { r.setField("role", value: .string(role), at: micros, writer: "mac-a") }
            if let companyID { r.setField("companyID", value: .string(companyID.uuidString), at: micros, writer: "mac-a") }
            r.setField("companyManual", value: .bool(false), at: micros, writer: "mac-a")
            return r
        }

        let sortedIDs = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let coPreLocal = UUID()
        let coVoice = UUID()
        let coCal = UUID()
        let coAlphaWin = sortedIDs[0]
        let coAlphaLose = sortedIDs[1]
        let coBeta = UUID()

        let stream: [ItemRecord] = [
            // Fresh people arriving BEFORE their company:
            personRec("early@beta.example", rev: 1, name: "Early Beta", companyID: coBeta, at: 1000),
            personRec("sky@www.beta.example", rev: 1, name: "Sky Beta", companyID: coBeta, at: 1000),
            personRec("remote-guest@voice.invalid", rev: 1, name: "Remote Guest", at: 1000),
            // Fresh uncontested manual companies (links early@beta, sky@www.beta, pre@prelocal; skips voice.invalid & calendar resource):
            coRec(coPreLocal, rev: 1, name: "PreLocal Co", domain: "prelocal.example", at: 1000),
            coRec(coVoice, rev: 1, name: "Voice Co", domain: "voice.invalid", at: 1000),
            coRec(coCal, rev: 1, name: "Cal Co", domain: "resource.calendar.google.com", at: 1000),
            coRec(coBeta, rev: 1, name: "Beta Co", domain: "beta.example", at: 1000),
            coRec(coAlphaWin, rev: 1, name: "Alpha Win", domain: "alpha.example", at: 1000),
            // Fresh person arriving AFTER company (including one matching a foreign company's domain):
            personRec("after@alpha.example", rev: 1, name: "After Alpha", companyID: coAlphaWin, at: 1000),
            personRec("active@foreign-only.example", rev: 1, name: "Active On Foreign Domain", at: 1000),
            // Pure metadata edit on existing person:
            personRec("after@alpha.example", rev: 2, name: "After Alpha", role: "Lead", companyID: coAlphaWin, at: 2000),
            // Contested second company on alpha.example + deletion of winner:
            coRec(coAlphaLose, rev: 1, name: "Alpha Lose", domain: "alpha.example", at: 2100),
            ItemRecord(
                kind: ItemSyncKind.company,
                id: coAlphaWin.uuidString,
                version: ItemSyncVersion(revision: 2, writer: "mac-a"),
                content: .empty,
                tombstone: ItemTombstone(deletedAt: 2200, writer: "mac-a")
            )
        ]

        clockFast.now = t1
        clockFull.now = t1
        for rec in stream {
            let resFast = try storeFast.applyRemote(rec)
            let resFull = try storeFull.applyRemote(rec)
            XCTAssertEqual(resFast, resFull, "fast vs full applyRemote differed on \(rec.kind)/\(rec.id)")
        }

        // Snapshot and compare EVERY relevant table bit-for-bit.
        func dumpState(_ db: AppDatabase) throws -> (companies: [String], domains: [String], people: [String], claims: [String], syncItems: [String]) {
            try db.writer.read { rawDB in
                let companies = try Row.fetchAll(rawDB, sql: "SELECT id, name, description, auto FROM companies ORDER BY id")
                    .map { "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)" }
                let domains = try Row.fetchAll(rawDB, sql: "SELECT domain, companyID FROM companyDomains ORDER BY domain, companyID")
                    .map { "\($0["domain"] as String)|\($0["companyID"] as String)" }
                let people = try Row.fetchAll(rawDB, sql: "SELECT id, email, name, role, companyID, companyManual FROM people ORDER BY id")
                    .map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["role"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)" }
                let claims = try Row.fetchAll(rawDB, sql: "SELECT domain, companyID, position FROM syncCompanyDomainClaims ORDER BY domain, companyID")
                    .map { "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)" }
                let syncItems = try Row.fetchAll(rawDB, sql: "SELECT kind, id, accountHash, serverRevision, pendingDelete, dirty, fieldStamps FROM syncItems ORDER BY kind, id")
                    .map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["accountHash"] as String)|\($0["serverRevision"] as Int64)|\($0["pendingDelete"] as Int)|\($0["dirty"] as Int)|\($0["fieldStamps"] as String)" }
                return (companies, domains, people, claims, syncItems)
            }
        }

        let fastDump = try dumpState(dbFast)
        let fullDump = try dumpState(dbFull)
        XCTAssertEqual(fastDump.companies, fullDump.companies)
        XCTAssertEqual(fastDump.domains, fullDump.domains)
        XCTAssertEqual(fastDump.people, fullDump.people)
        XCTAssertEqual(fastDump.claims, fullDump.claims)
        XCTAssertEqual(fastDump.syncItems, fullDump.syncItems)
        XCTAssertEqual(try storeFast.preparePendingUploads(), try storeFull.preparePendingUploads())

        // Sanity-check key expectations on both DBs.
        XCTAssertEqual(try dbFast.person(email: "pre@prelocal.example")?.companyID, coPreLocal)
        XCTAssertNil(try dbFast.person(email: "foreign@prelocal.example")?.companyID, "foreign-account person must not be linked by fast path or full reconcile")
        XCTAssertNil(try dbFast.person(email: "active@foreign-only.example")?.companyID, "active-account person must not link to a foreign-account company")
        XCTAssertNil(try dbFast.person(email: "voice-guest@voice.invalid")?.companyID)
        XCTAssertNil(try dbFast.person(email: "remote-guest@voice.invalid")?.companyID)
        XCTAssertNil(try dbFast.person(email: "room@resource.calendar.google.com")?.companyID)
        XCTAssertEqual(try dbFast.person(email: "after@alpha.example")?.companyID, coAlphaLose)
        XCTAssertEqual(try dbFast.person(email: "after@alpha.example")?.role, "Lead")
    }

    func testFirstEnablementAndReEnablementFullReconcileConvergesWithNewMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // 1. Accumulated sync-OFF database: stale automatic link after domain removal + raw `www.`
        //    auto company + preserved manual link. Enable sync and exchange with 1 and 2 new Macs
        //    in both delivery orders.
        for peerCount in [1, 2] {
            for reversePull in [false, true] {
                let dbOld = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
                let c1 = try dbOld.createCompany(name: "Old Named Co", domains: ["alpha.example"], at: t0)
                let p1 = try dbOld.savePerson(email: "p1@alpha.example", PersonChanges(name: "P1 Auto"), at: t0).person
                let pManual = try dbOld.savePerson(
                    email: "pmanual@alpha.example",
                    PersonChanges(name: "PManual", company: .id(c1.id)),
                    at: t0
                ).person
                // Remove alpha.example while sync is OFF (leaves p1 on c1 under sync-OFF rules),
                // then p2 creates a new auto company c2 on alpha.example.
                _ = try dbOld.updateCompany(c1.id, CompanyChanges(removeDomains: ["alpha.example"]), at: t0.addingTimeInterval(1))
                let p2 = try dbOld.savePerson(email: "p2@alpha.example", PersonChanges(name: "P2 Auto"), at: t0.addingTimeInterval(2)).person
                let c2ID = try XCTUnwrap(p2.companyID)
                XCTAssertNotEqual(c1.id, c2ID)
                XCTAssertEqual(try dbOld.person(p1.id)?.companyID, c1.id, "sync-OFF keeps p1 on c1 before enablement")

                // Also create a raw `www.` auto company while sync is OFF.
                let sky = try dbOld.savePerson(email: "sky@www.jade.example", PersonChanges(name: "Sky"), at: t0.addingTimeInterval(3)).person
                let wwwCoID = try XCTUnwrap(sky.companyID)
                XCTAssertEqual(try dbOld.company(wwwCoID)?.domains, ["www.jade.example"], "sync-OFF keeps raw www. domain")

                // Enable item sync for the first time: single-transaction full reconcile runs immediately.
                let storeOld = ItemSyncStore(database: dbOld, writer: "mac-old", accountHash: "acct-1", enabled: true)
                try storeOld.activateAccount()

                XCTAssertEqual(try dbOld.person(p1.id)?.companyID, c2ID, "first enablement must reconcile p1 onto c2")
                XCTAssertFalse(try XCTUnwrap(dbOld.person(p1.id)?.companyManual))
                XCTAssertEqual(try dbOld.person(pManual.id)?.companyID, c1.id, "manual link must stay untouched")
                XCTAssertTrue(try XCTUnwrap(dbOld.person(pManual.id)?.companyManual))
                XCTAssertEqual(try dbOld.company(wwwCoID)?.domains, ["jade.example"], "first enablement must normalize raw www. domain")

                let dirtyKeys = Set(try storeOld.dirtyItemKeys())
                XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.person, id: p1.id.uuidString)))
                XCTAssertTrue(dirtyKeys.contains(ItemSyncKey(kind: ItemSyncKind.company, id: wwwCoID.uuidString)))

                // Initial full upload of the old Mac's DB (changed + unchanged records), then sync
                // with 1 or 2 fresh Macs in requested delivery order.
                let server = MemoryItemServer()
                for co in try dbOld.companies() {
                    if let rec = try storeOld.prepareUpload(kind: ItemSyncKind.company, id: co.id.uuidString) {
                        server.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                        try storeOld.confirmUpload(rec)
                    }
                }
                for p in try dbOld.people(now: t1).map(\.person) {
                    if let rec = try storeOld.prepareUpload(kind: ItemSyncKind.person, id: p.id.uuidString) {
                        server.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                        try storeOld.confirmUpload(rec)
                    }
                }

                var peers: [(AppDatabase, ItemSyncStore)] = []
                for idx in 0..<peerCount {
                    let dbNew = try AppDatabase(url: nil, syncClock: { t1 }, itemSyncEnabled: true)
                    let storeNew = ItemSyncStore(database: dbNew, writer: "mac-new-\(idx)", accountHash: "acct-1", enabled: true)
                    try storeNew.activateAccount()
                    peers.append((dbNew, storeNew))
                }
                let allStores = [storeOld] + peers.map(\.1)
                try server.converge(allStores, reversePullOrder: reversePull)

                let refCompanies = try canonicalCompanies(dbOld)
                let refPeople = try canonicalPeople(dbOld, now: t1)
                for (idx, (peerDB, _)) in peers.enumerated() {
                    XCTAssertEqual(try canonicalCompanies(peerDB), refCompanies, "peers=\(peerCount) rev=\(reversePull) peer=\(idx): companies diverged")
                    XCTAssertEqual(try canonicalPeople(peerDB, now: t1), refPeople, "peers=\(peerCount) rev=\(reversePull) peer=\(idx): people diverged")
                    XCTAssertEqual(try peerDB.person(p1.id)?.companyID, c2ID)
                    XCTAssertEqual(try peerDB.person(pManual.id)?.companyID, c1.id)
                    XCTAssertEqual(try peerDB.company(wwwCoID)?.domains, ["jade.example"])
                }
                XCTAssertEqual(try server.converge(allStores, reversePullOrder: !reversePull), 0)
            }
        }

        // 2. Re-enablement after a disabled phase (and interrupted enablement without marker) repeats
        //    the one-time full reconcile cleanly on reopen.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("since-reenable-reconcile-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("mac.sqlite")

            let c1ID: UUID
            let c2ID: UUID
            let p1ID: UUID
            let wwwCoID: UUID
            do {
                let db1 = try AppDatabase(url: url, syncClock: { t0 }, itemSyncEnabled: true)
                let c1 = try db1.createCompany(name: "Toggle Old", domains: ["tog.example"], at: t0)
                c1ID = c1.id
                let p1 = try db1.savePerson(email: "tog1@tog.example", PersonChanges(name: "Tog1"), at: t0).person
                p1ID = p1.id
                let wwwCo = try db1.createCompany(name: "Toggle WWW", domains: ["togwww.example"], at: t0)
                wwwCoID = wwwCo.id
            }

            // Reopen with itemSyncEnabled: false (clears reconcile marker) and simulate old-rule writes
            // leaving a stale link and a raw `www.` domain.
            do {
                let dbOff = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
                _ = try dbOff.updateCompany(c1ID, CompanyChanges(removeDomains: ["tog.example"]), at: t1)
                let p2 = try dbOff.savePerson(email: "tog2@tog.example", PersonChanges(name: "Tog2"), at: t1).person
                c2ID = try XCTUnwrap(p2.companyID)
                try dbOff.writer.write { rawDB in
                    // Simulate legacy sync-OFF state: p1 left on c1, raw `www.togwww.example` in companyDomains.
                    try rawDB.execute(sql: "UPDATE people SET companyID = ? WHERE id = ?", arguments: [c1ID.uuidString, p1ID.uuidString])
                    try rawDB.execute(sql: "DELETE FROM companyDomains WHERE companyID = ?", arguments: [wwwCoID.uuidString])
                    try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: ["www.togwww.example", wwwCoID.uuidString])
                }
            }

            // Reopen with itemSyncEnabled: true -> full reconcile runs again in one transaction.
            do {
                let dbOn = try AppDatabase(url: url, syncClock: { t2 }, itemSyncEnabled: true)
                XCTAssertEqual(try dbOn.person(p1ID)?.companyID, c2ID, "re-enablement must reconcile stale automatic link")
                XCTAssertEqual(try dbOn.company(wwwCoID)?.domains, ["togwww.example"], "re-enablement must normalize raw www. domain")
                let hasMarker = try dbOn.writer.read { rawDB in
                    (try Bool.fetchOne(
                        rawDB,
                        sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)",
                        arguments: [AppDatabase.syncItemsCompaniesReconciledKey]
                    )) == true
                }
                XCTAssertTrue(hasMarker)
            }
        }
    }

    func testFullEnablementReconcileBenchmark5000People1000Companies() throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let fullScale = ProcessInfo.processInfo.environment["SINCE_BENCH_5000"] == "1"
        let companyCount = fullScale ? 1000 : 40
        let peopleCount = fullScale ? 5000 : 200

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-bench-5000-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("bench.sqlite")

        let stamp = AppDatabase.timestamp(now)
        var companyIDs: [String] = []
        companyIDs.reserveCapacity(companyCount)

        do {
            let db = try AppDatabase(url: dbURL, syncClock: { now }, itemSyncEnabled: false)
            try db.writer.write { rawDB in
                for c in 0..<companyCount {
                    let cid = UUID().uuidString
                    companyIDs.append(cid)
                    // Every 10th company has a raw `www.` domain to exercise domain normalization.
                    let dom = c.isMultiple(of: 10) ? "www.enableco\(c).example" : "enableco\(c).example"
                    try rawDB.execute(
                        sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, ?, '', 0, ?, ?)",
                        arguments: [cid, "EnableCo \(c)", stamp, stamp]
                    )
                    try rawDB.execute(
                        sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)",
                        arguments: [dom, cid]
                    )
                }
                for p in 0..<peopleCount {
                    let domIdx = p % companyCount
                    let email = p.isMultiple(of: 5) ? "free\(p)@gmail.com" : "emp\(p)@enableco\(domIdx).example"
                    let pid = AppDatabase.personID(for: email).uuidString
                    // Every 20th work person has a stale link to a wrong company to exercise relinking.
                    let staleCID: String?
                    if p.isMultiple(of: 5) {
                        staleCID = nil
                    } else if p.isMultiple(of: 20) {
                        staleCID = companyIDs[(domIdx + 1) % companyCount]
                    } else {
                        staleCID = companyIDs[domIdx]
                    }
                    try rawDB.execute(
                        sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, ?, ?, ?, 0, ?, ?)",
                        arguments: [pid, email, "Emp \(p)", staleCID, stamp, stamp]
                    )
                }
            }

            let tStart = ContinuousClock.now
            let store = ItemSyncStore(database: db, writer: "mac-bench", accountHash: "acct-bench", enabled: true)
            try store.activateAccount()
            let dur = ContinuousClock.now - tStart
            let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15

            // Verify all raw `www.` domains were normalized and stale links reconciled.
            let remainingWWW = try db.writer.read { rawDB in
                try Int.fetchOne(rawDB, sql: "SELECT count(*) FROM companyDomains WHERE domain LIKE 'www.%'") ?? 0
            }
            XCTAssertEqual(remainingWWW, 0)
            let wrongLinks = try db.writer.read { rawDB in
                try Int.fetchOne(rawDB, sql: """
                    SELECT count(*) FROM people p
                    JOIN companyDomains d ON d.companyID = p.companyID
                    WHERE p.companyManual = 0 AND substr(p.email, instr(p.email, '@') + 1) <> d.domain
                    """) ?? 0
            }
            XCTAssertEqual(wrongLinks, 0)
            print(String(format: "ENABLE_FULL_RECONCILE_BENCH(%dp/%dc) = %.1fms", peopleCount, companyCount, ms))
            XCTAssertGreaterThan(ms, 0)

            // Plant a raw `www.` canary under the apply guard so we prove normal same-account startup
            // does NOT re-run full reconciliation.
            try db.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('www.startup-canary.example', ?)", arguments: [companyIDs[0]])
            }
        }

        // Normal restart with the SAME active account must NOT repeat full reconcile.
        let tStartup = ContinuousClock.now
        let reopenedDB = try AppDatabase(url: dbURL, syncClock: { now.addingTimeInterval(60) }, itemSyncEnabled: true)
        let reopenedStore = ItemSyncStore(database: reopenedDB, writer: "mac-bench", accountHash: "acct-bench", enabled: true)
        try reopenedStore.activateAccount()
        let startupDur = ContinuousClock.now - tStartup
        let startupMs = Double(startupDur.components.seconds) * 1000.0 + Double(startupDur.components.attoseconds) / 1e15

        let canaryStillRaw = try reopenedDB.writer.read { rawDB in
            (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE domain = 'www.startup-canary.example')")) == true
        }
        XCTAssertTrue(canaryStillRaw, "normal startup with the same active account must NOT re-run full reconcile")
        print(String(format: "SAME_ACCOUNT_STARTUP_BENCH(%dp/%dc) = %.1fms", peopleCount, companyCount, startupMs))
    }

    func testFullReconcileNeverTouchesForeignAccountRecordsAcrossAccountSwitchAndReopen() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-cross-account-reconcile-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Exact repro:
        //    - Account X on Mac 1: employee + auto company `reed.example`, confirm upload, manually clear company -> empty auto company pruned (shadowed).
        //    - Account Y on Mac 2: named company `reed.example` + employee, remove domain, sync.
        //    - Mac 1 switches to Y and pulls records.
        //    - Mac 1 switches back to X, closes DB, opens with sync OFF, closes, opens with sync ON.
        //    - Mac 1 switches back to Y and syncs with Mac 2.
        //    Result: auto company X is NOT restored, Y's employee stays unlinked, and every Y row is bit-for-bit untouched.
        do {
            let mac1URL = dir.appendingPathComponent("mac1.sqlite")
            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()

            let autoXID: UUID
            let empXID: UUID
            let coYID: UUID
            let empYID: UUID

            // Mac 2 (Account Y) prepares named company + employee, removes domain, pushes to serverY.
            let db2Y = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let store2Y = ItemSyncStore(database: db2Y, writer: "mac-2", accountHash: "acct-y", enabled: true)
            try store2Y.activateAccount()
            let coY = try db2Y.createCompany(name: "Reed Named Y", domains: ["reed.example"], at: t0)
            coYID = coY.id
            let empY = try db2Y.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob Y"), at: t0).person
            empYID = empY.id
            _ = try db2Y.updateCompany(coY.id, CompanyChanges(removeDomains: ["reed.example"]), at: t1)
            XCTAssertNil(try db2Y.person(empY.id)?.companyID)
            try serverY.push(from: store2Y)

            func snapshotAccountY(_ db: AppDatabase) throws -> (people: [String], companies: [String], domains: [String], syncItems: [String]) {
                try db.writer.read { rawDB in
                    let people = try Row.fetchAll(rawDB, sql: """
                        SELECT p.id, p.email, p.name, p.companyID, p.companyManual, p.updatedAt
                        FROM people p JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                        WHERE s.accountHash = 'acct-y' ORDER BY p.id
                        """).map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["updatedAt"] as String)" }
                    let companies = try Row.fetchAll(rawDB, sql: """
                        SELECT c.id, c.name, c.description, c.auto, c.updatedAt
                        FROM companies c JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                        WHERE s.accountHash = 'acct-y' ORDER BY c.id
                        """).map { "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["updatedAt"] as String)" }
                    let domains = try Row.fetchAll(rawDB, sql: """
                        SELECT cd.domain, cd.companyID
                        FROM companyDomains cd JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                        WHERE s.accountHash = 'acct-y' ORDER BY cd.domain, cd.companyID
                        """).map { "\($0["domain"] as String)|\($0["companyID"] as String)" }
                    let syncItems = try Row.fetchAll(rawDB, sql: """
                        SELECT kind, id, serverRevision, serverWriter, dirty, pendingDelete, fieldStamps, COALESCE(acceptedSnapshot, '') AS snap
                        FROM syncItems WHERE accountHash = 'acct-y' ORDER BY kind, id
                        """).map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["serverRevision"] as Int64)|\($0["serverWriter"] as String)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)|\($0["snap"] as String)" }
                    return (people, companies, domains, syncItems)
                }
            }

            let yBefore: (people: [String], companies: [String], domains: [String], syncItems: [String])
            do {
                let db1 = try AppDatabase(url: mac1URL, syncClock: { t0 }, itemSyncEnabled: true)
                let store1X = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-x", enabled: true)
                try store1X.activateAccount()

                let empX = try db1.savePerson(email: "alice@reed.example", PersonChanges(name: "Alice X"), at: t0).person
                empXID = empX.id
                autoXID = try XCTUnwrap(empX.companyID)
                try serverX.push(from: store1X)

                // Manually clear Alice's company -> empty autoX is removed (remains shadowed for X).
                _ = try db1.updatePerson(empX.id, PersonChanges(company: PersonCompanyChange.none), at: t1)
                XCTAssertNil(try db1.company(autoXID))
                try serverX.push(from: store1X)

                // Switch Mac 1 to Account Y and pull Y's records.
                let store1Y = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-y", enabled: true)
                try store1Y.activateAccount()
                try serverY.pull(into: store1Y)
                XCTAssertNotNil(try db1.company(coYID))
                XCTAssertNil(try db1.person(empYID)?.companyID)
                XCTAssertNil(try db1.company(autoXID))
                yBefore = try snapshotAccountY(db1)

                // Switch back to Account X before closing the database.
                try store1X.activateAccount()
            }

            // Close and reopen Mac 1 with sync OFF, then close and reopen with sync ON.
            do {
                _ = try AppDatabase(url: mac1URL, syncClock: { t2 }, itemSyncEnabled: false)
            }
            do {
                let db1On = try AppDatabase(url: mac1URL, syncClock: { t3 }, itemSyncEnabled: true)
                XCTAssertNil(try db1On.company(autoXID), "account X full reconcile must NOT resurrect auto company X for account Y's employee")
                XCTAssertNil(try db1On.person(empYID)?.companyID, "account X full reconcile must NOT modify account Y's employee")
                XCTAssertNil(try db1On.person(empXID)?.companyID)

                let yAfter = try snapshotAccountY(db1On)
                XCTAssertEqual(yAfter.people, yBefore.people)
                XCTAssertEqual(yAfter.companies, yBefore.companies)
                XCTAssertEqual(yAfter.domains, yBefore.domains)
                XCTAssertEqual(yAfter.syncItems, yBefore.syncItems)

                // Switch back to Account Y and exchange with Mac 2.
                let store1YAfter = ItemSyncStore(database: db1On, writer: "mac-1", accountHash: "acct-y", enabled: true)
                try store1YAfter.activateAccount()
                try serverY.converge([store1YAfter, store2Y])
                XCTAssertNil(try db1On.company(autoXID))
                XCTAssertNil(try db1On.person(empYID)?.companyID)
                XCTAssertNil(try db2Y.person(empYID)?.companyID)
                XCTAssertEqual(try db1On.company(coYID)?.domains, [])
                XCTAssertEqual(try db2Y.company(coYID)?.domains, [])
                XCTAssertEqual(try serverY.converge([store1YAfter, store2Y]), 0)
            }
        }

        // 2. When `activeAccount` is not yet known at enablement time, full reconcile reconciles
        //    only unbound records (never touches account-bound records blindly), and completes
        //    the active account's reconcile once `activateAccount()` identifies it.
        do {
            let unknownURL = dir.appendingPathComponent("unknown-account.sqlite")
            let coXID: UUID
            let pXID: UUID
            let pYID: UUID
            let preCoID: UUID
            let prePersonID: UUID
            do {
                let db = try AppDatabase(url: unknownURL, syncClock: { t0 }, itemSyncEnabled: true)
                let storeX = ItemSyncStore(database: db, writer: "mac-1", accountHash: "acct-x", enabled: true)
                try storeX.activateAccount()
                let coX = try db.createCompany(name: "Bound X", domains: ["boundx.example"], at: t0)
                coXID = coX.id
                pXID = try db.savePerson(email: "x@boundx.example", PersonChanges(name: "X"), at: t0).person.id

                let storeY = ItemSyncStore(database: db, writer: "mac-1", accountHash: "acct-y", enabled: true)
                try storeY.activateAccount()
                _ = try db.createCompany(name: "Bound Y", domains: ["boundy.example"], at: t0)
                pYID = try db.savePerson(email: "y@boundy.example", PersonChanges(name: "Y"), at: t0).person.id

                // Create an unbound pre-sync company + person with a stale link, plus simulate a raw
                // `www.` domain on both X and Y, and clear `sync_items_account` + reconcile marker.
                preCoID = UUID()
                prePersonID = AppDatabase.personID(for: "pre@unbound.example")
                let stamp = AppDatabase.timestamp(t0)
                try db.writer.write { rawDB in
                    try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                    defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                    try rawDB.execute(sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, 'Unbound Co', '', 0, ?, ?)", arguments: [preCoID.uuidString, stamp, stamp])
                    try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('www.unbound.example', ?)", arguments: [preCoID.uuidString])
                    try rawDB.execute(sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, 'pre@unbound.example', 'Pre', NULL, 0, ?, ?)", arguments: [prePersonID.uuidString, stamp, stamp])
                    // Corrupt X and Y links to detect whether unknown-account reconcile touches them.
                    try rawDB.execute(sql: "UPDATE people SET companyID = NULL WHERE id IN (?, ?)", arguments: [pXID.uuidString, pYID.uuidString])
                    try rawDB.execute(sql: "DELETE FROM syncState WHERE key IN (?, ?)", arguments: [AppDatabase.syncItemsAccountKey, AppDatabase.syncItemsCompaniesReconciledKey])
                }
            }

            // Reopen with unknown activeAccount: unbound records ARE reconciled, X and Y are untouched.
            let db2 = try AppDatabase(url: unknownURL, syncClock: { t1 }, itemSyncEnabled: true)
            XCTAssertEqual(try db2.company(preCoID)?.domains, ["unbound.example"], "unbound company must be normalized")
            XCTAssertEqual(try db2.person(prePersonID)?.companyID, preCoID, "unbound person must be reconciled")
            XCTAssertNil(try db2.person(pXID)?.companyID, "account-X record must NOT be touched while active account is unknown")
            XCTAssertNil(try db2.person(pYID)?.companyID, "account-Y record must NOT be touched while active account is unknown")

            // Once Account X activates, X's reconcile completes while Y stays untouched.
            let storeX2 = ItemSyncStore(database: db2, writer: "mac-1", accountHash: "acct-x", enabled: true)
            try storeX2.activateAccount()
            XCTAssertEqual(try db2.person(pXID)?.companyID, coXID, "account-X record reconciles once X activates")
            XCTAssertNil(try db2.person(pYID)?.companyID, "account-Y record must remain untouched when X activates")
        }
    }

    func testDisabledItemSyncStoreClearsReconcileMarkerOnDiskAcrossAppRestart() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-disable-marker-disk-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. On a DB where sync was enabled, constructing `ItemSyncStore(enabled: false)` clears
        //    the reconcile marker ON DISK so closing and reopening with `enabled: true` still runs reconcile.
        let enabledURL = dir.appendingPathComponent("enabled.sqlite")
        let coID: UUID
        let personID: UUID
        do {
            let db1 = try AppDatabase(url: enabledURL, syncClock: { t0 }, itemSyncEnabled: true)
            let co = try db1.createCompany(name: "Disk Marker Co", domains: ["diskmark.example"], at: t0)
            coID = co.id
            personID = try db1.savePerson(email: "dm@diskmark.example", PersonChanges(name: "DM"), at: t0).person.id
            let hasMarkerBefore = try db1.writer.read { rawDB in
                (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)", arguments: [AppDatabase.syncItemsCompaniesReconciledKey])) == true
            }
            XCTAssertTrue(hasMarkerBefore)

            // Disable via ItemSyncStore(enabled: false) without reopening AppDatabase(itemSyncEnabled: false).
            _ = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-1", enabled: false)
            let hasMarkerAfter = try db1.writer.read { rawDB in
                (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)", arguments: [AppDatabase.syncItemsCompaniesReconciledKey])) == true
            }
            XCTAssertFalse(hasMarkerAfter, "ItemSyncStore(enabled: false) must clear reconcile marker on disk")

            // Simulate an old-rule state (stale link + raw www. domain) before closing the app.
            try db1.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(sql: "UPDATE people SET companyID = NULL WHERE id = ?", arguments: [personID.uuidString])
                try rawDB.execute(sql: "DELETE FROM companyDomains WHERE companyID = ?", arguments: [coID.uuidString])
                try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('www.diskmark.example', ?)", arguments: [coID.uuidString])
            }
        }

        // Reopen after app restart with itemSyncEnabled: true -> marker was cleared on disk, so reconcile runs!
        do {
            let db2 = try AppDatabase(url: enabledURL, syncClock: { t1 }, itemSyncEnabled: true)
            XCTAssertEqual(try db2.company(coID)?.domains, ["diskmark.example"], "restart after ItemSyncStore(enabled: false) must normalize www. domain")
            XCTAssertEqual(try db2.person(personID)?.companyID, coID, "restart after ItemSyncStore(enabled: false) must reconcile stale link")
        }

        // 2. On a DB where sync has NEVER been enabled, `ItemSyncStore(enabled: false)` writes ZERO rows.
        let neverURL = dir.appendingPathComponent("never-enabled.sqlite")
        let dbNever = try AppDatabase(url: neverURL, syncClock: { t0 }, itemSyncEnabled: false)
        _ = ItemSyncStore(database: dbNever, writer: "mac-1", accountHash: "acct-1", enabled: false)
        XCTAssertFalse(dbNever.isItemSyncTrackingEnabled)
        XCTAssertTrue(try syncItemsTriggerNames(in: dbNever).isEmpty)
        XCTAssertEqual(try syncItemsRowCount(in: dbNever), 0)
        let syncStateCount = try dbNever.writer.read { rawDB in
            try Int.fetchOne(rawDB, sql: "SELECT count(*) FROM syncState") ?? 0
        }
        XCTAssertEqual(syncStateCount, 0, "never-enabled DB must still have zero syncState rows")
    }

    func testForeignOccupiedCompanyDomainReleaseDeleteMergeAndTransferConverge() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-foreign-domain-release-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func snapshotAccountX(_ db: AppDatabase) throws -> ([String], [String], [String], [String]) {
            try db.writer.read { rawDB in
                let people = try Row.fetchAll(rawDB, sql: """
                    SELECT p.id, p.email, p.name, p.companyID, p.companyManual, p.updatedAt
                    FROM people p JOIN syncItems s ON s.kind = 'person' AND s.id = p.id
                    WHERE s.accountHash = 'acct-x' ORDER BY p.id
                    """).map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["updatedAt"] as String)" }
                let companies = try Row.fetchAll(rawDB, sql: """
                    SELECT c.id, c.name, c.description, c.auto, c.updatedAt
                    FROM companies c JOIN syncItems s ON s.kind = 'company' AND s.id = c.id
                    WHERE s.accountHash = 'acct-x' ORDER BY c.id
                    """).map { "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["updatedAt"] as String)" }
                let domains = try Row.fetchAll(rawDB, sql: """
                    SELECT cd.domain, cd.companyID
                    FROM companyDomains cd JOIN syncItems s ON s.kind = 'company' AND s.id = cd.companyID
                    WHERE s.accountHash = 'acct-x' ORDER BY cd.domain, cd.companyID
                    """).map { "\($0["domain"] as String)|\($0["companyID"] as String)" }
                let syncItems = try Row.fetchAll(rawDB, sql: """
                    SELECT kind, id, serverRevision, serverWriter, dirty, pendingDelete, fieldStamps, COALESCE(acceptedSnapshot, '') AS snap
                    FROM syncItems WHERE accountHash = 'acct-x' ORDER BY kind, id
                    """).map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["serverRevision"] as Int64)|\($0["serverWriter"] as String)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)|\($0["snap"] as String)" }
                return (people, companies, domains, syncItems)
            }
        }

        // Test BOTH delivery orders and restart for:
        // (1) Domain removal on Mac B while Account X holds `companyDomains('reed.example')` on Mac A.
        // (2) Domain transfer to a smaller-ID Y company on Mac B -> Mac A.
        // (3) Merge into a target Y company on Mac B -> Mac A.
        // (4) Deletion of Y company on Mac B -> Mac A.
        for reverseOrder in [false, true] {
            let macAURL = dir.appendingPathComponent("macA-\(reverseOrder ? "rev" : "fwd").sqlite")
            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()

            // Setup Account X on Mac A holding `companyDomains.domain = 'reed.example'`.
            let dbA = try AppDatabase(url: macAURL, syncClock: { t0 }, itemSyncEnabled: true)
            let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAX.activateAccount()
            let coX = try dbA.createCompany(name: "Reed X", domains: ["reed.example"], at: t0)
            try serverX.push(from: storeAX)
            let xBefore = try snapshotAccountX(dbA)

            // Setup Account Y on Mac B: named company + employee with `reed.example`.
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeBY = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-y", enabled: true)
            try storeBY.activateAccount()
            let coYID = UUID(uuidString: "00000000-0000-0000-0000-000000000030")!
            let coY = try dbB.createCompany(name: "Reed Y", domains: ["reed.example"], at: t0, id: coYID)
            let empY = try dbB.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob Y"), at: t0).person
            XCTAssertEqual(empY.companyID, coY.id)

            // Mac A switches to Account Y and converges with Mac B.
            let storeAY = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY.activateAccount()
            try serverY.converge([storeAY, storeBY], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbA.person(empY.id)?.companyID, coY.id, "order=\(reverseOrder): empY must link to coY on Mac A")
            XCTAssertEqual(try dbB.person(empY.id)?.companyID, coY.id, "order=\(reverseOrder): empY must link to coY on Mac B")

            // 1. Exact repro: remove `reed.example` on Mac B, exchange, restart Mac A.
            _ = try dbB.updateCompany(coY.id, CompanyChanges(removeDomains: ["reed.example"]), at: t1)
            XCTAssertNil(try dbB.person(empY.id)?.companyID)
            try serverY.converge([storeAY, storeBY], reversePullOrder: reverseOrder)

            let dbA1 = try AppDatabase(url: macAURL, syncClock: { t1 }, itemSyncEnabled: true)
            let storeAY1 = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY1.activateAccount()
            XCTAssertNil(try dbA1.person(empY.id)?.companyID, "order=\(reverseOrder): empY must unlink on Mac A after coY drops reed.example")
            XCTAssertNil(try dbB.person(empY.id)?.companyID)
            XCTAssertEqual(try serverY.converge([storeAY1, storeBY], reversePullOrder: reverseOrder), 0)

            // 2. Domain transfer under foreign-occupied `companyDomains`:
            //    re-add `reed.example` to `coY` (id ...30), then introduce smaller-ID `coYSmall` (id ...10)
            //    also claiming `reed.example` on a 3rd Mac C -> empY must transfer from coY to coYSmall on Mac A!
            _ = try dbB.updateCompany(coY.id, CompanyChanges(addDomains: ["reed.example"]), at: t2)
            try serverY.converge([storeAY1, storeBY], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbA1.person(empY.id)?.companyID, coY.id)

            let dbC = try AppDatabase(url: nil, syncClock: { t2 }, itemSyncEnabled: true)
            let storeCY = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-y", enabled: true)
            try storeCY.activateAccount()
            let coYSmallID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
            _ = try dbC.createCompany(name: "Reed Y Small", domains: ["reed.example"], at: t2, id: coYSmallID)
            try serverY.converge([storeAY1, storeBY, storeCY], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbA1.person(empY.id)?.companyID, coYSmallID, "order=\(reverseOrder): empY must transfer to smaller-ID coYSmall on Mac A")
            XCTAssertEqual(try dbB.person(empY.id)?.companyID, coYSmallID)
            XCTAssertEqual(try dbC.person(empY.id)?.companyID, coYSmallID)

            // 3. Merge `coYSmall` into `coYMid` (id ...20, still < coY ...30) on Mac B -> Mac A must move empY to coYMid!
            let coYMidID = UUID(uuidString: "00000000-0000-0000-0000-000000000020")!
            _ = try dbB.createCompany(name: "Reed Y Mid", at: t2.addingTimeInterval(1), id: coYMidID)
            _ = try dbB.mergeCompanies(into: coYMidID, from: coYSmallID, at: t2.addingTimeInterval(2))
            try serverY.converge([storeAY1, storeBY, storeCY], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbA1.person(empY.id)?.companyID, coYMidID, "order=\(reverseOrder): empY must follow merge to coYMid on Mac A")
            XCTAssertEqual(try dbB.person(empY.id)?.companyID, coYMidID)
            XCTAssertEqual(try dbC.person(empY.id)?.companyID, coYMidID)

            // 4. Delete `coYMid` (after clearing its domain or deleting an empty competitor) and remove `coY`'s domain:
            //    first move empY via domain drop on coYMid -> empY falls back to coY! Then delete empty coYMid.
            _ = try dbB.updateCompany(coYMidID, CompanyChanges(removeDomains: ["reed.example"]), at: t3)
            try dbB.deleteCompany(coYMidID)
            try serverY.converge([storeAY1, storeBY, storeCY], reversePullOrder: reverseOrder)

            let dbA2 = try AppDatabase(url: macAURL, syncClock: { t3 }, itemSyncEnabled: true)
            let storeAY2 = ItemSyncStore(database: dbA2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY2.activateAccount()
            XCTAssertEqual(try dbA2.person(empY.id)?.companyID, coY.id, "order=\(reverseOrder): empY must fall back to coY on Mac A")
            XCTAssertEqual(try dbB.person(empY.id)?.companyID, coY.id)
            XCTAssertNil(try dbA2.company(coYMidID))
            XCTAssertEqual(try serverY.converge([storeAY2, storeBY, storeCY], reversePullOrder: reverseOrder), 0)

            // Verify Account X rows remained bit-for-bit untouched across every step and restart.
            let xAfter = try snapshotAccountX(dbA2)
            XCTAssertEqual(xAfter.0, xBefore.0)
            XCTAssertEqual(xAfter.1, xBefore.1)
            XCTAssertEqual(xAfter.2, xBefore.2)
            XCTAssertEqual(xAfter.3, xBefore.3)
            XCTAssertEqual(try dbA2.company(coX.id)?.domains, ["reed.example"])
        }
    }

    func testAccountKeyedReconcileMarkerInvalidatesOnSignOutAndSwitchAndSkipsSameAccountStartup() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let t3 = calendarDate("2026-11-18T14:15:00Z")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("since-account-marker-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func storedMarker(_ db: AppDatabase) throws -> String? {
            try db.writer.read { rawDB in
                let data = try Data.fetchOne(
                    rawDB,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [AppDatabase.syncItemsCompaniesReconciledKey]
                )
                return data.flatMap { String(data: $0, encoding: .utf8) }
            }
        }

        // 1. Sign-out (`setActiveItemSyncAccount(nil)`) invalidates the marker; a person created
        //    while signed out links upon re-activating X and converges with Mac B in both delivery
        //    orders and across restart.
        for reverseOrder in [false, true] {
            let macAURL = dir.appendingPathComponent("signout-\(reverseOrder ? "rev" : "fwd").sqlite")
            let serverX = MemoryItemServer()

            let dbA = try AppDatabase(url: macAURL, syncClock: { t0 }, itemSyncEnabled: true)
            let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAX.activateAccount()
            XCTAssertEqual(try storedMarker(dbA), "acct:acct-x")

            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeBX = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-x", enabled: true)
            try storeBX.activateAccount()

            let coX = try dbA.createCompany(name: "Reed X", domains: ["reed.example"], at: t0)
            try serverX.converge([storeAX, storeBX], reversePullOrder: reverseOrder)

            // Sign out on Mac A: marker must be invalidated immediately.
            try dbA.setActiveItemSyncAccount(nil)
            XCTAssertNil(try storedMarker(dbA), "sign-out must invalidate reconcile marker")

            // Create unbound person while signed out: under Rules 1 & 2, new contact links immediately
            // to last active account's company `coX`, and an unlinked person created before re-sign-in
            // is reconciled once X activates again.
            let bob = try dbA.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob SignedOut"), at: t1).person
            XCTAssertEqual(bob.companyID, coX.id, "signed-out new contact must immediately link to last active account's company")

            // Plant an unlinked unbound person (simulating e.g. pre-existing unlinked row while signed out)
            // so we also prove sign-out marker invalidation forces full reconcile on return to X.
            let carolID = AppDatabase.personID(for: "carol@reed.example")
            try dbA.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, companyID, companyManual, createdAt, updatedAt) VALUES (?, 'carol@reed.example', 'Carol SignedOut', NULL, 0, ?, ?)",
                    arguments: [carolID.uuidString, AppDatabase.timestamp(t1), AppDatabase.timestamp(t1)]
                )
            }

            // Restart Mac A before re-activating X (verifies signed-out restart preserves bob's link
            // without touching account-X cards, and marker invalidation persists across restart).
            let dbAReopen = try AppDatabase(url: macAURL, syncClock: { t2 }, itemSyncEnabled: true)
            XCTAssertEqual(try dbAReopen.person(bob.id)?.companyID, coX.id, "signed-out restart must preserve bob's valid link to coX")
            XCTAssertNil(try dbAReopen.person(carolID)?.companyID, "signed-out background reconcile must not link unlinked carol into account X yet")

            let storeAX2 = ItemSyncStore(database: dbAReopen, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAX2.activateAccount()
            XCTAssertEqual(try storedMarker(dbAReopen), "acct:acct-x")
            XCTAssertEqual(try dbAReopen.person(bob.id)?.companyID, coX.id, "order=\(reverseOrder): re-activating X must keep bob linked")
            XCTAssertEqual(try dbAReopen.person(carolID)?.companyID, coX.id, "order=\(reverseOrder): re-activating X must reconcile unlinked carol")

            try serverX.converge([storeAX2, storeBX], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbAReopen.person(bob.id)?.companyID, coX.id)
            XCTAssertEqual(try dbB.person(bob.id)?.companyID, coX.id)
            XCTAssertEqual(try dbAReopen.person(carolID)?.companyID, coX.id)
            XCTAssertEqual(try dbB.person(carolID)?.companyID, coX.id)
            XCTAssertEqual(try serverX.converge([storeAX2, storeBX], reversePullOrder: reverseOrder), 0)
        }

        // 2. Switching to Y right after enablement and returning to X (`X -> Y -> X`) invalidates
        //    the marker and reconciles X in one transaction, while normal startup with the SAME
        //    account skips full reconciliation.
        for reverseOrder in [false, true] {
            let macAURL = dir.appendingPathComponent("switch-\(reverseOrder ? "rev" : "fwd").sqlite")
            let serverX = MemoryItemServer()

            let coXID: UUID
            let bobID: UUID
            do {
                let dbA = try AppDatabase(url: macAURL, syncClock: { t0 }, itemSyncEnabled: true)
                let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
                try storeAX.activateAccount()
                let coX = try dbA.createCompany(name: "Switch X", domains: ["switchx.example"], at: t0)
                coXID = coX.id
                try serverX.push(from: storeAX)

                // Disable sync, create unbound person while disabled (and simulate unlinked state).
                _ = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: false)
                XCTAssertNil(try storedMarker(dbA))
                let bob = try dbA.savePerson(email: "bob@switchx.example", PersonChanges(name: "Bob"), at: t1).person
                bobID = bob.id
                try dbA.writer.write { rawDB in
                    try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                    defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                    try rawDB.execute(sql: "UPDATE people SET companyID = NULL WHERE id = ?", arguments: [bobID.uuidString])
                    try rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsAccountKey])
                }
            }

            // Reopen with sync ON (no active account yet), immediately activate Y, then activate X.
            let dbA1 = try AppDatabase(url: macAURL, syncClock: { t2 }, itemSyncEnabled: true)
            let storeAY = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY.activateAccount()
            XCTAssertEqual(try storedMarker(dbA1), "acct:acct-y")
            XCTAssertNil(try dbA1.person(bobID)?.companyID, "activating Y must not link bob into account X's company")

            // Now switch back to X -> marker `"acct:acct-y" != "acct:acct-x"`, so full reconcile runs for X!
            let storeAXBack = ItemSyncStore(database: dbA1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAXBack.activateAccount()
            XCTAssertEqual(try storedMarker(dbA1), "acct:acct-x")
            XCTAssertEqual(try dbA1.person(bobID)?.companyID, coXID, "order=\(reverseOrder): returning to X after Y must reconcile bob into coX")

            let dbB = try AppDatabase(url: nil, syncClock: { t2 }, itemSyncEnabled: true)
            let storeBX = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-x", enabled: true)
            try storeBX.activateAccount()
            try serverX.converge([storeAXBack, storeBX], reversePullOrder: reverseOrder)
            XCTAssertEqual(try dbA1.person(bobID)?.companyID, coXID)
            XCTAssertEqual(try dbB.person(bobID)?.companyID, coXID)

            // Plant a raw `www.` canary to verify normal startup with the SAME account does NOT re-run reconcile.
            try dbA1.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('www.same-acct-canary.example', ?)", arguments: [coXID.uuidString])
            }

            let dbASame = try AppDatabase(url: macAURL, syncClock: { t3 }, itemSyncEnabled: true)
            let storeAXSame = ItemSyncStore(database: dbASame, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try storeAXSame.activateAccount()
            let canaryUntouched = try dbASame.writer.read { rawDB in
                (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE domain = 'www.same-acct-canary.example')")) == true
            }
            XCTAssertTrue(canaryUntouched, "normal startup with same active account must NOT re-run full reconcile")

            // Switching X -> Y -> X MUST invalidate the marker and reconcile on return to X.
            let storeAY2 = ItemSyncStore(database: dbASame, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try storeAY2.activateAccount()
            XCTAssertEqual(try storedMarker(dbASame), "acct:acct-y")
            try storeAXSame.activateAccount()
            XCTAssertEqual(try storedMarker(dbASame), "acct:acct-x")
            let canaryNormalized = try dbASame.writer.read { rawDB in
                (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE domain = 'same-acct-canary.example')")) == true
            }
            XCTAssertTrue(canaryNormalized, "X -> Y -> X must invalidate marker and run full reconcile on return to X")
        }

        // 3. `activateItemSyncAccountAndReconcile` must verify `sync_items_account` and marker
        //    against disk rather than trusting an in-memory cache (e.g. another handle switched disk state).
        do {
            let sharedURL = dir.appendingPathComponent("disk-verify.sqlite")
            let dbHandle1 = try AppDatabase(url: sharedURL, syncClock: { t0 }, itemSyncEnabled: true)
            let store1X = ItemSyncStore(database: dbHandle1, writer: "mac-a", accountHash: "acct-x", enabled: true)
            try store1X.activateAccount()
            let coX = try dbHandle1.createCompany(name: "Disk Verify X", domains: ["diskverify.example"], at: t0)

            // Second handle on the same SQLite file switches disk account to Y and writes a raw canary.
            let dbHandle2 = try AppDatabase(url: sharedURL, syncClock: { t1 }, itemSyncEnabled: true)
            let store2Y = ItemSyncStore(database: dbHandle2, writer: "mac-a", accountHash: "acct-y", enabled: true)
            try store2Y.activateAccount()
            try dbHandle2.writer.write { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES ('www.disk-handle-canary.example', ?)", arguments: [coX.id.uuidString])
            }

            // Calling `activateAccount()` on `store1X` (whose `dbHandle1` still has `"acct-x"` cached in memory!)
            // MUST check disk, see `"acct-y"`, re-activate `"acct-x"`, and run full reconcile.
            try store1X.activateAccount()
            XCTAssertEqual(try storedMarker(dbHandle1), "acct:acct-x")
            let normalized = try dbHandle1.writer.read { rawDB in
                (try Bool.fetchOne(rawDB, sql: "SELECT EXISTS(SELECT 1 FROM companyDomains WHERE domain = 'disk-handle-canary.example')")) == true
            }
            XCTAssertTrue(normalized, "activateAccount() must verify account/marker on disk even when memory cache matches")
        }
    }

    func testUserActionAccountStateMatrixMatchesMainAndConverges() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        enum AccountMode: String, CaseIterable {
            case signedInX
            case signedOut
            case signedInY
        }
        enum UserAction: String, CaseIterable {
            case mergeCompanies
            case deleteCompany
            case removeDomain
            case saveNewPerson
            case deleteLastAutoPerson
        }

        func assertNoDanglingCompanyIDs(_ db: AppDatabase, context: String) throws {
            let liveCompanyIDs = Set((try db.companies()).map(\.id))
            for person in try db.people(now: t0).map(\.person) {
                if let cid = person.companyID {
                    XCTAssertTrue(liveCompanyIDs.contains(cid), "\(context): dangling companyID \(cid) on \(person.email)")
                }
            }
        }

        func assertNoDanglingCompanyReferencesOnServer(_ server: MemoryItemServer, context: String) {
            for (key, rec) in server.records where key.kind == ItemSyncKind.person && !rec.isDeleted {
                if let field = rec.content.fields["companyID"],
                   case .string(let cidStr) = field.value, !cidStr.isEmpty {
                    XCTAssertNotNil(
                        server.records[ItemSyncKey(kind: ItemSyncKind.company, id: cidStr)],
                        "\(context): person \(key.id) uploaded referencing company \(cidStr) absent from account"
                    )
                }
            }
        }

        for action in UserAction.allCases {
            for mode in AccountMode.allCases {
                let ctx = "action=\(action.rawValue) mode=\(mode.rawValue)"

                // Build a parallel sync-OFF (`main`) reference database with the exact same initial data.
                let refDB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
                let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let dbBX = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let dbBY = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let serverX = MemoryItemServer()
                let serverY = MemoryItemServer()

                let storeAX = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: true)
                let storeBX = ItemSyncStore(database: dbBX, writer: "mac-bx", accountHash: "acct-x", enabled: true)
                let storeBY = ItemSyncStore(database: dbBY, writer: "mac-by", accountHash: "acct-y", enabled: true)
                try storeAX.activateAccount()
                try storeBX.activateAccount()
                try storeBY.activateAccount()

                // Deterministic shared UUIDs so refDB and dbA can be compared directly.
                let fromID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
                let intoID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
                let emptyID = UUID(uuidString: "00000000-0000-0000-0000-000000000103")!
                let keepID = UUID(uuidString: "00000000-0000-0000-0000-000000000104")!

                func seedBase(_ db: AppDatabase) throws -> (empFromID: UUID, empAutoID: UUID, autoCoID: UUID, empKeepID: UUID) {
                    _ = try db.createCompany(name: "From Co", domains: ["from.example"], at: t0, id: fromID)
                    _ = try db.createCompany(name: "Into Co", at: t0, id: intoID)
                    _ = try db.createCompany(name: "Empty Co", domains: ["empty.example"], at: t0, id: emptyID)
                    _ = try db.createCompany(name: "Keep Co", domains: ["keep.example"], at: t0, id: keepID)
                    let empFrom = try db.savePerson(email: "emp@from.example", PersonChanges(name: "From Emp"), at: t0).person
                    let empAuto = try db.savePerson(email: "solo@auto.example", PersonChanges(name: "Auto Emp"), at: t0).person
                    let autoCoID = try XCTUnwrap(empAuto.companyID)
                    let empKeep = try db.savePerson(email: "untouched@keep.example", PersonChanges(name: "Keep Emp"), at: t0).person
                    return (empFrom.id, empAuto.id, autoCoID, empKeep.id)
                }

                let refSeed = try seedBase(refDB)
                let aSeed = try seedBase(dbA)
                try serverX.converge([storeAX, storeBX])

                func snapshotUntouchedX(_ db: AppDatabase) throws -> (String?, String?, String?) {
                    try db.writer.read { rawDB in
                        let c = try Row.fetchOne(rawDB, sql: "SELECT id, name, description, auto, updatedAt FROM companies WHERE id = ?", arguments: [keepID.uuidString])
                            .map { "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["updatedAt"] as String)" }
                        let p = try Row.fetchOne(rawDB, sql: "SELECT id, email, name, companyID, companyManual, updatedAt FROM people WHERE id = ?", arguments: [aSeed.empKeepID.uuidString])
                            .map { "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["updatedAt"] as String)" }
                        let s = try Row.fetchAll(rawDB, sql: "SELECT kind, id, accountHash, serverRevision, dirty, pendingDelete, fieldStamps FROM syncItems WHERE id IN (?, ?) ORDER BY kind, id", arguments: [keepID.uuidString, aSeed.empKeepID.uuidString])
                            .map { "\($0["kind"] as String)|\($0["id"] as String)|\($0["accountHash"] as String)|\($0["serverRevision"] as Int64)|\($0["dirty"] as Int)|\($0["pendingDelete"] as Int)|\($0["fieldStamps"] as String)" }
                            .joined(separator: ";")
                        return (c, p, s)
                    }
                }
                let keepBefore = try snapshotUntouchedX(dbA)

                // Transition Mac A into the target account state.
                let storeAY = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-y", enabled: true)
                switch mode {
                case .signedInX:
                    break
                case .signedOut:
                    try dbA.setActiveItemSyncAccount(nil)
                case .signedInY:
                    try storeAY.activateAccount()
                }

                // Perform the user action on both `refDB` (sync OFF) and `dbA`.
                var newPersonID: UUID?
                switch action {
                case .mergeCompanies:
                    _ = try refDB.mergeCompanies(into: intoID, from: fromID, at: t1)
                    _ = try dbA.mergeCompanies(into: intoID, from: fromID, at: t1)
                    XCTAssertNil(try dbA.company(fromID), "\(ctx): From must be deleted")
                    XCTAssertEqual(try dbA.company(intoID)?.domains, try refDB.company(intoID)?.domains, "\(ctx): Into domains must match main")
                    XCTAssertEqual(try dbA.person(aSeed.empFromID)?.companyID, try refDB.person(refSeed.empFromID)?.companyID, "\(ctx): emp must move to Into just like main")
                    XCTAssertEqual(try dbA.person(aSeed.empFromID)?.companyID, intoID)
                case .deleteCompany:
                    try refDB.deleteCompany(emptyID)
                    try dbA.deleteCompany(emptyID)
                    XCTAssertNil(try dbA.company(emptyID), "\(ctx): Empty Co must be deleted")
                    XCTAssertNil(try refDB.company(emptyID))
                case .removeDomain:
                    _ = try refDB.updateCompany(fromID, CompanyChanges(removeDomains: ["from.example"]), at: t1)
                    _ = try dbA.updateCompany(fromID, CompanyChanges(removeDomains: ["from.example"]), at: t1)
                    XCTAssertEqual(try dbA.company(fromID)?.domains, [], "\(ctx): domain must be removed")
                    XCTAssertNil(try dbA.person(aSeed.empFromID)?.companyID, "\(ctx): non-manual employee must unlink on domain removal across all account states")
                case .saveNewPerson:
                    let refNew = try refDB.savePerson(email: "newcomer@from.example", PersonChanges(name: "Newcomer"), at: t1).person
                    let aNew = try dbA.savePerson(email: "newcomer@from.example", PersonChanges(name: "Newcomer"), at: t1).person
                    newPersonID = aNew.id
                    XCTAssertEqual(aNew.companyID, refNew.companyID, "\(ctx): new contact must link to existing company just like main")
                    XCTAssertEqual(aNew.companyID, fromID)
                case .deleteLastAutoPerson:
                    try refDB.deletePerson(refSeed.empAutoID)
                    try dbA.deletePerson(aSeed.empAutoID)
                    XCTAssertNil(try refDB.company(refSeed.autoCoID))
                    XCTAssertNil(try dbA.company(aSeed.autoCoID), "\(ctx): empty auto company must disappear immediately just like main")
                }

                try assertNoDanglingCompanyIDs(dbA, context: ctx)

                // Verify post-action sync convergence and cross-account isolation.
                switch mode {
                case .signedInX:
                    try serverX.converge([storeAX, storeBX])
                    assertNoDanglingCompanyReferencesOnServer(serverX, context: ctx)
                    if action != .deleteLastAutoPerson {
                        XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbBX), "\(ctx): Mac A & Mac B companies diverged in X")
                        XCTAssertEqual(try canonicalPeople(dbA, now: t0), try canonicalPeople(dbBX, now: t0), "\(ctx): Mac A & Mac B people diverged in X")
                    }
                    XCTAssertEqual(try serverX.converge([storeAX, storeBX], reversePullOrder: true), 0)

                case .signedOut:
                    // Edited X items wait in X and never enter Y's dirty queue (except new unbound contact).
                    let yDirtyKeys = try dbA.writer.read { rawDB in
                        try String.fetchAll(rawDB, sql: "SELECT kind || ':' || id FROM syncItems WHERE accountHash = 'acct-y'")
                    }
                    XCTAssertTrue(yDirtyKeys.isEmpty, "\(ctx): signed-out edits must never bind to acct-y")

                    // Return to X and converge with Mac B.
                    try storeAX.activateAccount()
                    try serverX.converge([storeAX, storeBX])
                    assertNoDanglingCompanyReferencesOnServer(serverX, context: ctx)
                    if action != .deleteLastAutoPerson {
                        XCTAssertEqual(try canonicalCompanies(dbA), try canonicalCompanies(dbBX), "\(ctx): return-to-X companies diverged")
                        XCTAssertEqual(try canonicalPeople(dbA, now: t0), try canonicalPeople(dbBX, now: t0), "\(ctx): return-to-X people diverged")
                    }
                    XCTAssertEqual(try serverX.converge([storeAX, storeBX], reversePullOrder: true), 0)

                case .signedInY:
                    try serverY.converge([storeAY, storeBY])
                    try assertNoDanglingCompanyIDs(dbBY, context: ctx + " (dbBY)")
                    if action != .saveNewPerson {
                        assertNoDanglingCompanyReferencesOnServer(serverY, context: ctx)
                    }
                    switch action {
                    case .mergeCompanies:
                        // Both Into and the moved employee rebind per U13 and converge in Y.
                        XCTAssertEqual(try dbBY.company(intoID)?.domains, ["from.example"], "\(ctx): Into must sync to Y")
                        XCTAssertEqual(try dbBY.person(aSeed.empFromID)?.companyID, intoID, "\(ctx): moved employee must sync to Y linked to Into")
                    case .deleteCompany:
                        XCTAssertNil(try dbBY.company(emptyID))
                    case .removeDomain:
                        XCTAssertEqual(try dbBY.company(fromID)?.domains, [], "\(ctx): updated company must sync to Y")
                        XCTAssertNil(try dbBY.person(aSeed.empFromID)?.companyID, "\(ctx): unlinked employee must sync to Y")
                    case .saveNewPerson:
                        let pid = try XCTUnwrap(newPersonID)
                        XCTAssertNotNil(try dbBY.person(pid), "\(ctx): new contact must sync to Y")
                        XCTAssertNil(try dbBY.person(pid)?.companyID, "\(ctx): dbBY reconciles unknown foreign companyID to nil")
                        XCTAssertNil(try dbBY.company(fromID), "\(ctx): untouched X company must not leak into Y")
                    case .deleteLastAutoPerson:
                        XCTAssertNil(try dbBY.company(aSeed.autoCoID))
                    }
                    // Untouched X cards must remain bit-for-bit identical and never leak to Y.
                    let keepAfter = try snapshotUntouchedX(dbA)
                    XCTAssertEqual(keepAfter.0, keepBefore.0, "\(ctx): untouched X company mutated")
                    XCTAssertEqual(keepAfter.1, keepBefore.1, "\(ctx): untouched X person mutated")
                    XCTAssertEqual(keepAfter.2, keepBefore.2, "\(ctx): untouched X syncItems mutated")
                    XCTAssertNil(try dbBY.company(keepID), "\(ctx): untouched X company leaked into Y")
                    XCTAssertNil(try dbBY.person(aSeed.empKeepID), "\(ctx): untouched X person leaked into Y")
                    XCTAssertEqual(try serverY.converge([storeAY, storeBY], reversePullOrder: true), 0)
                }
            }
        }
    }

    func testDeleteCompanyLeavesNoOrphanedDomainsOrClaims() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        for syncEnabled in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: syncEnabled)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: syncEnabled)
            let server = MemoryItemServer()
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-x", enabled: syncEnabled)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-x", enabled: syncEnabled)
            if syncEnabled {
                try storeA.activateAccount()
                try storeB.activateAccount()
            }

            let dom = "deleted-clean-\(syncEnabled ? "on" : "off").example"
            let co = try dbA.createCompany(name: "Gone Co", domains: [dom], at: t0)
            if syncEnabled {
                try server.converge([storeA, storeB])
                XCTAssertEqual(try dbB.company(co.id)?.domains, [dom])
            }

            try dbA.deleteCompany(co.id)
            if syncEnabled {
                try server.converge([storeA, storeB])
            }

            let dbsToCheck: [(String, AppDatabase)] = syncEnabled ? [("macA", dbA), ("macB", dbB)] : [("macA", dbA)]
            for (label, db) in dbsToCheck {
                XCTAssertNil(try db.company(co.id), "\(label) sync=\(syncEnabled): deleted company must be gone")
                let remainingActive = try db.writer.read { rawDB in
                    try Int.fetchOne(
                        rawDB,
                        sql: "SELECT count(*) FROM companyDomains WHERE companyID = ? OR domain = ?",
                        arguments: [co.id.uuidString, dom]
                    ) ?? -1
                }
                XCTAssertEqual(remainingActive, 0, "\(label) sync=\(syncEnabled): companyDomains must have zero rows for deleted company or its domain")

                if syncEnabled {
                    let remainingClaims = try db.writer.read { rawDB in
                        try Int.fetchOne(
                            rawDB,
                            sql: "SELECT count(*) FROM syncCompanyDomainClaims WHERE companyID = ? OR domain = ?",
                            arguments: [co.id.uuidString, dom]
                        ) ?? -1
                    }
                    XCTAssertEqual(remainingClaims, 0, "\(label): syncCompanyDomainClaims must have zero rows for deleted company or its domain")
                }

                // Reusing the domain for a new person or company must succeed without referencing the deleted company.
                let freshPerson = try db.savePerson(email: "fresh@\(dom)", PersonChanges(name: "Fresh"), at: t1).person
                XCTAssertNotNil(freshPerson.companyID, "\(label) sync=\(syncEnabled): new person on freed domain must get a fresh auto company")
                XCTAssertNotEqual(freshPerson.companyID, co.id, "\(label) sync=\(syncEnabled): new person must never link to deleted company")
                try db.deletePerson(freshPerson.id)
                let replacement = try db.createCompany(name: "Replacement Co", domains: [dom], at: t2)
                XCTAssertEqual(replacement.domains, [dom])
            }
        }
    }

    @MainActor
    func testCalendarReconcileInOtherAccountAndSignedOutIsolatesForeignCards() async throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let context = ReconcileContext(
            now: t1,
            timeZone: .gmt,
            firstLaunch: t0.addingTimeInterval(-30 * 86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        // 1. Shared domain across X and Y: calendar arrival in Y must NOT rebind or leak X's
        //    existing employee (and note) into Y, while linking Y's new participant to Y's company.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()

            let store1X = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-x", enabled: true)
            try store1X.activateAccount()
            let coX = try db1.createCompany(name: "Reed X", domains: ["reed.example"], at: t0)
            let oldEmpX = try db1.savePerson(
                email: "old@reed.example",
                PersonChanges(name: "Old X", about: "Private X note"),
                at: t0
            ).person
            XCTAssertEqual(oldEmpX.companyID, coX.id)
            try serverX.push(from: store1X)

            let store2Y = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-y", enabled: true)
            try store2Y.activateAccount()
            let coY = try db2.createCompany(name: "Reed Y", domains: ["reed.example"], at: t0)
            try serverY.push(from: store2Y)

            // Mac 1 switches to Y and syncs.
            let store1Y = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-y", enabled: true)
            try store1Y.activateAccount()
            try serverY.converge([store1Y, store2Y])

            let oldStateBefore = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: oldEmpX.id.uuidString))
            XCTAssertEqual(oldStateBefore.accountHash, "acct-x")
            XCTAssertFalse(oldStateBefore.dirty)

            // Calendar meeting arrives on Mac 1 with new participant `new@reed.example`.
            let evt = peopleEvent(
                "cal-shared-reed",
                t1,
                participants: [person("new@reed.example", "New Y Guest")],
                owner: ["owner@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db1).reconcile(context)
            try serverY.converge([store1Y, store2Y])

            // X's employee and note stay untouched in X and NEVER enter Y.
            let oldAfter = try XCTUnwrap(db1.person(oldEmpX.id))
            XCTAssertEqual(oldAfter.companyID, coX.id, "calendar reconcile in Y must not move X's employee")
            XCTAssertEqual(oldAfter.about, "Private X note")
            let oldStateAfter = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: oldEmpX.id.uuidString))
            XCTAssertEqual(oldStateAfter.accountHash, "acct-x", "calendar reconcile in Y must not rebind X's employee to Y")
            XCTAssertFalse(oldStateAfter.dirty)
            XCTAssertNil(try db2.person(oldEmpX.id), "X's employee must not leak into Y on Mac 2")

            // New participant links to Y's company on both Macs.
            let newID = AppDatabase.personID(for: "new@reed.example")
            XCTAssertEqual(try db1.person(newID)?.companyID, coY.id)
            XCTAssertEqual(try db2.person(newID)?.companyID, coY.id)
            XCTAssertEqual(try serverY.converge([store1Y, store2Y]), 0)
        }

        // 2. Domain exists ONLY on X's company: calendar participant arriving while signed into Y
        //    must NOT link to foreign X's company (nil on both Mac 1 and Mac 2).
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()

            let store1X = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-x", enabled: true)
            try store1X.activateAccount()
            let coX = try db1.createCompany(name: "Only X", domains: ["onlyx.example"], at: t0)
            try serverX.push(from: store1X)

            let store2Y = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-y", enabled: true)
            try store2Y.activateAccount()
            let store1Y = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-y", enabled: true)
            try store1Y.activateAccount()

            let evt = peopleEvent(
                "cal-only-x",
                t1,
                participants: [person("guest@onlyx.example", "Guest")],
                owner: ["owner@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db1).reconcile(context)
            try serverY.converge([store1Y, store2Y])

            let guestID = AppDatabase.personID(for: "guest@onlyx.example")
            XCTAssertNil(try db1.person(guestID)?.companyID, "background calendar in Y must not link participant to X-only company")
            XCTAssertNil(try db2.person(guestID)?.companyID)
            XCTAssertNil(try db2.company(coX.id))
            XCTAssertEqual(try serverY.converge([store1Y, store2Y]), 0)
        }

        // 3. Signed out after X: calendar reconcile uses last active account (X) + unbound,
        //    linking to X's company while leaving foreign Y's company/employee untouched.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2X = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverX = MemoryItemServer()
            let serverY = MemoryItemServer()

            let store1Y = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-y", enabled: true)
            try store1Y.activateAccount()
            let coY = try db1.createCompany(name: "Foreign Y", domains: ["foreigny.example"], at: t0)
            let empY = try db1.savePerson(email: "y@foreigny.example", PersonChanges(name: "Y Emp", about: "Y secret"), at: t0).person
            try serverY.push(from: store1Y)

            let store1X = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-x", enabled: true)
            let store2X = ItemSyncStore(database: db2X, writer: "mac-2", accountHash: "acct-x", enabled: true)
            try store1X.activateAccount()
            try store2X.activateAccount()
            let coX = try db1.createCompany(name: "Last X", domains: ["lastx.example"], at: t0)
            try serverX.converge([store1X, store2X])

            // Sign out after X, then receive calendar participants on both X's domain and foreign Y's domain.
            try db1.setActiveItemSyncAccount(nil)
            let evt = peopleEvent(
                "cal-signedout",
                t1,
                participants: [
                    person("calx@lastx.example", "Cal X"),
                    person("caly@foreigny.example", "Cal ForeignY")
                ],
                owner: ["owner@own.example"]
            )
            _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db1).reconcile(context)

            let calXID = AppDatabase.personID(for: "calx@lastx.example")
            let calYID = AppDatabase.personID(for: "caly@foreigny.example")
            XCTAssertEqual(try db1.person(calXID)?.companyID, coX.id, "signed-out calendar must link to last active account X")
            XCTAssertNil(try db1.person(calYID)?.companyID, "signed-out calendar must not link to foreign Y company")
            XCTAssertEqual(try db1.person(empY.id)?.companyID, coY.id)
            XCTAssertEqual(try db1.person(empY.id)?.about, "Y secret")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: empY.id.uuidString)?.accountHash, "acct-y")

            // Returning to X converges cleanly with Mac 2.
            try store1X.activateAccount()
            try serverX.converge([store1X, store2X])
            XCTAssertEqual(try db1.person(calXID)?.companyID, coX.id)
            XCTAssertEqual(try db2X.person(calXID)?.companyID, coX.id)
            XCTAssertEqual(try serverX.converge([store1X, store2X]), 0)
        }
    }

    func testBuildPersonRecordPreservesManualCompanyLinkAfterForeignCompanyEdit() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let serverX = MemoryItemServer()

        let store1X = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-x", enabled: true)
        let store2X = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-x", enabled: true)
        try store1X.activateAccount()
        try store2X.activateAccount()

        // Create named company and manually pinned employee in X, sync to Mac 2.
        let coX = try db1.createCompany(name: "Pinned Co", at: t0)
        let empX = try db1.savePerson(
            email: "pinned@personal.example",
            PersonChanges(name: "Pinned Emp", role: "Engineer", company: .id(coX.id)),
            at: t0
        ).person
        XCTAssertEqual(empX.companyID, coX.id)
        XCTAssertTrue(empX.companyManual)
        try serverX.converge([store1X, store2X])
        XCTAssertEqual(try db2.person(empX.id)?.companyID, coX.id)
        XCTAssertEqual(try db2.person(empX.id)?.companyManual, true)

        // Switch Mac 1 to Y and edit coX's description (rebinds coX to acct-y per U13).
        let store1Y = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-y", enabled: true)
        try store1Y.activateAccount()
        _ = try db1.updateCompany(coX.id, CompanyChanges(description: "Edited in Y"), at: t1)
        XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.company, id: coX.id.uuidString)?.accountHash, "acct-y")

        // Return Mac 1 to X, edit empX's role, and sync with Mac 2.
        try store1X.activateAccount()
        _ = try db1.updatePerson(empX.id, PersonChanges(role: "Principal Engineer"), at: t2)
        try serverX.converge([store1X, store2X])

        // Manual company link must be preserved on BOTH Mac 1 and Mac 2 (matching main).
        let empOnMac1 = try XCTUnwrap(db1.person(empX.id))
        let empOnMac2 = try XCTUnwrap(db2.person(empX.id))
        XCTAssertEqual(empOnMac1.role, "Principal Engineer")
        XCTAssertEqual(empOnMac2.role, "Principal Engineer")
        XCTAssertEqual(empOnMac1.companyID, coX.id)
        XCTAssertEqual(empOnMac2.companyID, coX.id, "editing role in X after editing company in Y must NOT erase manual company link on Mac 2")
        XCTAssertTrue(empOnMac1.companyManual)
        XCTAssertTrue(empOnMac2.companyManual)
        XCTAssertEqual(try serverX.converge([store1X, store2X]), 0)
    }

    func testLocalActionInAccountBIsolatesAllUnnamedAccountACardsMatrix() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        enum ActionInB: String, CaseIterable {
            case addNewContactSameDomain
            case deleteContactSameDomain
            case createCompanyOtherDomain
            case addDomainToCompanyB
            case mergeTwoOtherCompaniesInA
            case removeDomainFromOtherCompanyInA
            case deleteOtherCompanyInA
            case editOtherPersonInA
        }

        struct FiveTableSnapshot: Equatable {
            let people: [String]
            let companies: [String]
            let companyDomains: [String]
            let domainClaims: [String]
            let syncItems: [String]
        }

        func snapshotAccountACards(
            _ db: AppDatabase,
            companyIDs: Set<String>,
            personIDs: Set<String>
        ) throws -> FiveTableSnapshot {
            let cList = companyIDs.sorted()
            let pList = personIDs.sorted()
            let allIDs = (cList + pList).sorted()
            return try db.writer.read { rawDB in
                let people: [String] = try pList.compactMap { pid in
                    try Row.fetchOne(rawDB, sql: """
                        SELECT id, email, name, role, about, labelID, companyID, companyManual, createdAt, updatedAt
                        FROM people WHERE id = ?
                        """, arguments: [pid]).map {
                        "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["role"] as String)|\($0["about"] as String)|\($0["labelID"] as String? ?? "nil")|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                    }
                }
                let companies: [String] = try cList.compactMap { cid in
                    try Row.fetchOne(rawDB, sql: """
                        SELECT id, name, description, auto, createdAt, updatedAt
                        FROM companies WHERE id = ?
                        """, arguments: [cid]).map {
                        "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
                    }
                }
                var companyDomains: [String] = []
                for cid in cList {
                    for row in try Row.fetchAll(rawDB, sql: "SELECT domain, companyID FROM companyDomains WHERE companyID = ? ORDER BY domain, companyID", arguments: [cid]) {
                        companyDomains.append("\(row["domain"] as String)|\(row["companyID"] as String)")
                    }
                }
                var domainClaims: [String] = []
                for cid in cList {
                    for row in try Row.fetchAll(rawDB, sql: "SELECT domain, companyID, position FROM syncCompanyDomainClaims WHERE companyID = ? ORDER BY domain, companyID", arguments: [cid]) {
                        domainClaims.append("\(row["domain"] as String)|\(row["companyID"] as String)|\(row["position"] as Int)")
                    }
                }
                var syncItems: [String] = []
                for itemID in allIDs {
                    for row in try Row.fetchAll(rawDB, sql: """
                        SELECT kind, id, accountHash, serverRevision, serverWriter, pendingDelete, dirty, dirtyAt, fieldStamps,
                               COALESCE(acceptedSnapshot, '') AS acc, COALESCE(pendingUpload, '') AS pend
                        FROM syncItems WHERE id = ? ORDER BY kind, id
                        """, arguments: [itemID]) {
                        syncItems.append(
                            "\(row["kind"] as String)|\(row["id"] as String)|\(row["accountHash"] as String)|\(row["serverRevision"] as Int64)|\(row["serverWriter"] as String)|\(row["pendingDelete"] as Int)|\(row["dirty"] as Int)|\(row["dirtyAt"] as String)|\(row["fieldStamps"] as String)|\(row["acc"] as String)|\(row["pend"] as String)"
                        )
                    }
                }
                return FiveTableSnapshot(
                    people: people,
                    companies: companies,
                    companyDomains: companyDomains,
                    domainClaims: domainClaims,
                    syncItems: syncItems
                )
            }
        }

        for action in ActionInB.allCases {
            for namedCompanyInA in [false, true] {
                for sharedDomainWithB in [false, true] {
                    let ctx = "action=\(action.rawValue) namedInA=\(namedCompanyInA) sharedWithB=\(sharedDomainWithB)"
                    let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                    let db2A = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                    let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                    let serverA = MemoryItemServer()
                    let serverB = MemoryItemServer()

                    let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
                    let store2A = ItemSyncStore(database: db2A, writer: "mac-2a", accountHash: "acct-a", enabled: true)
                    let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
                    try store1A.activateAccount()
                    try store2A.activateAccount()
                    try store2B.activateAccount()

                    // Account A: auto or named company on `alpha.example` + employee `ann@alpha.example` with personal note.
                    let coAID: UUID
                    let annID: UUID
                    if namedCompanyInA {
                        let coA = try db1.createCompany(name: "Alpha A", domains: ["alpha.example"], at: t0)
                        coAID = coA.id
                        let ann = try db1.savePerson(
                            email: "ann@alpha.example",
                            PersonChanges(name: "Ann A", about: "Personal private note"),
                            at: t0
                        ).person
                        annID = ann.id
                        XCTAssertEqual(ann.companyID, coAID)
                    } else {
                        let ann = try db1.savePerson(
                            email: "ann@alpha.example",
                            PersonChanges(name: "Ann A", about: "Personal private note"),
                            at: t0
                        ).person
                        annID = ann.id
                        coAID = try XCTUnwrap(ann.companyID)
                    }
                    // Extra Account A cards ONLY used when action directly targets them (merge/removeDomain/delete/edit).
                    let extraFromA = try db1.createCompany(name: "ExtraFrom A", domains: ["extra-a.example"], at: t0)
                    let extraIntoA = try db1.createCompany(name: "ExtraInto A", at: t0)
                    let extraEmptyA = try db1.createCompany(name: "ExtraEmpty A", domains: ["empty-a.example"], at: t0)
                    let extraEmpA = try db1.savePerson(email: "ex@extra-a.example", PersonChanges(name: "Extra Emp"), at: t0).person
                    try serverA.converge([store1A, store2A])

                    // Account B on Mac 2: optional shared-domain company `Alpha B` + contact, plus a second company `Beta B`.
                    let betaB = try db2B.createCompany(name: "Beta B", domains: ["beta-b.example"], at: t0)
                    var alphaBID: UUID?
                    var bEmpAlphaID: UUID?
                    if sharedDomainWithB {
                        let alphaB = try db2B.createCompany(name: "Alpha B", domains: ["alpha.example"], at: t0)
                        alphaBID = alphaB.id
                        let bEmp = try db2B.savePerson(email: "bemp@alpha.example", PersonChanges(name: "B Emp"), at: t0).person
                        bEmpAlphaID = bEmp.id
                    } else {
                        let bEmp = try db2B.savePerson(email: "bemp@beta-b.example", PersonChanges(name: "B Emp"), at: t0).person
                        bEmpAlphaID = bEmp.id
                    }
                    try serverB.push(from: store2B)

                    // Mac 1 switches to Account B and pulls B's state.
                    let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
                    try store1B.activateAccount()
                    try serverB.converge([store1B, store2B])

                    // Determine the exact set of UNNAMED Account A cards (never touched by this action).
                    var unnamedACompanies: Set<String> = [coAID.uuidString]
                    var unnamedAPeople: Set<String> = [annID.uuidString]
                    switch action {
                    case .addNewContactSameDomain, .deleteContactSameDomain, .createCompanyOtherDomain, .addDomainToCompanyB:
                        unnamedACompanies.insert(extraFromA.id.uuidString)
                        unnamedACompanies.insert(extraIntoA.id.uuidString)
                        unnamedACompanies.insert(extraEmptyA.id.uuidString)
                        unnamedAPeople.insert(extraEmpA.id.uuidString)
                    case .mergeTwoOtherCompaniesInA:
                        unnamedACompanies.insert(extraEmptyA.id.uuidString)
                    case .removeDomainFromOtherCompanyInA:
                        unnamedACompanies.insert(extraIntoA.id.uuidString)
                        unnamedACompanies.insert(extraEmptyA.id.uuidString)
                    case .deleteOtherCompanyInA:
                        unnamedACompanies.insert(extraFromA.id.uuidString)
                        unnamedACompanies.insert(extraIntoA.id.uuidString)
                        unnamedAPeople.insert(extraEmpA.id.uuidString)
                    case .editOtherPersonInA:
                        unnamedACompanies.insert(extraFromA.id.uuidString)
                        unnamedACompanies.insert(extraIntoA.id.uuidString)
                        unnamedACompanies.insert(extraEmptyA.id.uuidString)
                    }
                    let snapBefore = try snapshotAccountACards(db1, companyIDs: unnamedACompanies, personIDs: unnamedAPeople)

                    // Perform the user action in Account B on Mac 1.
                    var cidPersonID: UUID?
                    switch action {
                    case .addNewContactSameDomain:
                        let cid = try db1.savePerson(email: "cid@alpha.example", PersonChanges(name: "Cid B"), at: t1).person
                        cidPersonID = cid.id
                        XCTAssertEqual(cid.companyID, sharedDomainWithB ? alphaBID : coAID, "\(ctx): new contact must link to B's company when present or fall back read-only to A's")
                    case .deleteContactSameDomain:
                        try db1.deletePerson(try XCTUnwrap(bEmpAlphaID))
                    case .createCompanyOtherDomain:
                        _ = try db1.createCompany(name: "Gamma B", domains: ["gamma-b.example"], at: t1)
                    case .addDomainToCompanyB:
                        let targetCompanyID = alphaBID ?? betaB.id
                        _ = try db1.updateCompany(targetCompanyID, CompanyChanges(addDomains: ["delta-b.example"]), at: t1)
                    case .mergeTwoOtherCompaniesInA:
                        _ = try db1.mergeCompanies(into: extraIntoA.id, from: extraFromA.id, at: t1)
                        XCTAssertEqual(try db1.person(extraEmpA.id)?.companyID, extraIntoA.id)
                    case .removeDomainFromOtherCompanyInA:
                        _ = try db1.updateCompany(extraFromA.id, CompanyChanges(removeDomains: ["extra-a.example"]), at: t1)
                        XCTAssertNil(try db1.person(extraEmpA.id)?.companyID)
                    case .deleteOtherCompanyInA:
                        try db1.deleteCompany(extraEmptyA.id)
                        XCTAssertNil(try db1.company(extraEmptyA.id))
                    case .editOtherPersonInA:
                        _ = try db1.updatePerson(extraEmpA.id, PersonChanges(role: "Edited Role"), at: t1)
                        XCTAssertEqual(try db1.person(extraEmpA.id)?.role, "Edited Role")
                    }

                    // Sync Account B between Mac 1 and Mac 2.
                    try serverB.converge([store1B, store2B])

                    // 1. Every unnamed Account A card must be bit-for-bit identical across all 5 tables.
                    let snapAfter = try snapshotAccountACards(db1, companyIDs: unnamedACompanies, personIDs: unnamedAPeople)
                    XCTAssertEqual(snapAfter.people, snapBefore.people, "\(ctx): unnamed A people mutated")
                    XCTAssertEqual(snapAfter.companies, snapBefore.companies, "\(ctx): unnamed A companies mutated")
                    XCTAssertEqual(snapAfter.companyDomains, snapBefore.companyDomains, "\(ctx): unnamed A companyDomains mutated")
                    XCTAssertEqual(snapAfter.domainClaims, snapBefore.domainClaims, "\(ctx): unnamed A syncCompanyDomainClaims mutated")
                    XCTAssertEqual(snapAfter.syncItems, snapBefore.syncItems, "\(ctx): unnamed A syncItems mutated")

                    // Company A must NEVER lose its visible domain in `companyDomains` while in B.
                    XCTAssertEqual(try db1.company(coAID)?.domains, ["alpha.example"], "\(ctx): company A must keep its visible alpha.example domain")

                    // 2. Unnamed Account A cards must NOT appear on serverB or Mac 2B.
                    XCTAssertNil(serverB.records[ItemSyncKey(kind: ItemSyncKind.person, id: annID.uuidString)], "\(ctx): ann leaked to serverB")
                    XCTAssertNil(serverB.records[ItemSyncKey(kind: ItemSyncKind.company, id: coAID.uuidString)], "\(ctx): coA leaked to serverB")
                    XCTAssertNil(try db2B.person(annID), "\(ctx): ann leaked to Mac 2B")
                    XCTAssertNil(try db2B.company(coAID), "\(ctx): coA leaked to Mac 2B")
                    if let cidPersonID {
                        if sharedDomainWithB {
                            XCTAssertEqual(try db2B.person(cidPersonID)?.companyID, alphaBID, "\(ctx): cid must link to B's company on Mac 2B")
                        } else {
                            XCTAssertNotEqual(try db2B.person(cidPersonID)?.companyID, coAID, "\(ctx): cid on Mac 2B must not reference leaked A company")
                        }
                    }

                    // 3. Return Mac 1 to Account A and converge with Mac 2A -> both Macs in A must match on A's cards.
                    try store1A.activateAccount()
                    try serverA.converge([store1A, store2A])
                    XCTAssertEqual(try db1.person(annID)?.companyID, coAID, "\(ctx): ann must remain linked to coA on Mac 1")
                    XCTAssertEqual(try db2A.person(annID)?.companyID, coAID, "\(ctx): ann must remain linked to coA on Mac 2A")
                    XCTAssertEqual(try db1.person(annID)?.about, "Personal private note")
                    XCTAssertEqual(try db2A.person(annID)?.about, "Personal private note")
                    XCTAssertEqual(try db1.company(coAID)?.domains, ["alpha.example"])
                    XCTAssertEqual(try db2A.company(coAID)?.domains, ["alpha.example"])
                    XCTAssertEqual(try serverA.converge([store1A, store2A]), 0, "\(ctx): returning to A must not echo-upload")
                }
            }
        }
    }

    func testMergeCompaniesDirectPersonScopeMovesForeignAutoEmployeeWithoutDanglingLink() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let serverA = MemoryItemServer()
        let serverB = MemoryItemServer()

        let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
        try store1A.activateAccount()

        let fromA = try db1.createCompany(name: "MergeFrom A", domains: ["mergefrom.example"], at: t0)
        let intoA = try db1.createCompany(name: "MergeInto A", at: t0)
        let autoEmpA = try db1.savePerson(email: "auto@mergefrom.example", PersonChanges(name: "Auto Emp"), at: t0).person
        XCTAssertEqual(autoEmpA.companyID, fromA.id)
        XCTAssertFalse(autoEmpA.companyManual)
        try serverA.push(from: store1A)

        // Switch Mac 1 to Account B and merge Account A's `fromA` into `intoA`.
        let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
        let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
        try store1B.activateAccount()
        try store2B.activateAccount()

        _ = try db1.mergeCompanies(into: intoA.id, from: fromA.id, at: t1)

        // `autoEmpA` belongs to Account A; without `personIDs: mergeDirectPeople`, scoped
        // reconciliation in Account B would skip `autoEmpA` and leave it pointing to deleted `fromA`.
        let movedEmp = try XCTUnwrap(db1.person(autoEmpA.id))
        XCTAssertEqual(movedEmp.companyID, intoA.id, "auto-linked foreign employee on merged source must move to target company")
        XCTAssertFalse(movedEmp.companyManual)
        XCTAssertNil(try db1.company(fromA.id))

        try serverB.converge([store1B, store2B])
        XCTAssertEqual(try db2B.person(autoEmpA.id)?.companyID, intoA.id)
        XCTAssertEqual(try db2B.company(intoA.id)?.domains, ["mergefrom.example"])
        XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
    }

    func testSignedOutLocalActionUsesLastActiveAccountForSharedDomainAndUnlinkedPeople() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let serverA = MemoryItemServer()
        let serverB = MemoryItemServer()

        // Account A creates `Alpha A` on `alpha.example` (holds `companyDomains` row on Mac 1).
        let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
        try store1A.activateAccount()
        let coA = try db1.createCompany(name: "Alpha A", domains: ["alpha.example"], at: t0)
        let empA = try db1.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann A", about: "Secret A"), at: t0).person
        try serverA.push(from: store1A)

        // Account B on Mac 2 creates `Alpha B` on the same domain `alpha.example`, plus an unlinked
        // person `unlinked@beta.example` (whose company was removed so companyID is nil).
        let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
        try store2B.activateAccount()
        let coB = try db2B.createCompany(name: "Alpha B", domains: ["alpha.example"], at: t0)
        let tempBeta = try db2B.createCompany(name: "Temp Beta", domains: ["beta.example"], at: t0)
        let unlinkedB = try db2B.savePerson(email: "unlinked@beta.example", PersonChanges(name: "Unlinked B"), at: t0).person
        _ = try db2B.updateCompany(tempBeta.id, CompanyChanges(removeDomains: ["beta.example"]), at: t0)
        XCTAssertNil(try db2B.person(unlinkedB.id)?.companyID)
        try serverB.push(from: store2B)

        // Mac 1 signs into Account B, pulls B's cards, then signs out (`lastAccount == "acct-b"`).
        let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
        try store1B.activateAccount()
        try serverB.converge([store1B, store2B])
        try db1.setActiveItemSyncAccount(nil)

        // 1. Adding a new contact on shared `alpha.example` while signed out must link to last
        //    active account B's `coB` (not Account A's `coA` holding `companyDomains`).
        let cid = try db1.savePerson(email: "cid@alpha.example", PersonChanges(name: "Cid SignedOut"), at: t1).person
        XCTAssertEqual(cid.companyID, coB.id, "signed-out savePerson must prefer last active account's company over foreign companyDomains owner")
        XCTAssertNotEqual(cid.companyID, coA.id)

        // 2. Creating a company on `beta.example` while signed out must immediately link the
        //    existing unlinked last-active-account person `unlinked@beta.example`.
        let betaB = try db1.createCompany(name: "Beta B", domains: ["beta.example"], at: t1)
        XCTAssertEqual(try db1.person(unlinkedB.id)?.companyID, betaB.id, "signed-out createCompany must link existing unlinked person of last active account")

        // Account A's untouched cards must stay isolated.
        XCTAssertEqual(try db1.person(empA.id)?.companyID, coA.id)
        XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: empA.id.uuidString)?.accountHash, "acct-a")

        // Signing back into Account B converges cleanly with Mac 2B.
        try store1B.activateAccount()
        try serverB.converge([store1B, store2B])
        XCTAssertEqual(try db2B.person(cid.id)?.companyID, coB.id)
        XCTAssertEqual(try db2B.person(unlinkedB.id)?.companyID, betaB.id)
        XCTAssertNil(try db2B.person(empA.id))
        XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
    }

    private struct FullCardDBSnapshot: Equatable {
        let people: [String]
        let personPhotos: [String]
        let personSpaces: [String]
        let companies: [String]
        let companyDomains: [String]
        let companyLogos: [String]
        let domainClaims: [String]
        let syncItems: [String]
    }

    private func fullCardDBSnapshot(_ db: AppDatabase) throws -> FullCardDBSnapshot {
        try db.writer.read { rawDB in
            let people = try Row.fetchAll(rawDB, sql: """
                SELECT id, email, name, role, about, labelID, companyID, companyManual, createdAt, updatedAt
                FROM people ORDER BY id
                """).map {
                "\($0["id"] as String)|\($0["email"] as String)|\($0["name"] as String)|\($0["role"] as String)|\($0["about"] as String)|\($0["labelID"] as String? ?? "nil")|\($0["companyID"] as String? ?? "nil")|\($0["companyManual"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
            }
            let personPhotos = try Row.fetchAll(rawDB, sql: """
                SELECT personID, hex(image) AS img, updatedAt FROM personPhotos ORDER BY personID
                """).map { "\($0["personID"] as String)|\($0["img"] as String)|\($0["updatedAt"] as String)" }
            let personSpaces = try Row.fetchAll(rawDB, sql: """
                SELECT personID, spaceID FROM personSpaces ORDER BY personID, spaceID
                """).map { "\($0["personID"] as String)|\($0["spaceID"] as String)" }
            let companies = try Row.fetchAll(rawDB, sql: """
                SELECT id, name, description, auto, createdAt, updatedAt
                FROM companies ORDER BY id
                """).map {
                "\($0["id"] as String)|\($0["name"] as String)|\($0["description"] as String)|\($0["auto"] as Int)|\($0["createdAt"] as String)|\($0["updatedAt"] as String)"
            }
            let companyDomains = try Row.fetchAll(rawDB, sql: """
                SELECT domain, companyID FROM companyDomains ORDER BY domain, companyID
                """).map { "\($0["domain"] as String)|\($0["companyID"] as String)" }
            let companyLogos = try Row.fetchAll(rawDB, sql: """
                SELECT companyID, hex(image) AS img, updatedAt FROM companyLogos ORDER BY companyID
                """).map { "\($0["companyID"] as String)|\($0["img"] as String)|\($0["updatedAt"] as String)" }
            let domainClaims = try Row.fetchAll(rawDB, sql: """
                SELECT domain, companyID, position FROM syncCompanyDomainClaims ORDER BY domain, companyID
                """).map { "\($0["domain"] as String)|\($0["companyID"] as String)|\($0["position"] as Int)" }
            let syncItems = try Row.fetchAll(rawDB, sql: """
                SELECT kind, id, accountHash, serverRevision, serverWriter, pendingDelete, dirty, dirtyAt, fieldStamps,
                       COALESCE(acceptedSnapshot, '') AS acc, COALESCE(pendingUpload, '') AS pend
                FROM syncItems ORDER BY kind, id
                """).map {
                "\($0["kind"] as String)|\($0["id"] as String)|\($0["accountHash"] as String)|\($0["serverRevision"] as Int64)|\($0["serverWriter"] as String)|\($0["pendingDelete"] as Int)|\($0["dirty"] as Int)|\($0["dirtyAt"] as String)|\($0["fieldStamps"] as String)|\($0["acc"] as String)|\($0["pend"] as String)"
            }
            return FullCardDBSnapshot(
                people: people,
                personPhotos: personPhotos,
                personSpaces: personSpaces,
                companies: companies,
                companyDomains: companyDomains,
                companyLogos: companyLogos,
                domainClaims: domainClaims,
                syncItems: syncItems
            )
        }
    }

    func testNoOpCompanySaveInOtherAccountDoesNotMutateOrStealDomains() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // Scenario 1: Company A (named, reed.example) in A; employee + auto company in B.
        // Mac 1 switches to B and pulls B. Re-adding reed.example to Company A is a no-op:
        // B's employee stays in B's auto company, B's auto company survives, queue stays empty,
        // and every table is bit-for-bit identical.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let empB = try db2B.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob B"), at: t0).person
            let autoBID = try XCTUnwrap(empB.companyID)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(empB.id)?.companyID, autoBID)
            XCTAssertNotNil(try db1.company(autoBID))

            let snapBefore = try fullCardDBSnapshot(db1)

            // No-op save: re-adding existing domain `reed.example` to Company A while in Account B.
            _ = try db1.updateCompany(coA.id, CompanyChanges(addDomains: ["reed.example"]), at: t1)

            let snapAfter = try fullCardDBSnapshot(db1)
            XCTAssertEqual(snapAfter, snapBefore, "Scenario 1: no-op addDomains on foreign company must not mutate any table")
            XCTAssertEqual(try db1.person(empB.id)?.companyID, autoBID, "Scenario 1: B employee must remain in B auto company")
            XCTAssertNotNil(try db1.company(autoBID), "Scenario 1: B auto company must not disappear")
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0, "Scenario 1: upload queue must remain empty")
        }

        // Scenario 2: Two named companies in A both claim reed.example (smaller ID owns it).
        // Account B has no claimants. Re-saving the losing company with its existing name in B
        // is a no-op: the smaller-ID company keeps reed.example, queue stays empty, and every
        // table is bit-for-bit identical.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2A = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2A = ItemSyncStore(database: db2A, writer: "mac-2a", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            try store2A.activateAccount()

            let idLow = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            let idHigh = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
            _ = try db1.createCompany(name: "Reed Winner", domains: ["reed.example"], at: t0, id: idLow)
            _ = try db2A.createCompany(name: "Reed Loser", domains: ["reed.example"], at: t0, id: idHigh)
            try serverA.converge([store1A, store2A])
            XCTAssertEqual(try db1.company(idLow)?.domains, ["reed.example"])
            XCTAssertEqual(try db1.company(idHigh)?.domains, [])

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()

            let snapBefore = try fullCardDBSnapshot(db1)

            // No-op save: re-saving the losing company with its existing name while in Account B.
            _ = try db1.updateCompany(idHigh, CompanyChanges(name: "Reed Loser"), at: t1)

            let snapAfter = try fullCardDBSnapshot(db1)
            XCTAssertEqual(snapAfter, snapBefore, "Scenario 2: no-op name save on losing foreign company must not mutate any table")
            XCTAssertEqual(try db1.company(idLow)?.domains, ["reed.example"], "Scenario 2: smaller-ID company must keep reed.example")
            XCTAssertEqual(try db1.company(idHigh)?.domains, [], "Scenario 2: losing company must not steal reed.example")
        }
    }

    func testNoOpCompanyAndPersonSavesAcrossOwnForeignAndSignedOutLeaveAllTablesIdentical() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let serverA = MemoryItemServer()
        let serverB = MemoryItemServer()

        let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
        try store1A.activateAccount()
        let coA = try db1.createCompany(name: "Alpha A", description: "Desc A", domains: ["alpha.example"], logo: png, at: t0)
        let empAutoA = try db1.savePerson(email: "autoa@alpha.example", PersonChanges(name: "Auto A", role: "Eng", about: "Note A", photo: .set(jpeg)), at: t0).person
        let empManualA = try db1.savePerson(email: "mana@personal.example", PersonChanges(name: "Man A", company: .id(coA.id)), at: t0).person
        try serverA.push(from: store1A)

        let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
        try store2B.activateAccount()
        let coB = try db2B.createCompany(name: "Alpha B", description: "Desc B", domains: ["alpha.example"], logo: png, at: t0)
        let empB = try db2B.savePerson(email: "b@alpha.example", PersonChanges(name: "Emp B", role: "PM", about: "Note B", photo: .set(jpeg)), at: t0).person
        try serverB.push(from: store2B)

        let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
        try store1B.activateAccount()
        try serverB.converge([store1B, store2B])

        func assertAllNoOpsIdentical(label: String, isForeignA: Bool) throws {
            let before = try fullCardDBSnapshot(db1)

            // Own and foreign manual company no-ops (empty, same name/desc/logo/domain, remove absent domain).
            _ = try db1.updateCompany(coA.id, CompanyChanges(), at: t1)
            _ = try db1.updateCompany(coA.id, CompanyChanges(name: "Alpha A", description: "Desc A", addDomains: ["alpha.example"], removeDomains: ["absent.example"], logo: .set(png)), at: t1)
            _ = try db1.updateCompany(coB.id, CompanyChanges(), at: t1)
            _ = try db1.updateCompany(coB.id, CompanyChanges(name: "Alpha B", description: "Desc B", addDomains: ["alpha.example"], removeDomains: ["absent.example"], logo: .set(png)), at: t1)

            // Own and foreign person UI no-ops (`originalName` matches current name, plus empty/non-name identical saves).
            _ = try db1.savePerson(email: empAutoA.email, PersonChanges(), at: t1)
            _ = try db1.savePerson(email: empAutoA.email, PersonChanges(name: "Auto A", role: "Eng", about: "Note A", photo: .set(jpeg)), originalName: "Auto A", at: t1)
            _ = try db1.updatePerson(empAutoA.id, PersonChanges(name: "Auto A", role: "Eng", about: "Note A", photo: .set(jpeg)), originalName: "Auto A", at: t1)
            _ = try db1.savePerson(email: empManualA.email, PersonChanges(name: "Man A", company: .id(coA.id)), originalName: "Man A", at: t1)
            _ = try db1.updatePerson(empManualA.id, PersonChanges(name: "Man A", company: .id(coA.id)), originalName: "Man A", at: t1)
            _ = try db1.savePerson(email: empB.email, PersonChanges(name: "Emp B", role: "PM", about: "Note B", photo: .set(jpeg)), originalName: "Emp B", at: t1)
            _ = try db1.updatePerson(empB.id, PersonChanges(name: "Emp B", role: "PM", about: "Note B", photo: .set(jpeg)), originalName: "Emp B", at: t1)

            // Direct API same-name saves (`originalName: nil`) on foreign-account cards must also be strict no-ops.
            if isForeignA {
                _ = try db1.savePerson(email: empAutoA.email, PersonChanges(name: "Auto A", role: "Eng", about: "Note A", photo: .set(jpeg)), at: t1)
                _ = try db1.updatePerson(empAutoA.id, PersonChanges(name: "Auto A", role: "Eng", about: "Note A", photo: .set(jpeg)), at: t1)
                _ = try db1.savePerson(email: empManualA.email, PersonChanges(name: "Man A", company: .id(coA.id)), at: t1)
                _ = try db1.updatePerson(empManualA.id, PersonChanges(name: "Man A", company: .id(coA.id)), at: t1)
            } else {
                _ = try db1.savePerson(email: empB.email, PersonChanges(name: "Emp B", role: "PM", about: "Note B", photo: .set(jpeg)), at: t1)
                _ = try db1.updatePerson(empB.id, PersonChanges(name: "Emp B", role: "PM", about: "Note B", photo: .set(jpeg)), at: t1)
            }

            let after = try fullCardDBSnapshot(db1)
            XCTAssertEqual(after, before, "\(label): no-op saves must not change any table")
        }

        // 1. Signed into Account B (tests own-account B cards and foreign-account A cards).
        try assertAllNoOpsIdentical(label: "signedInB", isForeignA: true)

        // 2. Signed out (last account = B).
        try db1.setActiveItemSyncAccount(nil)
        try assertAllNoOpsIdentical(label: "signedOutAfterB", isForeignA: true)

        // 3. Signed back into Account A (tests own-account A cards and foreign-account B cards).
        try store1A.activateAccount()
        try assertAllNoOpsIdentical(label: "signedInA", isForeignA: false)
    }

    func testRealRenameOfForeignCompanyAInAccountBOnSharedDomainQueuesAndConverges() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // 1. Account A has named `Reed A` + `ann@reed.example`; Account B has auto company + `bob@reed.example`.
        //    In Account B, a real rename of `Reed A` rebinds & queues `Reed A` in B (U13),
        //    converges Mac 1 and Mac 2B identically, and keeps `ann` bit-for-bit untouched in A.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
            let ann = try db1.savePerson(email: "ann@reed.example", PersonChanges(name: "Ann A", about: "Private A"), at: t0).person
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let bob = try db2B.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob B"), at: t0).person
            let autoBID = try XCTUnwrap(bob.companyID)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])

            let annSyncBefore = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: ann.id.uuidString))

            // Real rename of foreign Company A while signed into Account B.
            _ = try db1.updateCompany(coA.id, CompanyChanges(name: "Reed A Renamed"), at: t1)

            // Company A is dirty and queued for Account B (no silent mutation without queue).
            let coASync = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.company, id: coA.id.uuidString))
            XCTAssertTrue(coASync.dirty, "real rename must queue company for upload")
            XCTAssertEqual(coASync.accountHash, "acct-b", "real rename in B rebinds edited company to B per U13")

            // Untouched Account A employee `ann` is isolated and never queued for B.
            let annSyncAfter = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: ann.id.uuidString))
            XCTAssertEqual(annSyncAfter.accountHash, annSyncBefore.accountHash)
            XCTAssertFalse(annSyncAfter.dirty)

            // Sync Account B -> Mac 1 and Mac 2B converge identically (`bob` in `coA`, `autoB` pruned, `ann` absent from B).
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(bob.id)?.companyID, coA.id)
            XCTAssertEqual(try db2B.person(bob.id)?.companyID, coA.id)
            XCTAssertNil(try db1.company(autoBID))
            XCTAssertNil(try db2B.company(autoBID))
            XCTAssertEqual(try db2B.company(coA.id)?.name, "Reed A Renamed")
            XCTAssertNil(try db2B.person(ann.id), "untouched Account A employee must not leak into B")
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }

        // 2. Account A has TWO named companies `idLow < idHigh` on `reed.example`, B has no claimants.
        //    In Account B, a real rename of `idHigh` queues `idHigh` for B, leaves `idLow` owning
        //    `companyDomains("reed.example")` untouched in A, and delivers `idHigh` to Mac 2B.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2A = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2A = ItemSyncStore(database: db2A, writer: "mac-2a", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            try store2A.activateAccount()

            let idLow = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
            let idHigh = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
            _ = try db1.createCompany(name: "Reed Low", domains: ["reed.example"], at: t0, id: idLow)
            _ = try db2A.createCompany(name: "Reed High", domains: ["reed.example"], at: t0, id: idHigh)
            try serverA.converge([store1A, store2A])

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try store2B.activateAccount()

            _ = try db1.updateCompany(idHigh, CompanyChanges(name: "Reed High Renamed"), at: t1)
            let highSync = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.company, id: idHigh.uuidString))
            XCTAssertTrue(highSync.dirty)
            XCTAssertEqual(highSync.accountHash, "acct-b")

            // `idLow` still belongs to Account A and keeps `companyDomains("reed.example")` untouched!
            XCTAssertEqual(try db1.company(idLow)?.domains, ["reed.example"])
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.company, id: idLow.uuidString)?.accountHash, "acct-a")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.company, id: idLow.uuidString)?.dirty, false)

            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.company(idHigh)?.name, "Reed High Renamed")
            XCTAssertEqual(try db2B.company(idHigh)?.domains, ["reed.example"])
            XCTAssertNil(try db2B.company(idLow))
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }
    }

    func testForeignCompanyLogoDomainAndRenameInOtherAccountConvergeAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let logoPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])

        enum EditVariant: String, CaseIterable {
            case logoOnly
            case addSecondDomainOnly
            case logoDomainAndRename
        }

        for variant in EditVariant.allCases {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
            let ann = try db1.savePerson(email: "ann@reed.example", PersonChanges(name: "Ann A", about: "Private A"), at: t0).person
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let bob = try db2B.savePerson(email: "bob@reed.example", PersonChanges(name: "Bob B"), at: t0).person
            let autoBID = try XCTUnwrap(bob.companyID)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(bob.id)?.companyID, autoBID)

            let annSyncBefore = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: ann.id.uuidString))

            switch variant {
            case .logoOnly:
                _ = try db1.updateCompany(coA.id, CompanyChanges(logo: .set(logoPNG)), at: t1)
            case .addSecondDomainOnly:
                _ = try db1.updateCompany(coA.id, CompanyChanges(addDomains: ["second.example"]), at: t1)
            case .logoDomainAndRename:
                _ = try db1.updateCompany(
                    coA.id,
                    CompanyChanges(name: "Reed A Updated", addDomains: ["second.example"], logo: .set(logoPNG)),
                    at: t1
                )
            }

            // On Mac 1 immediately, `coA` rebound to B (with `previousAccountHash` read BEFORE child
            // table triggers), so `bob` moves to `coA` and empty `autoB` is pruned — matching Mac 2B.
            let coASync = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.company, id: coA.id.uuidString))
            XCTAssertTrue(coASync.dirty, "\(variant.rawValue): edited company must be queued")
            XCTAssertEqual(coASync.accountHash, "acct-b", "\(variant.rawValue): edited company must rebind to B")
            XCTAssertEqual(try db1.person(bob.id)?.companyID, coA.id, "\(variant.rawValue): Mac 1 must move Bob to rebound named company")
            XCTAssertNil(try db1.company(autoBID), "\(variant.rawValue): Mac 1 must prune empty auto company")

            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(bob.id)?.companyID, coA.id, "\(variant.rawValue): Mac 1 Bob link after sync")
            XCTAssertEqual(try db2B.person(bob.id)?.companyID, coA.id, "\(variant.rawValue): Mac 2B Bob link after sync")
            XCTAssertNil(try db1.company(autoBID), "\(variant.rawValue): Mac 1 auto company absent after sync")
            XCTAssertNil(try db2B.company(autoBID), "\(variant.rawValue): Mac 2B auto company absent after sync")
            XCTAssertEqual(try db1.company(coA.id)?.domains, try db2B.company(coA.id)?.domains, "\(variant.rawValue): company domains match across Macs")
            XCTAssertEqual(try db1.company(coA.id)?.logo, try db2B.company(coA.id)?.logo, "\(variant.rawValue): company logo match across Macs")
            XCTAssertEqual(try db1.company(coA.id)?.name, try db2B.company(coA.id)?.name, "\(variant.rawValue): company name match across Macs")

            // Untouched Account A employee `ann` stays isolated.
            let annSyncAfter = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.person, id: ann.id.uuidString))
            XCTAssertEqual(annSyncAfter.accountHash, annSyncBefore.accountHash)
            XCTAssertFalse(annSyncAfter.dirty)
            XCTAssertNil(try db2B.person(ann.id))
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }
    }

    func testSaveAutoCompanyWithExistingDomainPinsManualAndSurvivesLastPersonDelete() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // 1. Sync OFF: re-saving an auto company with its existing domain pins `auto = 0` so it survives deleting the last person.
        do {
            let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let emp = try db.savePerson(email: "only@autopin.example", PersonChanges(name: "Only"), at: t0).person
            let autoID = try XCTUnwrap(emp.companyID)
            XCTAssertTrue(try XCTUnwrap(db.company(autoID)).auto)

            let pinned = try db.updateCompany(autoID, CompanyChanges(addDomains: ["autopin.example"]), at: t1)
            XCTAssertFalse(pinned.auto, "sync-off save_company on auto company with existing domain must pin auto = 0")

            try db.deletePerson(emp.id)
            let afterDelete = try db.company(autoID)
            XCTAssertNotNil(afterDelete, "sync-off pinned auto company must survive deleting last employee")
            XCTAssertEqual(afterDelete?.auto, false)
        }

        // 2. Sync ON (own account): pins `auto = 0`, queues upload, survives last person delete, and converges with Mac 2.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let server = MemoryItemServer()
            let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
            try store1.activateAccount()
            try store2.activateAccount()

            let emp = try db1.savePerson(email: "only@autopin.example", PersonChanges(name: "Only"), at: t0).person
            let autoID = try XCTUnwrap(emp.companyID)
            try server.converge([store1, store2])
            XCTAssertTrue(try XCTUnwrap(db1.company(autoID)).auto)

            let pinned = try db1.updateCompany(autoID, CompanyChanges(addDomains: ["autopin.example"]), at: t1)
            XCTAssertFalse(pinned.auto, "own-account save_company on auto company with existing domain must pin auto = 0")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.company, id: autoID.uuidString)?.dirty, true)

            try db1.deletePerson(emp.id)
            XCTAssertNotNil(try db1.company(autoID), "own-account pinned auto company must survive deleting last employee")

            try server.converge([store1, store2])
            XCTAssertEqual(try db2.company(autoID)?.auto, false)
            XCTAssertEqual(try server.converge([store1, store2]), 0)
        }

        // 3. Sync ON (foreign account): auto company from A pinned in B counts as a real edit (rebinds to B, survives delete, syncs to Mac 2B).
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let empA = try db1.savePerson(email: "only@foreignauto.example", PersonChanges(name: "Only A"), at: t0).person
            let autoAID = try XCTUnwrap(empA.companyID)
            try serverA.push(from: store1A)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try store2B.activateAccount()

            let pinned = try db1.updateCompany(autoAID, CompanyChanges(addDomains: ["foreignauto.example"]), at: t1)
            XCTAssertFalse(pinned.auto, "foreign auto company save_company with existing domain must pin auto = 0")
            let syncState = try XCTUnwrap(db1.syncItemState(kind: ItemSyncKind.company, id: autoAID.uuidString))
            XCTAssertTrue(syncState.dirty)
            XCTAssertEqual(syncState.accountHash, "acct-b")

            try db1.deletePerson(empA.id)
            XCTAssertNotNil(try db1.company(autoAID), "pinned foreign auto company must survive deleting last employee")

            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.company(autoAID)?.auto, false)
            XCTAssertEqual(try db2B.company(autoAID)?.domains, ["foreignauto.example"])
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }
    }

    func testSyncDisabledNoOpCompanyAndPersonSaveLinksImportedUnlinkedPerson() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let stamp = AppDatabase.timestamp(t0)

        // 1. Via company: re-saving an existing domain with sync OFF links an unlinked meeting-imported person (matching main).
        do {
            let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let co = try db.createCompany(name: "Import Co", domains: ["import.example"], at: t0)
            let guestID = AppDatabase.personID(for: "guest@import.example")
            try db.writer.write { rawDB in
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [guestID.uuidString, "guest@import.example", "Guest", stamp, stamp]
                )
            }
            XCTAssertNil(try db.person(guestID)?.companyID)

            _ = try db.updateCompany(co.id, CompanyChanges(addDomains: ["import.example"]), at: t1)
            XCTAssertEqual(
                try db.person(guestID)?.companyID,
                co.id,
                "sync-off re-saving existing company domain must link unlinked imported person like main"
            )
        }

        // 2. Via person: re-saving the same person name with sync OFF links an unlinked meeting-imported person (matching main).
        do {
            let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let co = try db.createCompany(name: "Import Co", domains: ["import.example"], at: t0)
            let guestID = AppDatabase.personID(for: "guest@import.example")
            try db.writer.write { rawDB in
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [guestID.uuidString, "guest@import.example", "Guest", stamp, stamp]
                )
            }
            XCTAssertNil(try db.person(guestID)?.companyID)

            _ = try db.updatePerson(guestID, PersonChanges(name: "Guest"), at: t1)
            XCTAssertEqual(
                try db.person(guestID)?.companyID,
                co.id,
                "sync-off re-saving same person name must link unlinked imported person like main"
            )
        }
    }

    func testScenario1ImportedUnlinkedPersonLinksOnMetadataOrSameNameSaveAndDomainResaveAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let stamp = AppDatabase.timestamp(t0)

        enum SaveMode: String, CaseIterable {
            case updateRole
            case saveByEmailRole
            case updateSameName
            case saveByEmailSameName
            case setSpace
        }

        // 1. Saving a meeting-imported unlinked person (role edit, same-name save, or setPersonSpace)
        //    immediately links ONLY that person on Mac 1, matching Mac 2 after sync.
        for mode in SaveMode.allCases {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let server = MemoryItemServer()
            let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
            try store1.activateAccount()
            try store2.activateAccount()

            let reedCo = try db1.createCompany(name: "Reed Co", domains: ["reed.example"], at: t0)
            let space = try db1.createSpace(name: "Work Space", at: t0)
            try server.converge([store1, store2])

            // Plant two pre-existing unlinked participants on reed.example (e.g. imported while sync was off).
            let skyID = AppDatabase.personID(for: "sky@reed.example")
            let otherID = AppDatabase.personID(for: "other@reed.example")
            try db1.writer.writeWithoutAutoPersonReconcile { rawDB in
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [skyID.uuidString, "sky@reed.example", "Sky", stamp, stamp]
                )
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [otherID.uuidString, "other@reed.example", "Other", stamp, stamp]
                )
            }
            XCTAssertNil(try db1.person(skyID)?.companyID)
            XCTAssertNil(try db1.person(otherID)?.companyID)

            switch mode {
            case .updateRole:
                _ = try db1.updatePerson(skyID, PersonChanges(role: "Designer"), at: t1)
            case .saveByEmailRole:
                _ = try db1.savePerson(email: "sky@reed.example", PersonChanges(role: "Designer"), at: t1)
            case .updateSameName:
                _ = try db1.updatePerson(skyID, PersonChanges(name: "Sky"), at: t1)
            case .saveByEmailSameName:
                _ = try db1.savePerson(email: "sky@reed.example", PersonChanges(name: "Sky"), at: t1)
            case .setSpace:
                try db1.setPersonSpace(space.id, person: skyID)
            }

            // Mac 1 must immediately link `sky` to `reedCo` and leave `other` untouched.
            XCTAssertEqual(try db1.person(skyID)?.companyID, reedCo.id, "\(mode.rawValue): Mac 1 must link saved imported person immediately")
            XCTAssertEqual(try db1.person(skyID)?.companyManual, false, "\(mode.rawValue): link must remain automatic")
            XCTAssertNil(try db1.person(otherID)?.companyID, "\(mode.rawValue): saving one person must not touch other unlinked people")

            // After syncing `sky` (and companies), Mac 1 and Mac 2 must match on `sky`'s companyID.
            if let rec = try store1.prepareUpload(kind: ItemSyncKind.person, id: skyID.uuidString) {
                server.records[ItemSyncKey(kind: rec.kind, id: rec.id)] = rec
                try store1.confirmUpload(rec)
                _ = try store2.applyRemote(rec)
            }
            XCTAssertEqual(try db2.person(skyID)?.companyID, reedCo.id, "\(mode.rawValue): Mac 2 must link received person to Reed Co")
            XCTAssertEqual(try db1.person(skyID)?.companyID, try db2.person(skyID)?.companyID, "\(mode.rawValue): Mac 1 and Mac 2 must agree on sky")
        }

        // 2. Re-saving an existing domain on an own-account company links unlinked imported people
        //    from the active account AND unbound people, while leaving foreign-account and manual people untouched.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let server = MemoryItemServer()
            let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
            try store1.activateAccount()
            try store2.activateAccount()

            let reedCo = try db1.createCompany(name: "Reed Co", domains: ["reed.example"], at: t0)
            let manualUnlinked = try db1.savePerson(
                email: "manual@reed.example",
                PersonChanges(name: "Manual Unlinked", company: PersonCompanyChange.none),
                at: t0
            ).person
            try server.converge([store1, store2])

            let activeSkyID = AppDatabase.personID(for: "sky@reed.example")
            let unboundSkyID = AppDatabase.personID(for: "unbound@reed.example")
            let foreignSkyID = AppDatabase.personID(for: "foreign@reed.example")
            try db1.writer.writeWithoutAutoPersonReconcile { rawDB in
                // Active-account imported person (trigger sets accountHash = acct-a).
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [activeSkyID.uuidString, "sky@reed.example", "Sky Active", stamp, stamp]
                )
                // Unbound imported person (accountHash = '').
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [unboundSkyID.uuidString, "unbound@reed.example", "Sky Unbound", stamp, stamp]
                )
                try rawDB.execute(
                    sql: "DELETE FROM syncItems WHERE kind = 'person' AND id = ?",
                    arguments: [unboundSkyID.uuidString]
                )
                // Foreign-account unlinked person (accountHash = 'acct-other').
                try rawDB.execute(
                    sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, ?, ?, ?)",
                    arguments: [foreignSkyID.uuidString, "foreign@reed.example", "Sky Foreign", stamp, stamp]
                )
                try rawDB.execute(
                    sql: "UPDATE syncItems SET accountHash = 'acct-other', dirty = 0, dirtyAt = '' WHERE kind = 'person' AND id = ?",
                    arguments: [foreignSkyID.uuidString]
                )
            }

            _ = try db1.updateCompany(reedCo.id, CompanyChanges(addDomains: ["reed.example"]), at: t1)

            XCTAssertEqual(try db1.person(activeSkyID)?.companyID, reedCo.id, "re-saving existing domain must link active-account unlinked person")
            XCTAssertEqual(try db1.person(unboundSkyID)?.companyID, reedCo.id, "re-saving existing domain must link unbound unlinked person")
            XCTAssertNil(try db1.person(foreignSkyID)?.companyID, "re-saving existing domain must NOT touch foreign-account unlinked person")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: foreignSkyID.uuidString)?.accountHash, "acct-other")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: foreignSkyID.uuidString)?.dirty, false)
            XCTAssertNil(try db1.person(manualUnlinked.id)?.companyID, "manual unlinked person must never be relinked")
            XCTAssertEqual(try db1.person(manualUnlinked.id)?.companyManual, true)

            try server.converge([store1, store2])
            XCTAssertEqual(try db2.person(activeSkyID)?.companyID, reedCo.id)
            XCTAssertEqual(try db2.person(unboundSkyID)?.companyID, reedCo.id)
            XCTAssertNil(try db2.person(foreignSkyID))
            XCTAssertNil(try db2.person(manualUnlinked.id)?.companyID)
            XCTAssertEqual(try server.converge([store1, store2]), 0)
        }
    }

    func testScenario2ForeignEmployeeRoleSaveAfterAccountSwitchMatchesPeerInBothOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        enum EditOrder: String, CaseIterable {
            case renameCompanyFirstThenEditPerson
            case editPersonFirstThenRenameCompany
        }
        enum PersonSavePath: String, CaseIterable {
            case updatePersonRole
            case savePersonByEmailRole
            case setPersonSpace
        }

        let idLowB = UUID(uuidString: "00000000-0000-0000-0000-000000000021")!
        let idHighA = UUID(uuidString: "00000000-0000-0000-0000-000000000022")!

        for order in EditOrder.allCases {
            for path in PersonSavePath.allCases {
                let ctx = "order=\(order.rawValue) path=\(path.rawValue)"
                let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
                let serverA = MemoryItemServer()
                let serverB = MemoryItemServer()

                // Account A: named company CA (larger ID) with reed.example + auto-linked employee sky.
                let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
                try store1A.activateAccount()
                let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0, id: idHighA)
                let sky = try db1.savePerson(email: "sky@reed.example", PersonChanges(name: "Sky A"), at: t0).person
                XCTAssertEqual(sky.companyID, coA.id)
                XCTAssertFalse(sky.companyManual)
                try serverA.push(from: store1A)

                // Account B: named company CB (smaller ID) with reed.example + a space.
                let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
                try store2B.activateAccount()
                let coB = try db2B.createCompany(name: "Reed B", domains: ["reed.example"], at: t0, id: idLowB)
                let spaceB = try db2B.createSpace(name: "Space B", at: t0)
                try serverB.push(from: store2B)

                // Mac 1 switches into Account B and pulls B's cards.
                let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
                try store1B.activateAccount()
                try serverB.converge([store1B, store2B])

                // First verify foreign no-op save on `sky` leaves every table untouched.
                let beforeNoOp = try fullCardDBSnapshot(db1)
                _ = try db1.updatePerson(sky.id, PersonChanges(name: "Sky A"), at: t1)
                _ = try db1.savePerson(email: "sky@reed.example", PersonChanges(name: "Sky A"), at: t1)
                try db1.setPersonSpace(nil, person: sky.id)
                XCTAssertEqual(try fullCardDBSnapshot(db1), beforeNoOp, "\(ctx): foreign no-op save must do nothing")

                func editSky(at time: Date) throws {
                    switch path {
                    case .updatePersonRole:
                        _ = try db1.updatePerson(sky.id, PersonChanges(role: "Lead"), at: time)
                    case .savePersonByEmailRole:
                        _ = try db1.savePerson(email: "sky@reed.example", PersonChanges(role: "Lead"), at: time)
                    case .setPersonSpace:
                        try db1.setPersonSpace(spaceB.id, person: sky.id)
                    }
                }

                switch order {
                case .renameCompanyFirstThenEditPerson:
                    _ = try db1.updateCompany(coA.id, CompanyChanges(name: "Reed A Renamed"), at: t1)
                    try editSky(at: t2)
                    XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 1 must move sky to domain owner CB")
                case .editPersonFirstThenRenameCompany:
                    try editSky(at: t1)
                    XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 1 must immediately move sky to domain owner CB")
                    // Untouched CA must stay in Account A until renamed.
                    XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.company, id: coA.id.uuidString)?.accountHash, "acct-a")
                    try serverB.converge([store1B, store2B])
                    XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 1 sky after first sync")
                    XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 2B sky after first sync")
                    XCTAssertNil(try db2B.company(coA.id), "\(ctx): untouched CA must not leak to B")
                    _ = try db1.updateCompany(coA.id, CompanyChanges(name: "Reed A Renamed"), at: t2)
                }

                try serverB.converge([store1B, store2B])
                XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 1 sky after final sync")
                XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id, "\(ctx): Mac 2B sky after final sync")
                XCTAssertEqual(try db1.company(coB.id)?.domains, ["reed.example"], "\(ctx): Mac 1 CB owns reed.example")
                XCTAssertEqual(try db2B.company(coB.id)?.domains, ["reed.example"], "\(ctx): Mac 2B CB owns reed.example")
                XCTAssertEqual(try db1.company(coA.id)?.domains, [], "\(ctx): Mac 1 CA loses reed.example")
                XCTAssertEqual(try db2B.company(coA.id)?.domains, [], "\(ctx): Mac 2B CA loses reed.example")
                XCTAssertEqual(try serverB.converge([store1B, store2B]), 0, "\(ctx): quiescence")
            }
        }
    }

    func testManualCompanyLinkNeverRecalculatedOnPersonSaveOrDomainResave() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let serverA = MemoryItemServer()
        let serverB = MemoryItemServer()

        let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
        let store2A = ItemSyncStore(database: db2, writer: "mac-2a", accountHash: "acct-a", enabled: true)
        try store1A.activateAccount()
        try store2A.activateAccount()

        let reedA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
        let otherA = try db1.createCompany(name: "Other A", at: t0)
        let spaceA = try db1.createSpace(name: "Space A", at: t0)
        let pinnedOther = try db1.savePerson(
            email: "pinned@reed.example",
            PersonChanges(name: "Pinned Other", company: .id(otherA.id)),
            at: t0
        ).person
        let pinnedNone = try db1.savePerson(
            email: "none@reed.example",
            PersonChanges(name: "Pinned None", company: PersonCompanyChange.none),
            at: t0
        ).person
        try serverA.converge([store1A, store2A])

        // Own account: metadata edits, same-name save, space change, and domain re-save never alter manual links.
        _ = try db1.updatePerson(pinnedOther.id, PersonChanges(role: "Advisor", about: "Kept"), at: t1)
        _ = try db1.savePerson(email: "pinned@reed.example", PersonChanges(name: "Pinned Other"), at: t1)
        try db1.setPersonSpace(spaceA.id, person: pinnedOther.id)
        _ = try db1.updatePerson(pinnedNone.id, PersonChanges(role: "Independent"), at: t1)
        _ = try db1.savePerson(email: "none@reed.example", PersonChanges(name: "Pinned None"), at: t1)
        _ = try db1.updateCompany(reedA.id, CompanyChanges(addDomains: ["reed.example"]), at: t1)

        try serverA.converge([store1A, store2A])
        for db in [db1, db2] {
            XCTAssertEqual(try db.person(pinnedOther.id)?.companyID, otherA.id)
            XCTAssertEqual(try db.person(pinnedOther.id)?.companyManual, true)
            XCTAssertNil(try db.person(pinnedNone.id)?.companyID)
            XCTAssertEqual(try db.person(pinnedNone.id)?.companyManual, true)
        }

        // After account switch into B (where CB owns reed.example): editing manual people keeps their manual links.
        let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
        try store2B.activateAccount()
        _ = try db2B.createCompany(name: "Reed B", domains: ["reed.example"], at: t0)
        try serverB.push(from: store2B)

        let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
        try store1B.activateAccount()
        try serverB.converge([store1B, store2B])

        _ = try db1.updatePerson(pinnedOther.id, PersonChanges(role: "Advisor B"), at: t1.addingTimeInterval(10))
        _ = try db1.updatePerson(pinnedNone.id, PersonChanges(role: "Independent B"), at: t1.addingTimeInterval(10))
        try serverB.converge([store1B, store2B])
        for db in [db1, db2B] {
            XCTAssertEqual(try db.person(pinnedOther.id)?.companyID, otherA.id)
            XCTAssertEqual(try db.person(pinnedOther.id)?.companyManual, true)
            XCTAssertNil(try db.person(pinnedNone.id)?.companyID)
            XCTAssertEqual(try db.person(pinnedNone.id)?.companyManual, true)
        }
        XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
    }

    func testDeleteLabelDeleteSpaceAndForeignTargetMergeMatchPeerAcrossAccountSwitch() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        // 1. deleteLabel on a label held by a foreign auto-linked person rebounds that person and moves them to B's domain owner.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let lbl = try db1.createLabel(name: "Temp Label", at: t0)
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
            let sky = try db1.savePerson(
                email: "sky@reed.example",
                PersonChanges(name: "Sky", label: .id(lbl.id)),
                at: t0
            ).person
            XCTAssertEqual(sky.companyID, coA.id)
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let coB = try db2B.createCompany(name: "Reed B", domains: ["reed.example"], at: t0)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])

            try db1.deleteLabel(lbl.id)
            XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "deleteLabel must recalculate rebound person's company link on Mac 1")
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id)
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }

        // 2. deleteSpace on a space held by a foreign auto-linked person rebounds that person and moves them to B's domain owner.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let sp = try db1.createSpace(name: "Temp Space", at: t0)
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0)
            let sky = try db1.savePerson(
                email: "sky@reed.example",
                PersonChanges(name: "Sky", space: .id(sp.id)),
                at: t0
            ).person
            XCTAssertEqual(sky.companyID, coA.id)
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let coB = try db2B.createCompany(name: "Reed B", domains: ["reed.example"], at: t0)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])

            try db1.deleteSpace(sp.id)
            XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "deleteSpace must recalculate rebound person's company link on Mac 1")
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id)
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }

        // 3. mergeCompanies into a foreign company (intoA) that owns a domain shared with B's auto company
        //    rebinds intoA to B and immediately moves B's employee to intoA and prunes B's auto company,
        //    matching Mac 2B while leaving untouched Account A employee of intoA isolated.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let intoA = try db1.createCompany(name: "Into A", domains: ["alpha.example"], at: t0)
            let fromA = try db1.createCompany(name: "From A", domains: ["beta.example"], at: t0)
            let empIntoA = try db1.savePerson(email: "ann@alpha.example", PersonChanges(name: "Ann A", about: "Secret A"), at: t0).person
            let empFromA = try db1.savePerson(email: "ben@beta.example", PersonChanges(name: "Ben A"), at: t0).person
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let empB = try db2B.savePerson(email: "bob@alpha.example", PersonChanges(name: "Bob B"), at: t0).person
            let autoBID = try XCTUnwrap(empB.companyID)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(empB.id)?.companyID, autoBID)

            _ = try db1.mergeCompanies(into: intoA.id, from: fromA.id, at: t1)
            XCTAssertEqual(try db1.person(empB.id)?.companyID, intoA.id, "merging into rebound foreign company must move B employee to intoA on Mac 1")
            XCTAssertNil(try db1.company(autoBID), "empty B auto company must be pruned on Mac 1")
            XCTAssertEqual(try db1.person(empFromA.id)?.companyID, intoA.id)
            // Untouched Account A employee of intoA must stay isolated.
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: empIntoA.id.uuidString)?.accountHash, "acct-a")
            XCTAssertEqual(try db1.syncItemState(kind: ItemSyncKind.person, id: empIntoA.id.uuidString)?.dirty, false)

            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(empB.id)?.companyID, intoA.id)
            XCTAssertNil(try db2B.company(autoBID))
            XCTAssertEqual(try db2B.person(empFromA.id)?.companyID, intoA.id)
            XCTAssertNil(try db2B.person(empIntoA.id), "untouched Account A employee must not leak to B")
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }
    }

    @MainActor
    func testBlocker1RealMeetingImportAndReceiverUnlinkedPeerEditConverge() async throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // Part A: Real SyncMeetingTransfer export/import onto Mac 1 with company Jade on both Macs,
        // sync, then Mac 2 edits participant's role and syncs.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let srcDB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let server = MemoryItemServer()
            let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
            try store1.activateAccount()
            try store2.activateAccount()

            let jade = try db1.createCompany(name: "Jade", domains: ["jade.example"], at: t0)
            try server.converge([store1, store2])
            XCTAssertEqual(try db2.company(jade.id)?.domains, ["jade.example"])

            // Export a real meeting package containing new participant sky@jade.example.
            let plaud = try PlaudRecording(id: "plaud-blocker1", name: "Jade Intro", start: t0, duration: 60)
            let savedNote = try XCTUnwrap(try srcDB.save(recording: plaud, transcript: "00:00 A: Hello"))
            let evt = peopleEvent(
                "cal-blocker1",
                t0,
                title: "Jade Intro",
                participants: [person("sky@jade.example", "Sky")],
                owner: ["owner@own.example"]
            )
            try await srcDB.link(noteID: savedNote.id, to: evt)
            let srcTransfer = SyncMeetingTransfer(database: srcDB, store: nil)
            let pkg = try await srcTransfer.exportPackage(noteID: savedNote.id, writer: "mac-src", revision: 1)

            // Import into Mac 1 and converge Mac 1 <-> Mac 2.
            let transfer1 = SyncMeetingTransfer(database: db1, store: nil)
            let imported = try await transfer1.importPackage(pkg, accountHash: "acct-a", localWriter: "mac-1", now: t1)
            XCTAssertEqual(imported, .applied(noteID: savedNote.id))
            try server.converge([store1, store2])

            let skyID = AppDatabase.personID(for: "sky@jade.example")
            XCTAssertEqual(try db1.person(skyID)?.companyID, jade.id, "Mac 1 links imported participant on active-account domain")
            XCTAssertEqual(try db2.person(skyID)?.companyID, jade.id, "Mac 2 links synced participant on active-account domain")

            // On Mac 2, edit sky's role and converge again.
            _ = try db2.updatePerson(skyID, PersonChanges(role: "Lead"), at: t2)
            try server.converge([store1, store2])

            XCTAssertEqual(try db2.person(skyID)?.companyID, jade.id, "Mac 2 must link sky to Jade")
            XCTAssertEqual(try db1.person(skyID)?.companyID, jade.id, "Mac 1 must link sky to Jade")
            XCTAssertEqual(try server.converge([store1, store2]), 0)
        }

        // Part B: Receiver (Mac 1) already has an unlinked person card while Jade owns jade.example;
        // Mac 2 edits role and uploads (keeping server companyID = nil); Mac 1 receives via applyRemote.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let server = MemoryItemServer()
            let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
            try store1.activateAccount()
            try store2.activateAccount()

            let jade = try db1.createCompany(name: "Jade", domains: ["jade.example"], at: t0)
            let skyID = AppDatabase.personID(for: "sky2@jade.example")
            let stamp = AppDatabase.timestamp(t0)
            var initialPerson = ItemRecord(kind: ItemSyncKind.person, id: skyID.uuidString, version: ItemSyncVersion(revision: 1, writer: "mac-1"))
            initialPerson.setField("email", value: .string("sky2@jade.example"), at: 1000, writer: "mac-1")
            initialPerson.setField("name", value: .string("Sky Two"), at: 1000, writer: "mac-1")
            initialPerson.setField("companyID", value: .null, at: 1000, writer: "mac-1")
            initialPerson.setField("companyManual", value: .bool(false), at: 1000, writer: "mac-1")
            initialPerson.setField("createdAt", value: .string(stamp), at: 1000, writer: "mac-1")
            server.records[ItemSyncKey(kind: ItemSyncKind.person, id: skyID.uuidString)] = initialPerson
            try server.converge([store1, store2])
            // Force Mac 1's local row to unlinked (pre-existing unlinked card on receiver)
            // while acceptedSnapshot still has companyID = null.
            try db1.writer.writeWithoutAutoPersonReconcile { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                try rawDB.execute(sql: "UPDATE people SET companyID = NULL WHERE id = ?", arguments: [skyID.uuidString])
            }
            XCTAssertNil(try db1.person(skyID)?.companyID)

            // Mac 2 edits role -> uploads record whose companyID is still null from acceptedSnapshot.
            _ = try db2.updatePerson(skyID, PersonChanges(role: "Architect"), at: t1)
            try server.converge([store1, store2])

            XCTAssertEqual(try db2.person(skyID)?.companyID, jade.id)
            XCTAssertEqual(try db1.person(skyID)?.companyID, jade.id, "Receiver fast path must not skip non-manual reconciliation when companyID is stale nil")
            XCTAssertEqual(try server.converge([store1, store2]), 0)
        }

        // Part C: Meeting import while sync is OFF keeps legacy behavior (does not link or create syncItems).
        do {
            let dbOff = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let srcDB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            _ = try dbOff.createCompany(name: "Jade Off", domains: ["jade.example"], at: t0)
            let plaud = try PlaudRecording(id: "plaud-off", name: "Jade Off", start: t0, duration: 60)
            let savedNote = try XCTUnwrap(try srcDB.save(recording: plaud, transcript: "00:00 A: Hello"))
            let evt = peopleEvent(
                "cal-off",
                t0,
                title: "Jade Off",
                participants: [person("skyoff@jade.example", "Sky Off")],
                owner: ["owner@own.example"]
            )
            try await srcDB.link(noteID: savedNote.id, to: evt)
            let pkg = try await SyncMeetingTransfer(database: srcDB, store: nil).exportPackage(noteID: savedNote.id, writer: "mac-src", revision: 1)
            _ = try await SyncMeetingTransfer(database: dbOff, store: nil).importPackage(pkg, now: t1)
            let skyOffID = AppDatabase.personID(for: "skyoff@jade.example")
            XCTAssertNil(try dbOff.person(skyOffID)?.companyID, "Sync-OFF import must keep legacy main behavior")
            XCTAssertEqual(try syncItemsRowCount(in: dbOff), 0)
        }
    }

    @MainActor
    func testBlocker2DeleteSpaceRestorablyAndUndoAcrossAccountSwitchConverge() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        let idLowB = UUID(uuidString: "00000000-0000-0000-0000-000000000031")!
        let idHighA = UUID(uuidString: "00000000-0000-0000-0000-000000000032")!

        // Part A: Exact Blocker 2 — deleteSpaceRestorably after account switch + rename company A.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let spaceA = try db1.createSpace(name: "Space A", at: t0)
            let coA = try db1.createCompany(name: "Reed A", domains: ["reed.example"], at: t0, id: idHighA)
            let sky = try db1.savePerson(
                email: "sky@reed.example",
                PersonChanges(name: "Sky A", space: .id(spaceA.id)),
                at: t0
            ).person
            XCTAssertEqual(sky.companyID, coA.id)
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let coB = try db2B.createCompany(name: "Reed B", domains: ["reed.example"], at: t0, id: idLowB)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])
            _ = try db1.updateCompany(coA.id, CompanyChanges(name: "Reed A Renamed"), at: t1)
            try serverB.converge([store1B, store2B])

            // UI path: deleteSpaceRestorably
            let restore = try db1.deleteSpaceRestorably(spaceA.id)
            XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id, "deleteSpaceRestorably must immediately reconcile sky to domain winner Reed B")
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id)
            XCTAssertEqual(try db1.person(sky.id)?.companyID, try db2B.person(sky.id)?.companyID)
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)

            // Undo restore also keeps both Macs converged and restores spaceID cleanly.
            try restore()
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db1.person(sky.id)?.companyID, coB.id)
            XCTAssertEqual(try db2B.person(sky.id)?.companyID, coB.id)
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }

        // Part B: deleteSpaceRestorably prunes empty foreign auto company left behind when its sole employee moves.
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let spaceA = try db1.createSpace(name: "Auto Space A", at: t0)
            let solo = try db1.savePerson(
                email: "solo@autoprune.example",
                PersonChanges(name: "Solo", space: .id(spaceA.id)),
                at: t0
            ).person
            let autoCoA = try XCTUnwrap(solo.companyID)
            XCTAssertTrue(try XCTUnwrap(db1.company(autoCoA)).auto)
            try serverA.push(from: store1A)

            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let coB = try db2B.createCompany(name: "AutoPrune B", domains: ["autoprune.example"], at: t0)
            try serverB.push(from: store2B)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])

            _ = try db1.deleteSpaceRestorably(spaceA.id)
            XCTAssertEqual(try db1.person(solo.id)?.companyID, coB.id, "deleteSpaceRestorably must move solo to coB")
            XCTAssertNil(try db1.company(autoCoA), "deleteSpaceRestorably must prune empty foreign auto company")
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(solo.id)?.companyID, coB.id)
            XCTAssertNil(try db2B.company(autoCoA))
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }

        // Part C: Undo restore executed AFTER switching accounts rebounds restored person, reconciles company, and prunes empty foreign auto company.
        do {
            let clock = ClockBox(t0)
            let db1 = try AppDatabase(url: nil, syncClock: { clock.now }, itemSyncEnabled: true)
            let db2B = try AppDatabase(url: nil, syncClock: { clock.now }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let serverB = MemoryItemServer()

            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let spaceA = try db1.createSpace(name: "Undo Space A", at: t0)
            let solo = try db1.savePerson(
                email: "undo@autoundo.example",
                PersonChanges(name: "Undo Solo", space: .id(spaceA.id)),
                at: t0
            ).person
            let autoCoA = try XCTUnwrap(solo.companyID)
            try serverA.push(from: store1A)

            // Delete space while still in Account A, then push A so solo stays in Account A (still on autoCoA).
            clock.now = t1
            let restore = try db1.deleteSpaceRestorably(spaceA.id)
            try serverA.push(from: store1A)
            XCTAssertEqual(try db1.person(solo.id)?.companyID, autoCoA)

            // Account B has a named company on autoundo.example.
            let store2B = ItemSyncStore(database: db2B, writer: "mac-2b", accountHash: "acct-b", enabled: true)
            try store2B.activateAccount()
            let coB = try db2B.createCompany(name: "Undo B", domains: ["autoundo.example"], at: t0)
            try serverB.push(from: store2B)

            // Mac 1 switches to Account B and performs Undo restore.
            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()
            try serverB.converge([store1B, store2B])
            clock.now = t2
            try restore()

            XCTAssertEqual(try db1.person(solo.id)?.companyID, coB.id, "Undo restore after account switch must reconcile solo to coB")
            XCTAssertNil(try db1.company(autoCoA), "Undo restore after account switch must prune empty foreign auto company")
            try serverB.converge([store1B, store2B])
            XCTAssertEqual(try db2B.person(solo.id)?.companyID, coB.id)
            XCTAssertNil(try db2B.company(autoCoA))
            XCTAssertEqual(try serverB.converge([store1B, store2B]), 0)
        }
    }

    func testDeleteLabelSpaceAndBatchReceivePerformance4000People300Companies() throws {
        let now = calendarDate("2026-11-18T14:00:00Z")
        let stamp = AppDatabase.timestamp(now)

        func buildPopulatedDB(withLabel: Bool, withSpace: Bool) throws -> (db: AppDatabase, store: ItemSyncStore, labelID: UUID?, spaceID: UUID?, companyIDs: [String]) {
            let db = try AppDatabase(url: nil, syncClock: { now }, itemSyncEnabled: true)
            let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
            try store.activateAccount()
            let lbl = withLabel ? try db.createLabel(name: "Perf Label", at: now) : nil
            let sp = withSpace ? try db.createSpace(name: "Perf Space", at: now) : nil

            var companyIDs: [String] = []
            companyIDs.reserveCapacity(300)
            try db.writer.writeWithoutAutoPersonReconcile { rawDB in
                try rawDB.execute(sql: "INSERT OR REPLACE INTO syncState(key, value) VALUES (?, ?)", arguments: [AppDatabase.syncItemsApplyingKey, Data([1])])
                defer { try? rawDB.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [AppDatabase.syncItemsApplyingKey]) }
                for c in 0..<300 {
                    let cid = UUID().uuidString
                    companyIDs.append(cid)
                    let dom = "pco\(c).example"
                    try rawDB.execute(sql: "INSERT INTO companies(id, name, description, auto, createdAt, updatedAt) VALUES (?, ?, '', 0, ?, ?)", arguments: [cid, "PerfCo \(c)", stamp, stamp])
                    try rawDB.execute(sql: "INSERT INTO companyDomains(domain, companyID) VALUES (?, ?)", arguments: [dom, cid])
                    try rawDB.execute(sql: "INSERT INTO syncCompanyDomainClaims(domain, companyID, position) VALUES (?, ?, 0)", arguments: [dom, cid])
                    try rawDB.execute(sql: "INSERT INTO syncItems(kind, id, accountHash, serverRevision, serverWriter, dirty, dirtyAt, fieldStamps, updatedAt) VALUES ('company', ?, 'acct-1', 1, 'mac-a', 0, '', '{}', ?)", arguments: [cid, stamp])
                }
                for p in 0..<4000 {
                    let domIdx = p % 300
                    let email = "p\(p)@pco\(domIdx).example"
                    let pid = AppDatabase.personID(for: email).uuidString
                    let cid = companyIDs[domIdx]
                    try rawDB.execute(sql: "INSERT INTO people(id, email, name, companyID, companyManual, labelID, createdAt, updatedAt) VALUES (?, ?, ?, ?, 0, ?, ?, ?)", arguments: [pid, email, "P \(p)", cid, lbl?.id.uuidString, stamp, stamp])
                    if let sp {
                        try rawDB.execute(sql: "INSERT INTO personSpaces(personID, spaceID) VALUES (?, ?)", arguments: [pid, sp.id.uuidString])
                    }
                    try rawDB.execute(sql: "INSERT INTO syncItems(kind, id, accountHash, serverRevision, serverWriter, dirty, dirtyAt, fieldStamps, updatedAt) VALUES ('person', ?, 'acct-1', 1, 'mac-a', 0, '', '{}', ?)", arguments: [pid, stamp])
                }
            }
            return (db, store, lbl?.id, sp?.id, companyIDs)
        }

        func elapsedMS(_ block: () throws -> Void) rethrows -> Double {
            let start = ContinuousClock.now
            try block()
            let dur = ContinuousClock.now - start
            return Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
        }

        let lblSetup = try buildPopulatedDB(withLabel: true, withSpace: false)
        let deleteLabelMS = try elapsedMS { try lblSetup.db.deleteLabel(lblSetup.labelID!) }

        let spSetup = try buildPopulatedDB(withLabel: false, withSpace: true)
        let deleteSpaceMS = try elapsedMS { try spSetup.db.deleteSpace(spSetup.spaceID!) }

        let spRestSetup = try buildPopulatedDB(withLabel: false, withSpace: true)
        let deleteSpaceRestorablyMS = try elapsedMS { _ = try spRestSetup.db.deleteSpaceRestorably(spRestSetup.spaceID!) }

        // Large batch person receive: 1,000 existing people metadata edits + 1,000 fresh people against 300 companies
        // (both single `applyRemote` loop and transactional `applyRemoteBatch`).
        func buildBatches(companyIDs: [String]) -> (edits: [ItemRecord], fresh: [ItemRecord]) {
            var editBatch: [ItemRecord] = []
            editBatch.reserveCapacity(1000)
            for p in 0..<1000 {
                let domIdx = p % 300
                let email = "p\(p)@pco\(domIdx).example"
                let pid = AppDatabase.personID(for: email).uuidString
                var rec = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: 2, writer: "mac-b"))
                rec.setField("email", value: .string(email), at: 2000, writer: "mac-b")
                rec.setField("name", value: .string("P \(p)"), at: 2000, writer: "mac-b")
                rec.setField("role", value: .string("Updated Role"), at: 2000, writer: "mac-b")
                rec.setField("companyID", value: .string(companyIDs[domIdx]), at: 2000, writer: "mac-b")
                rec.setField("companyManual", value: .bool(false), at: 2000, writer: "mac-b")
                rec.setField("createdAt", value: .string(stamp), at: 1000, writer: "mac-a")
                editBatch.append(rec)
            }
            var freshBatch: [ItemRecord] = []
            freshBatch.reserveCapacity(1000)
            for p in 0..<1000 {
                let domIdx = p % 300
                let email = "fresh\(p)@pco\(domIdx).example"
                let pid = AppDatabase.personID(for: email).uuidString
                var rec = ItemRecord(kind: ItemSyncKind.person, id: pid, version: ItemSyncVersion(revision: 1, writer: "mac-b"))
                rec.setField("email", value: .string(email), at: 2000, writer: "mac-b")
                rec.setField("name", value: .string("Fresh \(p)"), at: 2000, writer: "mac-b")
                rec.setField("companyID", value: .string(companyIDs[domIdx]), at: 2000, writer: "mac-b")
                rec.setField("companyManual", value: .bool(false), at: 2000, writer: "mac-b")
                rec.setField("createdAt", value: .string(stamp), at: 2000, writer: "mac-b")
                freshBatch.append(rec)
            }
            return (editBatch, freshBatch)
        }

        let singleSetup = try buildPopulatedDB(withLabel: false, withSpace: false)
        let singleBatches = buildBatches(companyIDs: singleSetup.companyIDs)
        let recvEditSingleMS = try elapsedMS {
            for rec in singleBatches.edits { _ = try singleSetup.store.applyRemote(rec) }
        }
        let recvFreshSingleMS = try elapsedMS {
            for rec in singleBatches.fresh { _ = try singleSetup.store.applyRemote(rec) }
        }

        let batchSetup = try buildPopulatedDB(withLabel: false, withSpace: false)
        let batchBatches = buildBatches(companyIDs: batchSetup.companyIDs)
        let recvEditBatchMS = try elapsedMS { _ = try batchSetup.store.applyRemoteBatch(batchBatches.edits) }
        let recvFreshBatchMS = try elapsedMS { _ = try batchSetup.store.applyRemoteBatch(batchBatches.fresh) }

        print(String(
            format: "PERF_BENCH_4000P_300C deleteLabel=%.1fms deleteSpace=%.1fms deleteSpaceRestorably=%.1fms recvEdit1000Single=%.1fms recvFresh1000Single=%.1fms recvEdit1000Batch=%.1fms recvFresh1000Batch=%.1fms",
            deleteLabelMS, deleteSpaceMS, deleteSpaceRestorablyMS, recvEditSingleMS, recvFreshSingleMS, recvEditBatchMS, recvFreshBatchMS
        ))
        XCTAssertGreaterThan(deleteLabelMS, 0)
        XCTAssertGreaterThan(deleteSpaceMS, 0)
        XCTAssertGreaterThan(deleteSpaceRestorablyMS, 0)
    }

    @MainActor
    func testManualNameConfirmationWithMatchingValueWinsOverEarlierPeerEditInAllFourVariants() async throws {
        enum NameSource: String, CaseIterable {
            case calendar
            case itemSync
        }
        enum SavePath: String, CaseIterable {
            case windowWithOriginalName
            case directAPIUpdate
            case directAPISave
        }

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let reconcileContext = ReconcileContext(
            now: t1,
            timeZone: .gmt,
            firstLaunch: t0.addingTimeInterval(-86_400),
            lastReconcile: nil,
            startup: false,
            disabledIDs: []
        )

        for source in NameSource.allCases {
            for savePath in SavePath.allCases {
                let ctx = "source=\(source.rawValue) savePath=\(savePath.rawValue)"
                let clock1 = ClockBox(t0)
                let clock2 = ClockBox(t0)
                let db1 = try AppDatabase(url: nil, syncClock: { clock1.now }, itemSyncEnabled: true)
                let db2 = try AppDatabase(url: nil, syncClock: { clock2.now }, itemSyncEnabled: true)
                let server = MemoryItemServer()
                let store1 = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
                let store2 = ItemSyncStore(database: db2, writer: "mac-2", accountHash: "acct-a", enabled: true)
                try store1.activateAccount()
                try store2.activateAccount()

                let email = "confirm-\(source.rawValue)-\(savePath.rawValue)@reed.example"
                let initialName = (source == .calendar) ? "" : "Old"
                let created = try db1.savePerson(email: email, PersonChanges(name: initialName), at: t0).person
                try server.converge([store1, store2])
                XCTAssertEqual(try db1.person(created.id)?.name, initialName, ctx)
                XCTAssertEqual(try db2.person(created.id)?.name, initialName, ctx)

                // Step 2: While editor on Mac 1 is open with `initialName`, an external write sets "Sky" at t1.
                clock1.now = t1
                switch source {
                case .calendar:
                    let evt = peopleEvent(
                        "cal-confirm-\(savePath.rawValue)",
                        t1,
                        participants: [person(email, "Sky")],
                        owner: ["owner@own.example"]
                    )
                    _ = try await MeetingReconciler(source: MeetingTestSource([evt]), database: db1).reconcile(reconcileContext)
                case .itemSync:
                    // A third peer sends "Sky" at t1 and Mac 1 pulls it (while Mac 2 has not pulled it yet).
                    let db3 = try AppDatabase(url: nil, syncClock: { t1 }, itemSyncEnabled: true)
                    let store3 = ItemSyncStore(database: db3, writer: "mac-3", accountHash: "acct-a", enabled: true)
                    try store3.activateAccount()
                    try server.pull(into: store3)
                    _ = try db3.updatePerson(created.id, PersonChanges(name: "Sky"), at: t1)
                    try server.push(from: store3)
                    try server.pull(into: store1)
                }
                XCTAssertEqual(try db1.person(created.id)?.name, "Sky", "\(ctx): precondition Mac 1 already has Sky")

                // Step 3: On Mac 2, name is edited to "River" at t2 and pushed to the server (not yet pulled by Mac 1).
                clock2.now = t2
                _ = try db2.updatePerson(created.id, PersonChanges(name: "River"), at: t2)
                try server.push(from: store2)

                // Step 4: On Mac 1 before pull, user manually saves "Sky" at t3 > t2 (window or direct API).
                clock1.now = t3
                switch savePath {
                case .windowWithOriginalName:
                    _ = try db1.updatePerson(created.id, PersonChanges(name: "Sky"), originalName: initialName, at: t3)
                case .directAPIUpdate:
                    _ = try db1.updatePerson(created.id, PersonChanges(name: "Sky"), at: t3)
                case .directAPISave:
                    _ = try db1.savePerson(email: email, PersonChanges(name: "Sky"), at: t3)
                }

                // Step 5: Sync both Macs. Later manual confirmation "Sky" (t3) must beat earlier "River" (t2) on both Macs.
                try server.converge([store1, store2])
                XCTAssertEqual(try db1.person(created.id)?.name, "Sky", "\(ctx): Mac 1 must keep manually confirmed Sky over earlier River")
                XCTAssertEqual(try db2.person(created.id)?.name, "Sky", "\(ctx): Mac 2 must receive manually confirmed Sky over earlier River")
                XCTAssertEqual(try server.converge([store1, store2]), 0, "\(ctx): quiescence")
            }
        }

        // Foreign-account same-name save without real changes must still do nothing (both window and direct API).
        do {
            let db1 = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let serverA = MemoryItemServer()
            let store1A = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-a", enabled: true)
            try store1A.activateAccount()
            let foreignPerson = try db1.savePerson(email: "foreign@reed.example", PersonChanges(name: "Sky"), at: t0).person
            try serverA.push(from: store1A)

            let store1B = ItemSyncStore(database: db1, writer: "mac-1", accountHash: "acct-b", enabled: true)
            try store1B.activateAccount()

            let before = try fullCardDBSnapshot(db1)
            _ = try db1.updatePerson(foreignPerson.id, PersonChanges(name: "Sky"), originalName: "Old", at: t3)
            _ = try db1.updatePerson(foreignPerson.id, PersonChanges(name: "Sky"), at: t3)
            _ = try db1.savePerson(email: foreignPerson.email, PersonChanges(name: "Sky"), at: t3)
            let after = try fullCardDBSnapshot(db1)
            XCTAssertEqual(after, before, "Unchanged same-name save on a foreign-account card must leave all tables identical")
        }
    }
}

private final class ClockBox: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}
