import CloudKit
import Foundation
import GRDB
import XCTest
import SinceCore
@testable import SinceAnalysis
@testable import SinceMeetings
@testable import SinceKit

/// End-to-end tests for `Item` sync through Project 1's single `CloudSyncService` / `CloudSyncTransport`
/// in the `content` zone (U1, U3, U7, U13, U15, U16; AC1-AC5), using strictly fictional data.
@MainActor final class CloudSyncItemEngineTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: "cloud-sync-items-\(UUID().uuidString)")
    private let baseTime = Date(timeIntervalSince1970: 1_798_700_000)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - Helpers

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) { self.current = start }
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    private final class LockedLogs: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [CloudSyncLogEvent] = []
        func append(_ event: CloudSyncLogEvent) { lock.withLock { events.append(event) } }
        var all: [CloudSyncLogEvent] { lock.withLock { events } }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.withLock {
                if claimed { return false }
                claimed = true
                return true
            }
        }
    }

    private struct ItemMacRig {
        let dir: URL
        let dbURL: URL
        let db: AppDatabase
        let clock: TestClock
    }

    private func makeMac(_ name: String, clock: TestClock? = nil, itemSyncEnabled: Bool = true) throws -> ItemMacRig {
        let effectiveClock = clock ?? TestClock(baseTime)
        let dir = root.appending(path: name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appending(path: "since.sqlite")
        let db = try AppDatabase(url: dbURL, syncClock: { effectiveClock.now }, itemSyncEnabled: itemSyncEnabled)
        return ItemMacRig(dir: dir, dbURL: dbURL, db: db, clock: effectiveClock)
    }

    private func reopenMac(_ rig: ItemMacRig, itemSyncEnabled: Bool = true) throws -> AppDatabase {
        try AppDatabase(url: rig.dbURL, syncClock: { rig.clock.now }, itemSyncEnabled: itemSyncEnabled)
    }

    private func makeService(
        db: AppDatabase,
        transport: FakeCloudTransport,
        clock: TestClock,
        recordingStore: @escaping @Sendable () async -> MeetingStore? = { nil },
        expectsRecordingStore: Bool = false,
        receivedMeetingEditsEnabled: Bool = ItemSync.enabled,
        itemSyncEnabled: Bool = true,
        supportedItemFormat: Int = SyncItemFormat.current,
        itemTypingPauseSeconds: Double = 10.0,
        quotaRetrySeconds: Double = 3600.0,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        logs: LockedLogs? = nil
    ) -> CloudSyncService {
        CloudSyncService(
            database: db,
            recordingStore: recordingStore,
            expectsRecordingStore: expectsRecordingStore,
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.1,
            quotaRetrySeconds: quotaRetrySeconds,
            supportedItemFormat: supportedItemFormat,
            receivedMeetingEditsEnabled: receivedMeetingEditsEnabled,
            itemSyncEnabled: itemSyncEnabled,
            itemTypingPauseSeconds: itemTypingPauseSeconds,
            now: { clock.now },
            sleep: sleep,
            log: { event in logs?.append(event) }
        )
    }

    // MARK: - AC1: Lost response, retry, duplicate delivery, and restart

    func testAC1LostResponseRetryDuplicateDeliveryAndRestartPreserveEditsWithoutCopies() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("ac1-a", clock: clock)
        let macB = try makeMac("ac1-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        // Start both Macs so they share the naming key.
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Create a person on Mac A and simulate a LOST response on its first person upload (rev 1):
        // the server commits rev 1, but transportA throws serverResponseLost before returning .saved.
        let maya = try macA.db.savePerson(
            email: "maya.sato@example.com",
            PersonChanges(name: "Maya Sato", role: "Staff Designer"),
            at: clock.now
        ).person
        let lostPersonOnce = LockedFlag()
        await transportA.setSaveItemHook { outgoing in
            if outgoing.metadata.kind == ItemSyncKind.person && lostPersonOnce.claim() {
                await transportA.loseNextItemSaveResponse(count: 1)
            }
        }

        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await transportA.setSaveItemHook(nil)

        // Pending upload is still durably recorded in SQLite because response was lost.
        let stateAfterLoss = try XCTUnwrap(try macA.db.syncItemState(kind: ItemSyncKind.person, id: maya.id.uuidString))
        XCTAssertNotNil(stateAfterLoss.baseline?.pendingUpload, "Lost response must retain pendingUpload durably")

        // While offline before recovery, user edits Maya's `about` on Mac A AND Mac B concurrently
        // fetches rev 1 and edits `role` -> uploads rev 2.
        clock.advance(by: 5)
        try macA.db.updatePerson(maya.id, PersonChanges(about: "Leads design systems"), at: clock.now)

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(maya.id)?.name, "Maya Sato")
        clock.advance(by: 5)
        try macB.db.updatePerson(maya.id, PersonChanges(role: "Principal Designer"), at: clock.now)
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        // Simulate full app restart on Mac A (stop old service, reopen SQLite, new service & transport).
        await serviceA.setEnabled(false)
        await serviceA.waitForIdle()
        let reopenedDB = try reopenMac(macA)
        let restartedTransportA = FakeCloudTransport(server: server, clientID: "mac-a-restarted")
        let restartedServiceA = makeService(db: reopenedDB, transport: restartedTransportA, clock: clock)

        // Upload-first recovery (`.localChange` skips fetch -> hits `.conflict` with Mac B's rev 2,
        // recognizes Mac A's lost rev 1 via incorporatedVersions, merges Mac A's post-loss `about` edit,
        // and publishes rev 3 cleanly).
        await restartedServiceA.setEnabled(true, trigger: .localChange)
        await restartedServiceA.waitForIdle()

        // Sync Mac B and verify full convergence with zero duplicates.
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        // Replay full fetch twice on both Macs (duplicate delivery must be a complete no-op).
        await restartedServiceA.syncNow(trigger: .poll)
        await restartedServiceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let peopleA = try reopenedDB.people()
        let peopleB = try macB.db.people()
        XCTAssertEqual(peopleA.count, 1, "Lost response, retry, and restart must never create duplicate people")
        XCTAssertEqual(peopleB.count, 1, "Mac B must have exactly one person row")

        let finalA = try XCTUnwrap(try reopenedDB.person(maya.id))
        let finalB = try XCTUnwrap(try macB.db.person(maya.id))
        XCTAssertEqual(finalA.name, "Maya Sato")
        XCTAssertEqual(finalA.role, "Principal Designer")
        XCTAssertEqual(finalA.about, "Leads design systems")
        XCTAssertEqual(finalB.name, finalA.name)
        XCTAssertEqual(finalB.role, finalA.role)
        XCTAssertEqual(finalB.about, finalA.about)

        // Verify server holds exactly one person Item record (plus naming key and auto-company).
        let serverPersonItems = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        XCTAssertEqual(serverPersonItems.count, 1, "Server must hold exactly one person record")

        // Verify an additional unchanged pass uploads nothing (U16).
        let savesBefore = await restartedTransportA.saveItemCalls.count
        await restartedServiceA.syncNow(trigger: .poll)
        await restartedServiceA.waitForIdle()
        let savesAfter = await restartedTransportA.saveItemCalls.count
        XCTAssertEqual(savesAfter, savesBefore, "Repeated unchanged pass must perform zero item uploads")

        await restartedServiceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC2: Two Macs on simultaneous first launch share one key

    func testAC2SimultaneousFirstLaunchOnTwoMacsConvergesToFirstSavedKey() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("ac2-a", clock: clock)
        let macB = try makeMac("ac2-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        // Seed different edits to the same email on both Macs BEFORE either starts sync.
        let personA = try macA.db.savePerson(
            email: "owen.park@example.test",
            PersonChanges(name: "Owen Park", role: "Engineer"),
            at: clock.now
        ).person
        clock.advance(by: 2)
        let personB = try macB.db.savePerson(
            email: "owen.park@example.test",
            PersonChanges(name: "Owen Park", about: "Works on audio"),
            at: clock.now
        ).person
        XCTAssertEqual(personA.id, personB.id)

        // Also test lost response on the FIRST key save so the race loser / winner recovery both adopt the first key.
        await transportA.loseNextItemSaveResponse(count: 1)

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        // Launch both Macs simultaneously.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await serviceA.setEnabled(true, trigger: .startup)
                await serviceA.waitForIdle()
            }
            group.addTask {
                await serviceB.setEnabled(true, trigger: .startup)
                await serviceB.waitForIdle()
            }
        }

        // Allow one convergence pass after the simulated lost response on Mac A's initial key save.
        clock.advance(by: 1.0)
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let keyA = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let keyB = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        XCTAssertNotNil(keyA)
        XCTAssertEqual(keyA?.count, 32)
        XCTAssertEqual(keyA, keyB, "Both Macs launching simultaneously must adopt the exact same first-saved key")

        // Verify the server holds the single naming key record and a single converged person record.
        let keyRecord = await server.itemRecord(named: CloudSyncSchema.namingKeyRecordName)
        XCTAssertEqual(keyRecord?.item?.metadata.kind, ItemSyncKind.namingKey)
        let expectedPersonRecordName = CloudSyncSchema.itemRecordName(
            kind: ItemSyncKind.person,
            id: personA.id.uuidString,
            key: try XCTUnwrap(keyA)
        )
        let personRecords = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        XCTAssertEqual(personRecords.map(\.recordName), [expectedPersonRecordName])

        // Both Macs merged into the exact same person with both fields preserved.
        let mergedA = try XCTUnwrap(try macA.db.person(personA.id))
        let mergedB = try XCTUnwrap(try macB.db.person(personB.id))
        XCTAssertEqual(mergedA.role, "Engineer")
        XCTAssertEqual(mergedA.about, "Works on audio")
        XCTAssertEqual(mergedB.role, "Engineer")
        XCTAssertEqual(mergedB.about, "Works on audio")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - AC3: Person record name cannot be derived from email without key & nothing uploads before key

    func testAC3PersonRecordNameIsOpaqueWithoutKeyAndNothingUploadsBeforeKeyExists() async throws {
        let email = "liam.brooks@example.test"
        let personID = AppDatabase.personID(for: email).uuidString
        let key1 = CloudSyncSchema.generateNamingKey()
        let key2 = CloudSyncSchema.generateNamingKey()
        XCTAssertNotEqual(key1, key2)

        let name1 = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID, key: key1)
        let name2 = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID, key: key2)
        let nameDifferentKind = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.company, id: personID, key: key1)

        XCTAssertEqual(name1.count, 64)
        XCTAssertNotEqual(name1, name2, "Different random keys must produce distinct opaque record names for the same email")
        XCTAssertNotEqual(name1, nameDifferentKind, "Kind must be domain-separated inside HMAC input")
        XCTAssertFalse(name1.localizedCaseInsensitiveContains("liam"))
        XCTAssertFalse(name1.localizedCaseInsensitiveContains("brooks"))
        XCTAssertFalse(name1.localizedCaseInsensitiveContains(personID))
        XCTAssertNotEqual(name1, CloudSyncAccountIdentity.hash(recordName: email))
        XCTAssertNotEqual(name1, CloudSyncAccountIdentity.hash(recordName: personID))

        // Verify nothing uploads before the naming key is saved (U3).
        let clock = TestClock(baseTime)
        let mac = try makeMac("ac3", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        _ = try mac.db.savePerson(email: email, PersonChanges(name: "Liam Brooks"), at: clock.now)

        // Fail the naming key save transiently: no person item may be sent.
        await transport.queueSaveItemErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkFailure.rawValue, category: .networkTransient)
        ])

        let service = makeService(db: mac.db, transport: transport, clock: clock)
        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        let firstAttemptCalls = await transport.saveItemCalls
        XCTAssertEqual(firstAttemptCalls.map(\.metadata.recordName), [CloudSyncSchema.namingKeyRecordName],
                       "Before the shared naming key succeeds, no data item may be uploaded")
        let serverCountAfterFailure = await server.recordCount()
        XCTAssertEqual(serverCountAfterFailure, 0)

        // Once the network recovers, the naming key saves first, followed by the opaque HMAC-named person item.
        clock.advance(by: 1.0)
        await service.syncNow(trigger: .manual)
        await service.waitForIdle()

        let rawKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)
        let allCalls = await transport.saveItemCalls
        let personCalls = allCalls.filter { $0.metadata.kind == ItemSyncKind.person }
        let keyCalls = allCalls.filter { $0.metadata.recordName == CloudSyncSchema.namingKeyRecordName }
        XCTAssertEqual(keyCalls.count, 2, "Naming key should have one failed attempt and one successful attempt")
        XCTAssertEqual(personCalls.count, 1)
        XCTAssertEqual(personCalls.first?.metadata.recordName, CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID, key: key))
        XCTAssertFalse(personCalls.first?.metadata.recordName.localizedCaseInsensitiveContains("liam") ?? true)
        XCTAssertFalse(personCalls.first?.metadata.recordName.localizedCaseInsensitiveContains(personID) ?? true)

        await service.setEnabled(false)
    }

    // MARK: - AC4: Sign-out and account switch preserve local data and never leak into the new account

    func testAC4SignOutAndAccountSwitchPreserveLocalDataAndIsolateAccounts() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("ac4", clock: clock)

        let acct1 = CloudSyncAccountIdentity.hash(recordName: "_test-acct-1")
        let acct2 = CloudSyncAccountIdentity.hash(recordName: "_test-acct-2")
        let server1 = FakeCloudServer()
        let server2 = FakeCloudServer()

        let transport = FakeCloudTransport(
            server: server1,
            clientID: "mac-a",
            accountState: .available(accountHash: acct1)
        )
        let service = makeService(db: mac.db, transport: transport, clock: clock)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        // Create and sync Account 1 data: a person, a company, and a space.
        let p1 = try mac.db.savePerson(
            email: "nora.lin@northwind.test",
            PersonChanges(name: "Nora Lin", role: "Founder"),
            at: clock.now
        ).person
        let space1 = try mac.db.createSpace(name: "Account 1 Space", at: clock.now)

        await service.localItemsChanged()
        await service.waitForIdle()
        let server1CountAfterSync = await server1.itemRecords().count
        XCTAssertGreaterThanOrEqual(server1CountAfterSync, 3) // naming key + person + space (+ auto company)

        // Sign out of Account 1.
        await transport.setAccountState(.signedOut, server: server1)
        await service.handleAccountEvent(.signOut(previousAccountHash: acct1))
        await service.waitForIdle()

        let statusSignedOut = await service.currentStatus()
        XCTAssertEqual(statusSignedOut.waitReason, CloudSyncStatus.signInRequiredMessage)
        XCTAssertEqual(try mac.db.person(p1.id)?.name, "Nora Lin", "Sign-out must never delete or modify local people")
        XCTAssertEqual(try mac.db.spaces().contains(where: { $0.id == space1.id }), true)

        // Create a person while signed out (unbound accountHash == '') — must NOT leak into Account 2 on switch!
        clock.advance(by: 5)
        let offlineBeforeSwitch = try mac.db.savePerson(
            email: "offline.person@northwind.test",
            PersonChanges(name: "Offline Draft"),
            at: clock.now
        ).person

        // Switch to Account 2.
        await transport.setAccountState(.available(accountHash: acct2), server: server2)
        await service.handleAccountEvent(.signIn(accountHash: acct2))
        await service.waitForIdle()
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        // All local data from Account 1 and offline draft must still exist intact on Mac.
        XCTAssertEqual(try mac.db.person(p1.id)?.name, "Nora Lin")
        XCTAssertEqual(try mac.db.person(offlineBeforeSwitch.id)?.name, "Offline Draft")
        XCTAssertTrue(try mac.db.spaces().contains(where: { $0.id == space1.id }))

        // Server 2 must contain ZERO Item records (not even `item-key`) — Item sync stops completely on foreign accounts.
        let server2ItemsBeforeCreate = await server2.itemRecords()
        XCTAssertTrue(server2ItemsBeforeCreate.isEmpty, "Foreign Account 2 must receive zero Item records (including naming key)")
        let key2Before = await service.itemNamingKey(forAccountHash: acct2)
        XCTAssertNil(key2Before, "Foreign Account 2 must never create a local naming key")

        // Creating a NEW person while signed into foreign Account 2 stays local and waits for home Account 1.
        clock.advance(by: 5)
        let p2 = try mac.db.savePerson(
            email: "claire.wu@contoso.test",
            PersonChanges(name: "Claire Wu", role: "PM"),
            at: clock.now
        ).person
        await service.localItemsChanged()
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        let key1 = await service.itemNamingKey(forAccountHash: acct1)
        let key2 = await service.itemNamingKey(forAccountHash: acct2)
        XCTAssertNotNil(key1)
        XCTAssertNil(key2, "Foreign Account 2 must never create a naming key even after local edits")
        let server2ItemsAfterCreate = await server2.itemRecords()
        XCTAssertTrue(server2ItemsAfterCreate.isEmpty, "Server 2 must have zero Item records after creating items under Account 2")

        // Switching BACK to home Account 1 preserves Account 1's key and uploads BOTH offlineBeforeSwitch AND p2.
        await transport.setAccountState(.available(accountHash: acct1), server: server1)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: acct2, currentAccountHash: acct1))
        await service.waitForIdle()

        let server1RecordNames = Set(await server1.itemRecords().map(\.recordName))
        let expectedOfflineRecordName = CloudSyncSchema.itemRecordName(
            kind: ItemSyncKind.person,
            id: offlineBeforeSwitch.id.uuidString,
            key: try XCTUnwrap(key1)
        )
        let expectedP2RecordName = CloudSyncSchema.itemRecordName(
            kind: ItemSyncKind.person,
            id: p2.id.uuidString,
            key: try XCTUnwrap(key1)
        )
        XCTAssertTrue(server1RecordNames.contains(expectedOfflineRecordName),
                      "Returning to home Account 1 must upload pre-switch offline items")
        XCTAssertTrue(server1RecordNames.contains(expectedP2RecordName),
                      "Returning to home Account 1 must upload items created while on foreign Account 2")

        await service.setEnabled(false)
    }

    // MARK: - AC5: Zero Item exchange while recording a call

    func testAC5NoItemExchangeDuringActiveCallRecordingAndResumesAfterward() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("ac5-a", clock: clock)
        let macB = try makeMac("ac5-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        // Mac B publishes a person first so there is also remote data ready to fetch.
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()
        let remotePerson = try macB.db.savePerson(
            email: "elena.ross@example.test",
            PersonChanges(name: "Elena Ross"),
            at: clock.now
        ).person
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        // Start a call recording on Mac A BEFORE enabling item sync.
        await serviceA.setRecordingActive(true)
        await serviceA.setEnabled(true, trigger: .startup)

        let localPerson = try macA.db.savePerson(
            email: "sam.cho@example.test",
            PersonChanges(name: "Sam Cho"),
            at: clock.now
        ).person

        // Every sync trigger during recording must perform ZERO fetches and ZERO item uploads.
        await serviceA.localItemsChanged()
        await serviceA.systemDidWake()
        await serviceA.syncNow(trigger: .manual)
        await serviceA.waitForIdle()

        let fetchesDuringCall = await transportA.fetchCalls.count
        let savesDuringCall = await transportA.saveItemCalls.count
        XCTAssertEqual(fetchesDuringCall, 0, "No fetch may run during an active call recording")
        XCTAssertEqual(savesDuringCall, 0, "No item or naming key upload may run during an active call recording")
        XCTAssertNil(try macA.db.person(remotePerson.id))

        // Stopping the recording automatically resumes deferred fetch and pending item upload.
        await serviceA.setRecordingActive(false)
        await serviceA.waitForIdle()

        XCTAssertEqual(try macA.db.person(remotePerson.id)?.name, "Elena Ross")
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(localPerson.id)?.name, "Sam Cho")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U7: Item exchange holds during active typing and 10 s quiet window

    func testU7ItemSyncDefersDuringTypingAndResumesAfterTenSecondQuietPeriod() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("u7-typing", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let logs = LockedLogs()

        let service = makeService(
            db: mac.db,
            transport: transport,
            clock: clock,
            itemTypingPauseSeconds: 10.0,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            logs: logs
        )

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        let person = try mac.db.savePerson(
            email: "hana.kim@example.test",
            PersonChanges(name: "Hana Kim"),
            at: clock.now
        ).person

        // Active typing also defers incoming Item records without failing or losing them.
        let rawKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)
        let remotePersonID = AppDatabase.personID(for: "remote.typing@example.test")
        var remoteRecord = ItemRecord(
            kind: ItemSyncKind.person,
            id: remotePersonID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "peer-mac")
        )
        remoteRecord.setField("email", value: .string("remote.typing@example.test"), at: 1_000_000, writer: "peer-mac")
        remoteRecord.setField("name", value: .string("Remote Peer"), at: 1_000_000, writer: "peer-mac")
        let remoteRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: remotePersonID.uuidString, key: key)
        await server.put(CloudSyncIncomingRecord(
            recordName: remoteRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: remoteRecordName,
                    revision: 1,
                    writer: "peer-mac",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: try JSONEncoder().encode(remoteRecord)
            ),
            serverRecordArchive: Data("remote-typing-etag".utf8)
        ))

        // Active typing holds back both item upload and incoming item application completely.
        await service.setTypingActive(true)
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        let savesWhileTyping = await transport.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }
        XCTAssertTrue(savesWhileTyping.isEmpty, "No item upload may run while owner is actively typing")
        XCTAssertNil(try mac.db.person(remotePersonID), "Incoming items must wait while owner is actively typing")

        // Stop typing: still held back during the 10-second quiet window.
        await service.setTypingActive(false)
        clock.advance(by: 9.0)
        await service.localItemsChanged()
        await service.waitForIdle()

        let savesAt9s = await transport.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }
        XCTAssertTrue(savesAt9s.isEmpty, "Item upload must remain deferred before 10 seconds of typing quiet")
        XCTAssertTrue(logs.all.contains(where: { $0.kind == .itemDeferredTyping }))

        // Another keystroke resets the 10-second quiet timer.
        await service.recordTypingActivity()
        clock.advance(by: 9.0)
        await service.localItemsChanged()
        await service.waitForIdle()
        let savesAfterReset9s = await transport.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }
        XCTAssertTrue(savesAfterReset9s.isEmpty, "New typing activity must reset the 10-second quiet window")

        // Once 10 full seconds pass without typing, the item uploads and deferred incoming item applies cleanly.
        clock.advance(by: 2.0)
        await service.syncNow(trigger: .itemTypingSettled)
        await service.waitForIdle()

        let savesAfter10s = await transport.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }
        XCTAssertEqual(savesAfter10s.count, 1)
        XCTAssertEqual(
            savesAfter10s.first?.metadata.recordName,
            CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key)
        )
        XCTAssertEqual(try mac.db.person(remotePersonID)?.name, "Remote Peer")

        await service.setEnabled(false)
    }

    // MARK: - U1 & Wire Schema: 200 KB inline/CKAsset boundary, checksum mismatch, unknown kind/fields, minReader

    func testU1WireSchemaInlineAndAssetBoundaryClearingUnknownFieldsAndMinReader() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recordID = CloudSyncSchema.itemRecordID(for: "opaque-test-record")
        let record = CKRecord(recordType: CloudSyncSchema.itemRecordType, recordID: recordID)
        record.encryptedValues["futureHeader"] = "keep-me" as NSString

        let smallPayload = Data(repeating: 0x61, count: CloudSyncSchema.itemInlinePayloadLimit) // exactly 200 KB -> inline
        let largePayload = Data(repeating: 0x62, count: CloudSyncSchema.itemInlinePayloadLimit + 1) // 200 KB + 1 -> asset

        // 1. Exactly 200 KB stays inline; content and contentSHA256 are nil.
        let smallMeta = SyncItemMetadata(
            recordName: recordID.recordName,
            revision: 1,
            writer: "mac-a",
            kind: ItemSyncKind.person
        )
        try CloudSyncSchema.apply(item: smallMeta, payloadData: smallPayload, contentAssetURL: nil, to: record)
        XCTAssertEqual(record.encryptedValues["payload"] as? Data, smallPayload)
        XCTAssertNil(record["content"])
        XCTAssertNil(record.encryptedValues["contentSHA256"])
        XCTAssertEqual(record.encryptedValues["futureHeader"] as? String, "keep-me")

        // 2. Crossing above 200 KB moves payload to CKAsset + contentSHA256 and CLEARS inline payload.
        let assetURL = try CloudSyncSchema.writeTempAssetFile(largePayload, in: root)
        defer { try? FileManager.default.removeItem(at: assetURL) }
        let largeMeta = SyncItemMetadata(
            recordName: recordID.recordName,
            revision: 2,
            writer: "mac-a",
            baseRevision: 1,
            baseWriter: "mac-a",
            kind: ItemSyncKind.person,
            contentSHA256: CloudSyncSchema.sha256Hex(largePayload)
        )
        try CloudSyncSchema.apply(item: largeMeta, payloadData: largePayload, contentAssetURL: assetURL, to: record)
        XCTAssertNil(record.encryptedValues["payload"], "Inline payload must be cleared when switching to CKAsset")
        XCTAssertNotNil(record["content"] as? CKAsset)
        XCTAssertEqual(record.encryptedValues["contentSHA256"] as? String, CloudSyncSchema.sha256Hex(largePayload))
        XCTAssertEqual(record.encryptedValues["futureHeader"] as? String, "keep-me")

        // 3. Archive/unarchive strips asset handle and inline payload while preserving unknown CKRecord fields.
        let archived = try XCTUnwrap(CloudSyncSchema.archiveServerRecord(record))
        let unarchived = try XCTUnwrap(CloudSyncSchema.unarchiveServerRecord(archived))
        XCTAssertEqual(unarchived.encryptedValues["futureHeader"] as? String, "keep-me")
        XCTAssertNil(unarchived["content"])

        // 4. Crossing back to <= 200 KB clears content and contentSHA256 and sets inline payload.
        let shrunkMeta = SyncItemMetadata(
            recordName: recordID.recordName,
            revision: 3,
            writer: "mac-a",
            baseRevision: 2,
            baseWriter: "mac-a",
            kind: ItemSyncKind.person
        )
        try CloudSyncSchema.apply(item: shrunkMeta, payloadData: smallPayload, contentAssetURL: nil, to: unarchived)
        XCTAssertEqual(unarchived.encryptedValues["payload"] as? Data, smallPayload)
        XCTAssertNil(unarchived["content"], "CKAsset must be cleared when returning to inline payload")
        XCTAssertNil(unarchived.encryptedValues["contentSHA256"], "contentSHA256 must be cleared when returning to inline payload")
        XCTAssertEqual(unarchived.encryptedValues["futureHeader"] as? String, "keep-me")

        // 5. Mutual exclusivity: having both inline payload and content asset is rejected.
        let bothPresent = CloudSyncIncomingItem(
            metadata: largeMeta,
            inlinePayload: smallPayload,
            assetPayload: largePayload,
            hasContentAsset: true
        )
        XCTAssertEqual(CloudSyncSchema.resolveItemPayload(from: bothPresent), .invalid)

        // 6. Future minReader is decoded without rejection so caller shows "Update Since".
        let futureRecord = CKRecord(recordType: CloudSyncSchema.itemRecordType, recordID: recordID)
        futureRecord.encryptedValues["format"] = Int64(5) as NSNumber
        futureRecord.encryptedValues["minReader"] = Int64(5) as NSNumber
        futureRecord.encryptedValues["revision"] = Int64(1) as NSNumber
        futureRecord.encryptedValues["writer"] = "future-mac" as NSString
        futureRecord.encryptedValues["kind"] = ItemSyncKind.person as NSString
        if case .metadata(let decodedFuture) = CloudSyncSchema.decodeItemMetadata(from: futureRecord) {
            XCTAssertEqual(decodedFuture.minReader, 5)
            XCTAssertEqual(
                CloudSyncSchema.resolveItemPayload(from: CloudSyncIncomingItem(metadata: decodedFuture), maxSupportedFormat: 1),
                .requiresUpdate(minReader: 5)
            )
        } else {
            XCTFail("Future minReader Item must still decode metadata")
        }
    }

    func testU1LargeAssetChecksumMismatchRefetchesAndFutureMinReaderPlusUnknownKindArePreserved() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("u1-a", clock: clock)
        let macB = try makeMac("u1-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let logsB = LockedLogs()

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(
            db: macB.db,
            transport: transportB,
            clock: clock,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            logs: logsB
        )

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()

        // Create a person with a large photo (> 200 KB) so payload travels in CKAsset with contentSHA256.
        let largePhoto = Data((0..<(220 * 1024)).map { UInt8($0 & 0xFF) })
        let person = try macA.db.savePerson(
            email: "tara.cho@example.test",
            PersonChanges(name: "Tara Cho"),
            at: clock.now
        ).person
        try macA.db.setPersonPhoto(person.id, jpeg: largePhoto, at: clock.now)

        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        let rawKey = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)
        let personRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key)
        let rawStored = await server.itemRecord(named: personRecordName)
        let storedOnServer = try XCTUnwrap(rawStored)
        XCTAssertNil(storedOnServer.item?.inlinePayload, "Payload > 200 KB must not populate inline payload")
        XCTAssertNotNil(storedOnServer.item?.assetPayload, "Payload > 200 KB must use CKAsset")
        XCTAssertNotNil(storedOnServer.item?.metadata.contentSHA256)

        // Corrupt asset bytes on the server, AND add an unreadable JSON Item, a healthy Item,
        // and a healthy Meeting into the exact same fetch batch before Mac B's first fetch.
        let originalAsset = try XCTUnwrap(storedOnServer.item?.assetPayload)
        await server.corruptItemAssetBytes(recordName: personRecordName) { data in
            var copy = data
            copy[0] ^= 0xFF
            return copy
        }

        let unreadableName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: UUID().uuidString, key: key)
        await server.put(CloudSyncIncomingRecord(
            recordName: unreadableName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: unreadableName,
                    revision: 1,
                    writer: "mac-a",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: Data("{not-valid-json".utf8)
            ),
            serverRecordArchive: Data("bad-json-etag".utf8)
        ))

        let healthyPerson = try macA.db.savePerson(
            email: "healthy.peer@example.com",
            PersonChanges(name: "Healthy Peer", role: "QA"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        let (healthyMeetingID, meetingRecord) = try await makeIncomingMeetingRecord(
            plaudID: "plaud-healthy-alongside-corrupt",
            title: "Meeting Alongside Corrupt Item",
            at: clock.now
        )
        await server.put(meetingRecord)

        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Item 1: Corrupted Item(s) must NOT apply and MUST NOT roll back the batch!
        // Healthy Item and Meeting in the same batch apply immediately and cursor advances.
        XCTAssertNil(try macB.db.person(person.id), "Corrupted CKAsset must never be applied")
        XCTAssertEqual(try macB.db.person(healthyPerson.id)?.name, "Healthy Peer",
                       "Healthy Item in the same batch must apply without being rolled back by a bad Item")
        XCTAssertEqual(try macB.db.note(healthyMeetingID)?.title, "Meeting Alongside Corrupt Item",
                       "Meeting in the same batch must apply without being rolled back by a bad Item")
        XCTAssertTrue(logsB.all.contains(where: { $0.kind == .itemChecksumMismatch }))
        let rollbacks = await transportB.rollbackCalls
        XCTAssertEqual(rollbacks, 0, "Corrupted Item must not roll back the fetch batch")

        // Before backoff elapses, targeted refetch must not hammer the server immediately.
        let fetchesBeforeBackoff = await transportB.fetchItemCalls
        XCTAssertTrue(fetchesBeforeBackoff.isEmpty, "Targeted refetch must wait for retry backoff")

        // Restore intact bytes on server and advance clock past retryBaseSeconds:
        // Mac B re-fetches ONLY the queued bad recordNames individually and applies Tara cleanly!
        await server.corruptItemAssetBytes(recordName: personRecordName) { _ in originalAsset }
        clock.advance(by: 1.0)
        await serviceB.syncNow(trigger: .itemRefetch)
        await serviceB.waitForIdle()

        let refetchedNames = await transportB.fetchItemCalls
        XCTAssertTrue(refetchedNames.contains(personRecordName), "Corrupted recordName must be re-fetched individually")
        XCTAssertTrue(refetchedNames.contains(unreadableName), "Unreadable JSON recordName must also be re-fetched individually")
        XCTAssertEqual(try macB.db.person(person.id)?.name, "Tara Cho")
        XCTAssertEqual(try macB.db.personPhoto(person.id), largePhoto)

        // Also verify unknown future kind & future minReader records on the server.
        let unknownRecordName = CloudSyncSchema.itemRecordName(kind: "futureWidget", id: "w-1", key: key)
        let unknownPayload = Data("{\"widget\":true,\"count\":42}".utf8)
        let unknownIncoming = CloudSyncIncomingRecord(
            recordName: unknownRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: unknownRecordName,
                    format: 1,
                    minReader: 1,
                    revision: 1,
                    writer: "future-mac",
                    kind: "futureWidget"
                ),
                inlinePayload: unknownPayload
            ),
            serverRecordArchive: Data("unknown-etag".utf8)
        )
        await server.put(unknownIncoming)

        let futureMinReaderName = "future-min-reader-item"
        let futureIncoming = CloudSyncIncomingRecord(
            recordName: futureMinReaderName,
            recordType: CloudSyncSchema.itemRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: futureMinReaderName,
                    format: 3,
                    minReader: 3,
                    revision: 1,
                    writer: "future-mac",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: Data("{}".utf8)
            ),
            serverRecordArchive: Data("future-etag".utf8)
        )
        await server.put(futureIncoming)

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        // Unknown kind preserved verbatim in syncState; future minReader surfaces "Update Since".
        let savedUnknown = try macB.db.syncStateValue(forKey: "sync_unknown_item:\(FakeCloudTransport.defaultAccountHash):\(unknownRecordName)")
        XCTAssertEqual(savedUnknown, unknownPayload)
        let status = await serviceB.currentStatus()
        XCTAssertEqual(status.waitReason, CloudSyncStatus.updateRequiredMessage)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - U14: Quota exceeded, encrypted data key reset, and userDeletedZone

    func testU14QuotaExceededAndEncryptedDataKeyResetRecoverItemsCleanly() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("u14-errors", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let logs = LockedLogs()

        let service = makeService(
            db: mac.db,
            transport: transport,
            clock: clock,
            quotaRetrySeconds: 3600,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            logs: logs
        )

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()
        let rawOriginalKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let originalKey = try XCTUnwrap(rawOriginalKey)

        // 1. Quota exceeded keeps item queued and enters 1-hour storage-full wait.
        let person = try mac.db.savePerson(
            email: "dev.patel@example.test",
            PersonChanges(name: "Dev Patel", role: "Advisor"),
            at: clock.now
        ).person
        await transport.queueSaveItemErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
        ])

        await service.localItemsChanged()
        await service.waitForIdle()

        let quotaStatus = await service.currentStatus()
        XCTAssertEqual(quotaStatus.waitReason, CloudSyncStatus.storageFullMessage)
        XCTAssertEqual(try mac.db.person(person.id)?.name, "Dev Patel")

        // Manual / startup sync clears quota cooldown and uploads cleanly.
        await service.syncNow(trigger: .manual)
        await service.waitForIdle()
        let clearedStatus = await service.currentStatus()
        XCTAssertNil(clearedStatus.waitReason)
        let expectedOldName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: originalKey)
        let serverItemBeforeReset = await server.itemRecord(named: expectedOldName)
        XCTAssertNotNil(serverItemBeforeReset)

        // 2. Encrypted data key reset wipes server zone -> Mac recreates zones, negotiates new key,
        //    and re-uploads all items for the account without touching local data.
        await server.clear()
        await transport.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])

        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        let rawNewKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let newKey = try XCTUnwrap(rawNewKey)
        XCTAssertNotEqual(newKey, originalKey, "Key reset must negotiate a fresh naming key in the recreated zone")
        let expectedNewName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: newKey)
        let reuploaded = await server.itemRecord(named: expectedNewName)
        XCTAssertNotNil(reuploaded, "Key reset must re-upload synced items into the recreated zone")
        XCTAssertEqual(try mac.db.person(person.id)?.name, "Dev Patel")
        XCTAssertTrue(logs.all.contains(where: { $0.kind == .encryptedDataReset }))

        // 3. userDeletedZone disables sync without touching local data.
        await transport.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.userDeletedZone.rawValue, category: .userDeletedZone)
        ])
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        let deletedStatus = await service.currentStatus()
        XCTAssertTrue(deletedStatus.disabledByRemoteDeletion)
        XCTAssertEqual(deletedStatus.waitReason, CloudSyncStatus.cloudDataDeletedMessage)
        XCTAssertEqual(try mac.db.person(person.id)?.name, "Dev Patel")
    }

    // MARK: - U13 & U15: Kill-switch disabled by default and first K2 launch resets fetch

    func testU15DisabledByDefaultAndU13UpgradeFromK1TriggersSchemaResetFetch() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("u13-u15", clock: clock, itemSyncEnabled: false)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")

        // Pre-populate server with a naming key and a person item from another K2 Mac.
        let key = CloudSyncSchema.generateNamingKey()
        let keyPayload = try JSONEncoder().encode(SyncItemNamingKeyPayload(key: key))
        await server.put(CloudSyncIncomingRecord(
            recordName: CloudSyncSchema.namingKeyRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: CloudSyncSchema.namingKeyRecordName,
                    revision: 1,
                    writer: "peer-mac",
                    kind: ItemSyncKind.namingKey
                ),
                inlinePayload: keyPayload
            ),
            serverRecordArchive: Data("key-etag".utf8)
        ))
        let peerPersonID = AppDatabase.personID(for: "zoe.chen@example.test")
        var peerRecord = ItemRecord(
            kind: ItemSyncKind.person,
            id: peerPersonID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "peer-mac")
        )
        peerRecord.setField("email", value: .string("zoe.chen@example.test"), at: 1_000_000, writer: "peer-mac")
        peerRecord.setField("name", value: .string("Zoe Chen"), at: 1_000_000, writer: "peer-mac")
        let personPayload = try JSONEncoder().encode(peerRecord)
        let personRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: peerPersonID.uuidString, key: key)
        await server.put(CloudSyncIncomingRecord(
            recordName: personRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: personRecordName,
                    revision: 1,
                    writer: "peer-mac",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: personPayload
            ),
            serverRecordArchive: Data("person-etag".utf8)
        ))

        // Phase 1: Default K1 configuration (`ItemSync.enabled == false`).
        XCTAssertFalse(ItemSync.enabled, "Global ItemSync.enabled kill-switch must remain false until T11")
        let k1Service = CloudSyncService(
            database: mac.db,
            recordingStore: { nil },
            expectsRecordingStore: false,
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            now: { clock.now }
        )
        await k1Service.setEnabled(true, trigger: .startup)
        await k1Service.waitForIdle()

        XCTAssertFalse(mac.db.isItemSyncTrackingEnabled, "Disabled ItemSync must not install syncItems triggers")
        XCTAssertNil(try mac.db.person(peerPersonID), "K1 service must silently skip Item records")
        let k1ItemSaves = await transport.saveItemCalls.count
        XCTAssertEqual(k1ItemSaves, 0)
        await k1Service.setEnabled(false)

        // Phase 2: Upgrade to K2 (`itemSyncEnabled: true`) on the same database & transport cursor.
        // Because watermark only had ["Meeting"], first K2 launch MUST reset fetch to read `content` from start (U13).
        let k2Service = makeService(db: mac.db, transport: transport, clock: clock, itemSyncEnabled: true)
        await k2Service.setEnabled(true, trigger: .startup)
        await k2Service.waitForIdle()

        let fetchCalls = await transport.fetchCalls
        XCTAssertEqual(fetchCalls.last, true, "First K2 launch after K1 must fetch content zone with resetState = true")
        XCTAssertEqual(try mac.db.person(peerPersonID)?.name, "Zoe Chen")
        let adoptedKey = await k2Service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        XCTAssertEqual(adoptedKey, key)

        // Next poll is incremental (`resetState == false`).
        await k2Service.syncNow(trigger: .poll)
        await k2Service.waitForIdle()
        let nextFetchCalls = await transport.fetchCalls
        XCTAssertEqual(nextFetchCalls.last, false)

        await k2Service.setEnabled(false)
    }

    // MARK: - Conflict resolution on concurrent edits & omitted CKAsset on conflict

    func testConcurrentTwoMacConflictAndOmittedAssetOnConflictConverge() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("conflict-a", clock: clock)
        let macB = try makeMac("conflict-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        await transportA.setOmitItemAssetOnConflict(true)

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Seed person with a > 200 KB photo so it lives in CKAsset.
        let photoA = Data((0..<(210 * 1024)).map { UInt8(($0 * 3) & 0xFF) })
        let person = try macA.db.savePerson(
            email: "ben.choi@example.test",
            PersonChanges(name: "Ben Choi", role: "Engineer"),
            at: clock.now
        ).person
        try macA.db.setPersonPhoto(person.id, jpeg: photoA, at: clock.now)

        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        // Offline concurrent edits: Mac B updates `about` and uploads rev 2 first;
        // Mac A updates `role` and uploads via `.localChange` (no pre-fetch) -> hits conflict with omitted CKAsset!
        clock.advance(by: 5)
        try macB.db.updatePerson(person.id, PersonChanges(about: "Runs reliability"), at: clock.now)
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        clock.advance(by: 5)
        try macA.db.updatePerson(person.id, PersonChanges(role: "Staff Engineer"), at: clock.now)
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let finalA = try XCTUnwrap(try macA.db.person(person.id))
        let finalB = try XCTUnwrap(try macB.db.person(person.id))
        XCTAssertEqual(finalA.role, "Staff Engineer")
        XCTAssertEqual(finalA.about, "Runs reliability")
        XCTAssertEqual(finalB.role, "Staff Engineer")
        XCTAssertEqual(finalB.about, "Runs reliability")
        XCTAssertEqual(try macA.db.personPhoto(person.id), photoA)
        XCTAssertEqual(try macB.db.personPhoto(person.id), photoA)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Review Regression Tests (P1 & P2)

    func testTypingDeferredFetchDoesNotDeleteReReferencedServerAudio() async throws {
        let clock = TestClock(baseTime)
        let macB = try makeMac("typing-audio-del-b", clock: clock)
        let server = FakeCloudServer()
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceB = makeService(
            db: macB.db,
            transport: transportB,
            clock: clock,
            itemTypingPauseSeconds: 10.0,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()
        // Ensure initial startup naming key is already reflected in transportB's cursor.
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        let rawKey = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)

        // Seed a server Audio record and enqueue a stale deletion on Mac B.
        let meetingPlaudID = "plaud-typing-reref-\(UUID().uuidString)"
        let noteID = AppDatabase.noteID(for: meetingPlaudID)
        let audioName = "\(noteID.uuidString)-mic-0123456789abcdef"
        await server.putAudio(
            recordName: audioName,
            metadata: CloudSyncAudioMetadata(sha256: "0123456789abcdef", bytes: 128, frames: 24_000),
            data: Data(repeating: 0x11, count: 128)
        )
        let staleSync = SyncMeetingRecord(
            noteID: noteID,
            accountHash: FakeCloudTransport.defaultAccountHash,
            origin: .received,
            revision: 1,
            writer: "mac-a",
            baseRevision: nil,
            baseWriter: nil,
            contentSHA256: "old",
            format: 1,
            minReader: 1,
            stage: .synced,
            deletedAt: nil,
            lastAccepted: nil,
            sortTime: AppDatabase.timestamp(clock.now),
            updatedAt: AppDatabase.timestamp(clock.now),
            audioRefs: []
        )
        try await macB.db.saveSyncMeeting(staleSync, enqueueAudioDeletions: [audioName], now: clock.now)

        // Put BOTH a peer Meeting (re-referencing the server audio!) AND a peer Item into the same batch.
        let (_, meetingReRef) = try await makeIncomingMeetingRecord(
            plaudID: meetingPlaudID,
            title: "Peer Re-Referenced Meeting",
            revision: 2,
            audio: [SyncAudioRef(channel: "mic", recordName: audioName, sha256: "0123456789abcdef", bytes: 128, frames: 24_000)],
            at: clock.now
        )
        await server.put(meetingReRef)

        let peerPersonID = AppDatabase.personID(for: "typing.peer@example.com")
        var peerRecord = ItemRecord(
            kind: ItemSyncKind.person,
            id: peerPersonID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-a")
        )
        peerRecord.setField("email", value: .string("typing.peer@example.com"), at: 1_000_000, writer: "mac-a")
        peerRecord.setField("name", value: .string("Typing Peer"), at: 1_000_000, writer: "mac-a")
        let peerRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: peerPersonID.uuidString, key: key)
        await server.put(CloudSyncIncomingRecord(
            recordName: peerRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: peerRecordName,
                    revision: 1,
                    writer: "mac-a",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: try JSONEncoder().encode(peerRecord)
            ),
            serverRecordArchive: Data("typing-item-etag".utf8)
        ))

        // Item 2: While owner is typing on Mac B, poll applies the Meeting IMMEDIATELY (cancelling the
        // stale audio deletion so server audio stays intact!), persists the held Item durably to SQLite
        // BEFORE committing the fetch cursor, and keeps the Item unapplied during typing!
        await serviceB.setTypingActive(true)
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let rollbacksWhileTyping = await transportB.rollbackCalls
        XCTAssertEqual(rollbacksWhileTyping, 0, "Typing must not roll back the fetch batch when meetings are present")
        XCTAssertEqual(try macB.db.note(noteID)?.title, "Peer Re-Referenced Meeting",
                       "Meetings in the same batch must apply immediately while owner is typing")
        XCTAssertNil(try macB.db.person(peerPersonID), "Held Item must not apply while owner is typing")
        let deletedWhileTyping = await transportB.deleteAudioCalls
        XCTAssertTrue(deletedWhileTyping.isEmpty, "Re-referenced server audio must never be deleted")
        let audioStillOnServer = await server.getAudio(recordName: audioName)
        XCTAssertNotNil(audioStillOnServer, "Server audio must remain intact after Meeting re-reference")
        let persistedDeferred = try macB.db.syncStateValues(
            withPrefix: "sync_deferred_item:\(FakeCloudTransport.defaultAccountHash):"
        )
        XCTAssertEqual(persistedDeferred.count, 1, "Held Item must be durably persisted to disk before cursor commit")

        // Simulate full app restart BEFORE typing quiet window elapses, with a transport whose cursor
        // is already past the server batch (server returns 0 records on next fetch):
        // the durably persisted Item must STILL apply on startup!
        await serviceB.setEnabled(false)
        await serviceB.waitForIdle()
        let reopenedDB = try reopenMac(macB)
        let restartedTransport = FakeCloudTransport(server: server, clientID: "mac-b-restarted")
        await restartedTransport.seedCursorToLatest()
        let restartedService = makeService(
            db: reopenedDB,
            transport: restartedTransport,
            clock: clock,
            itemTypingPauseSeconds: 10.0,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        await restartedService.setEnabled(true, trigger: .startup)
        await restartedService.waitForIdle()

        XCTAssertEqual(try reopenedDB.person(peerPersonID)?.name, "Typing Peer",
                       "Durably held Item must apply after restart even when fetch cursor already advanced")
        let deferredAfterRestart = try reopenedDB.syncStateValues(
            withPrefix: "sync_deferred_item:\(FakeCloudTransport.defaultAccountHash):"
        )
        XCTAssertTrue(deferredAfterRestart.isEmpty, "Applied deferred items must be cleaned up from syncState")

        await restartedService.setEnabled(false)
    }

    func testCalendarReconcileAndMeetingImportNeverLeakForeignAccountPersonIntoNewAccount() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("foreign-auto-write", clock: clock)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-auto")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-auto")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(
            server: serverA,
            clientID: "mac-a",
            accountState: .available(accountHash: acctA)
        )
        let service = makeService(db: mac.db, transport: transport, clock: clock)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        // Account A saves two people with empty names, private notes, and a photo.
        let secretPhoto = Data(repeating: 0x5A, count: 512)
        let person = try mac.db.savePerson(
            email: "secret.contact@example.com",
            PersonChanges(name: "", role: "Advisor", about: "Private Account A notes"),
            at: clock.now
        ).person
        try mac.db.setPersonPhoto(person.id, jpeg: secretPhoto, at: clock.now)
        let person2 = try mac.db.savePerson(
            email: "meeting.import@example.com",
            PersonChanges(name: "", about: "Another Account A note"),
            at: clock.now
        ).person

        await service.localItemsChanged()
        await service.waitForIdle()
        XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA)

        // Switch to Account B.
        await transport.setAccountState(.available(accountHash: acctB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service.waitForIdle()

        // Calendar reconcile sees the same email with a non-empty name (automatic write, NOT user edit).
        let event = CalendarEvent(
            calendarItemExternalID: "cal-auto-fill",
            occurrenceStart: clock.now,
            calendarID: "cal-1",
            calendarTitle: "Work",
            title: "Check-in",
            start: clock.now,
            end: clock.now.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: ["Secret Contact"],
            participants: [
                CalendarParticipant(email: "secret.contact@example.com", name: "Secret Contact", declined: false, organizer: false)
            ],
            ownerEmails: ["owner.b@example.test"]
        )
        try await mac.db.writer.write { db in
            _ = try AppDatabase.reconcilePeople([event], enabledIDs: ["cal-1"], at: clock.now, in: db)
        }

        // Sync Account B: the home Account A person must NEVER upload to Server B.
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA)
        let serverBItems = await serverB.itemRecords()
        XCTAssertTrue(serverBItems.isEmpty, "Home Account A person data must never leak into Account B via automatic calendar fill")

        // Also verify automatic Meeting import from foreign Account B never updates home people or leaks to Server B.
        let transfer = SyncMeetingTransfer(database: mac.db, store: nil, itemSyncEnabled: true, itemHomeAccountHash: acctA)
        let (_, importedRecord) = try await makeIncomingMeetingRecord(
            plaudID: "plaud-imported-foreign-person-\(UUID().uuidString)",
            title: "Imported Meeting",
            people: [(id: person2.id, email: "meeting.import@example.com", name: "Filled From Meeting")],
            at: clock.now
        )
        let pkg = SyncMeetingPackage(
            metadata: try XCTUnwrap(importedRecord.metadata),
            compressedContent: importedRecord.compressedContent
        )
        _ = try await transfer.importPackage(pkg, accountHash: acctB, localWriter: "mac-a", now: clock.now)

        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.person(person2.id)?.name, "", "Foreign Meeting import must not update home people cards")
        let serverBItemsAfterImport = await serverB.itemRecords()
        XCTAssertTrue(serverBItemsAfterImport.isEmpty, "Automatic Meeting import must never leak Account A person into Account B")

        await service.setEnabled(false)
    }

    func testSecondMacAdoptsRotatedNamingKeyAfterPeerKeyResetWithoutDuplicateRecords() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("key-rotate-a", clock: clock)
        let macB = try makeMac("key-rotate-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Seed a person and converge both Macs to rev 2 under key1.
        let person = try macA.db.savePerson(
            email: "lena.cho@example.com",
            PersonChanges(name: "Lena Cho", role: "Designer"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        clock.advance(by: 2)
        try macA.db.updatePerson(person.id, PersonChanges(role: "Senior Designer"), at: clock.now)
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(person.id)?.role, "Senior Designer")

        let rawKey1 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Mac B goes offline; server zone is wiped by encrypted data key reset.
        // Mac A handles encryptedDataReset, creates key2, edits `role` at t+10, and uploads under key2 (rev 1).
        await serviceB.setEnabled(false)
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        clock.advance(by: 10)
        try macA.db.updatePerson(person.id, PersonChanges(role: "Staff Designer"), at: clock.now)
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let rawKey2 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)
        XCTAssertNotEqual(key1, key2)

        // Mac B (still offline, at a LATER timestamp t+20) edits a different field (`about`),
        // then returns online seeing ONLY the recreated zone (NO encryptedDataReset error on Mac B).
        clock.advance(by: 10)
        try macB.db.updatePerson(person.id, PersonChanges(about: "Updated on Mac B after reset"), at: clock.now)
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let rawAdoptedKeyB = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        XCTAssertEqual(rawAdoptedKeyB, key2, "Second Mac must adopt the rotated naming key from recreated zone")

        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        // Server must contain ONLY ONE naming key and ONLY ONE person record (under key2),
        // and BOTH post-reset edits (Mac A's role AND Mac B's about) must survive on both Macs!
        let keyRecords = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.namingKey }
        XCTAssertEqual(keyRecords.count, 1)
        let personRecords = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        let expectedName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key2)
        XCTAssertEqual(personRecords.map(\.recordName), [expectedName])
        XCTAssertEqual(try macA.db.person(person.id)?.role, "Staff Designer")
        XCTAssertEqual(try macA.db.person(person.id)?.about, "Updated on Mac B after reset")
        XCTAssertEqual(try macB.db.person(person.id)?.role, "Staff Designer")
        XCTAssertEqual(try macB.db.person(person.id)?.about, "Updated on Mac B after reset")

        // Also test the upload-first (.localChange) path when a second reset occurs and Mac B
        // uploads before polling: stale change tag gets .unknownItem -> detects key3 -> merges cleanly.
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        clock.advance(by: 10)
        try macA.db.updatePerson(person.id, PersonChanges(role: "Principal Designer"), at: clock.now)
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        let rawKey3 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key3 = try XCTUnwrap(rawKey3)
        XCTAssertNotEqual(key2, key3)

        clock.advance(by: 10)
        try macB.db.updatePerson(person.id, PersonChanges(about: "Second post-reset edit on B"), at: clock.now)
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let adoptedKey3 = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        XCTAssertEqual(adoptedKey3, key3)
        let personRecordsAfter3 = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        let expectedName3 = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key3)
        XCTAssertEqual(personRecordsAfter3.map(\.recordName), [expectedName3])
        XCTAssertEqual(try macA.db.person(person.id)?.role, "Principal Designer")
        XCTAssertEqual(try macA.db.person(person.id)?.about, "Second post-reset edit on B")
        XCTAssertEqual(try macB.db.person(person.id)?.role, "Principal Designer")
        XCTAssertEqual(try macB.db.person(person.id)?.about, "Second post-reset edit on B")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testReturningToPreviousAccountDoesNotOverwriteHigherServerRevisionWithRevisionOne() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("rev-regress-a", clock: clock)
        let macC = try makeMac("rev-regress-c", clock: clock)

        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-rev")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-rev")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transportA = FakeCloudTransport(
            server: serverA,
            clientID: "mac-a",
            accountState: .available(accountHash: acctA)
        )
        let transportC = FakeCloudTransport(
            server: serverA,
            clientID: "mac-c",
            accountState: .available(accountHash: acctA)
        )
        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceC = makeService(db: macC.db, transport: transportC, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceC.setEnabled(true, trigger: .startup)
        await serviceC.waitForIdle()

        // Mac A publishes person to rev 1, then rev 2; Mac C receives rev 2.
        let person = try macA.db.savePerson(
            email: "kai.sato@example.com",
            PersonChanges(name: "Kai Sato", role: "v1"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        clock.advance(by: 5)
        try macA.db.updatePerson(person.id, PersonChanges(role: "v2"), at: clock.now)
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        await serviceC.syncNow(trigger: .poll)
        await serviceC.waitForIdle()
        XCTAssertEqual(try macC.db.person(person.id)?.role, "v2")
        XCTAssertEqual(try macC.db.syncItemState(kind: ItemSyncKind.person, id: person.id.uuidString)?.serverRevision, 2)

        // Item 3: Under Account A (before switching), Mac A makes an UNSENT edit (`about`).
        clock.advance(by: 5)
        try macA.db.updatePerson(person.id, PersonChanges(about: "unsent-from-A"), at: clock.now)

        // Mac A switches to Account B, creates an Account B-only person, AND edits the same person in B.
        await transportA.setAccountState(.available(accountHash: acctB), server: serverB)
        await serviceA.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await serviceA.waitForIdle()
        clock.advance(by: 5)
        let personOnlyB = try macA.db.savePerson(
            email: "only.in.b@example.com",
            PersonChanges(name: "Only In B", role: "B-Only"),
            at: clock.now
        ).person
        try macA.db.updatePerson(person.id, PersonChanges(name: "Kai Sato (B)"), at: clock.now)
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        // While signed into foreign Account B, ZERO items reach Server B.
        let serverBItems = await serverB.itemRecords()
        XCTAssertTrue(serverBItems.isEmpty, "Foreign Account B must receive zero Item records")

        // Meanwhile Peer Mac C on Account A updates `role` to rev 3 on server A.
        clock.advance(by: 5)
        try macC.db.updatePerson(person.id, PersonChanges(role: "peer-C-rev3"), at: clock.now)
        await serviceC.localItemsChanged()
        await serviceC.waitForIdle()

        // Mac A switches BACK to Account A without touching the person again:
        // - Account A's unsent `about` edit MUST upload (never lost, rev >= 4, never rev 1!).
        // - Peer Mac C's `peer-C-rev3` MUST arrive on Mac A!
        // - Local person created while on foreign Account B uploads to home Account A upon return.
        await transportA.setAccountState(.available(accountHash: acctA), server: serverA)
        await serviceA.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await serviceA.waitForIdle()

        let rawKeyA = await serviceA.itemNamingKey(forAccountHash: acctA)
        let keyA = try XCTUnwrap(rawKeyA)
        let recordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: keyA)
        let serverRecord = await serverA.itemRecord(named: recordName)
        XCTAssertGreaterThanOrEqual(serverRecord?.item?.metadata.revision ?? 0, 4,
                                    "Returning A->B->A must preserve baseline and merge to rev >= 4, never overwrite with rev 1")
        let localUnderBRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personOnlyB.id.uuidString, key: keyA)
        let localUnderBRecord = await serverA.itemRecord(named: localUnderBRecordName)
        XCTAssertNotNil(localUnderBRecord, "Local card created while on foreign Account B must upload to home Account A upon return")

        XCTAssertEqual(try macA.db.person(person.id)?.role, "peer-C-rev3",
                       "Peer Mac C's edit must arrive after returning A->B->A")
        XCTAssertEqual(try macA.db.person(person.id)?.about, "unsent-from-A",
                       "Unsent Account A edit must survive editing the same person in Account B")

        await serviceC.syncNow(trigger: .poll)
        await serviceC.waitForIdle()
        XCTAssertEqual(try macC.db.person(person.id)?.about, "unsent-from-A",
                       "Peer Mac C must receive Mac A's unsent edit after A->B->A return")
        XCTAssertEqual(try macC.db.person(person.id)?.role, "peer-C-rev3")

        await serviceA.setEnabled(false)
        await serviceC.setEnabled(false)
    }

    func testTypingStartedDuringInFlightItemSaveDefersConflictAndFollowUpRetries() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("typing-retry-a", clock: clock)
        let macB = try makeMac("typing-retry-b", clock: clock)
        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(
            db: macA.db,
            transport: transportA,
            clock: clock,
            itemTypingPauseSeconds: 10.0,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let person = try macA.db.savePerson(
            email: "rio.park@example.com",
            PersonChanges(name: "Rio Park", role: "v1"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        // Mac B advances server to rev 2 so Mac A's upload hits a conflict requiring retry.
        clock.advance(by: 5)
        try macB.db.updatePerson(person.id, PersonChanges(about: "Peer edit"), at: clock.now)
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        // While Mac A's rev-2 saveItem is in flight, the owner starts typing.
        await transportA.setSaveItemHook { outgoing in
            if outgoing.metadata.kind == ItemSyncKind.person {
                await serviceA.setTypingActive(true)
            }
        }

        clock.advance(by: 5)
        try macA.db.updatePerson(person.id, PersonChanges(role: "v2-local"), at: clock.now)
        let savesBefore = await transportA.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }.count
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        let savesAfterConflict = await transportA.saveItemCalls.filter { $0.metadata.kind == ItemSyncKind.person }.count
        XCTAssertEqual(savesAfterConflict, savesBefore + 1,
                       "Conflict retry inside uploadOneItem must yield immediately when owner starts typing")

        // Stop typing and clear hook; after 10 s of quiet the deferred retry completes.
        await transportA.setSaveItemHook(nil)
        await serviceA.setTypingActive(false)
        clock.advance(by: 11.0)
        await serviceA.syncNow(trigger: .itemTypingSettled)
        await serviceA.waitForIdle()

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(person.id)?.role, "v2-local")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testDownloadAudioOnDemandFetchDoesNotApplyItemsAfterRecordingStarts() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("ondemand-recording", clock: clock)
        let store = try await MeetingStore.open(in: EngineDirectory(root: mac.dir.appending(path: "Recordings")))
        defer { Task { try? await store.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { store },
            expectsRecordingStore: true,
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            itemSyncEnabled: true,
            now: { clock.now }
        )

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()
        let rawKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)

        // Put a peer Item on the server.
        let peerPersonID = AppDatabase.personID(for: "ondemand.peer@example.com")
        var peerRecord = ItemRecord(
            kind: ItemSyncKind.person,
            id: peerPersonID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-b")
        )
        peerRecord.setField("email", value: .string("ondemand.peer@example.com"), at: 1_000_000, writer: "mac-b")
        peerRecord.setField("name", value: .string("OnDemand Peer"), at: 1_000_000, writer: "mac-b")
        let peerRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: peerPersonID.uuidString, key: key)
        await server.put(CloudSyncIncomingRecord(
            recordName: peerRecordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: peerRecordName,
                    revision: 1,
                    writer: "mac-b",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: try JSONEncoder().encode(peerRecord)
            ),
            serverRecordArchive: Data("ondemand-etag".utf8)
        ))

        // Start recording while downloadAudioOnDemand's extra fetch is awaiting the network.
        await transport.setFetchHook {
            await service.setRecordingActive(true)
        }

        do {
            try await service.downloadAudioOnDemand(recordingID: UUID(), channel: .mic)
        } catch {
            // Expected: meeting has no audio refs; we only test the in-flight fetch guard.
        }

        // Item must NOT have been applied during recording, and fetch state must have rolled back.
        XCTAssertNil(try mac.db.person(peerPersonID), "On-demand fetch must not apply Items once call recording starts")
        let rollbacks = await transport.rollbackCalls
        XCTAssertGreaterThanOrEqual(rollbacks, 1)

        // Stopping recording resumes the deferred fetch and applies the Item cleanly.
        await service.setRecordingActive(false)
        await service.waitForIdle()
        XCTAssertEqual(try mac.db.person(peerPersonID)?.name, "OnDemand Peer")

        await service.setEnabled(false)
    }

    // MARK: - Independent Review Regression Tests (Items 5, 6, 7 + Helpers)

    func testSingleItemServerRejectionDoesNotBlockOtherItemsWhilePassWideErrorStopsPass() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("per-item-reject", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = makeService(db: mac.db, transport: transport, clock: clock)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()
        let rawKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)

        // Create three dirty people, sort by UUID string (matching `dirtyItemKeys()` order), and
        // reject the FIRST one so two healthy sibling people strictly follow it in the same pass.
        let rawPeople = [
            try mac.db.savePerson(email: "alpha.reject@example.com", PersonChanges(name: "Alpha Reject"), at: clock.now).person,
            try mac.db.savePerson(email: "beta.healthy@example.com", PersonChanges(name: "Beta Healthy"), at: clock.now).person,
            try mac.db.savePerson(email: "charlie.healthy@example.com", PersonChanges(name: "Charlie Healthy"), at: clock.now).person
        ].sorted { $0.id.uuidString < $1.id.uuidString }
        let rejectedPerson = rawPeople[0]
        let sibling1 = rawPeople[1]
        let sibling2 = rawPeople[2]

        let rejectedRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: rejectedPerson.id.uuidString, key: key)
        let sibling1RecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: sibling1.id.uuidString, key: key)
        let sibling2RecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: sibling2.id.uuidString, key: key)

        await transport.setSaveItemHook { outgoing in
            if outgoing.metadata.recordName == rejectedRecordName {
                throw CloudSyncTransportError(domain: "ck", code: CKError.invalidArguments.rawValue, category: .other)
            }
        }

        let savesBeforeRejectPass = await transport.saveItemCalls.count
        await service.localItemsChanged()
        await service.waitForIdle()

        // Item 5: The rejected person MUST be attempted FIRST, and BOTH following siblings MUST still upload!
        let personSavesInPass = await transport.saveItemCalls
            .dropFirst(savesBeforeRejectPass)
            .filter { $0.metadata.kind == ItemSyncKind.person }
        XCTAssertEqual(personSavesInPass.first?.metadata.recordName, rejectedRecordName,
                       "Rejected person must precede the healthy sibling people in the upload queue")
        let serverRejected = await server.itemRecord(named: rejectedRecordName)
        let serverSibling1 = await server.itemRecord(named: sibling1RecordName)
        let serverSibling2 = await server.itemRecord(named: sibling2RecordName)
        XCTAssertNil(serverRejected, "Rejected item should remain unsent")
        XCTAssertNotNil(serverSibling1, "First sibling following rejected item must still upload in the same pass")
        XCTAssertNotNil(serverSibling2, "Second sibling following rejected item must still upload in the same pass")

        // Now clear the per-item hook, create two more dirty people, and inject a pass-wide error
        // (networkTransient) on the very first item save: the pass MUST stop immediately.
        await transport.setSaveItemHook(nil)
        _ = try mac.db.savePerson(
            email: "gamma.passwide@example.com",
            PersonChanges(name: "Gamma"),
            at: clock.now
        )
        _ = try mac.db.savePerson(
            email: "delta.passwide@example.com",
            PersonChanges(name: "Delta"),
            at: clock.now
        )
        let savesBeforePassWide = await transport.saveItemCalls.count
        await transport.queueSaveItemErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient)
        ])

        await service.localItemsChanged()
        await service.waitForIdle()

        let savesAfterPassWide = await transport.saveItemCalls.count
        XCTAssertEqual(savesAfterPassWide, savesBeforePassWide + 1,
                       "Pass-wide transient error must stop remaining item uploads in the pass")

        await service.setEnabled(false)
    }

    func testItemQuotaExceededDoesNotDelayMeetingTextOrAudioUploads() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("item-quota-isolation", clock: clock)
        let store = try await MeetingStore.open(in: EngineDirectory(root: mac.dir.appending(path: "Recordings")))
        defer { Task { try? await store.close() } }

        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = CloudSyncService(
            database: mac.db,
            recordingStore: { store },
            expectsRecordingStore: true,
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.1,
            quotaRetrySeconds: 3600,
            itemSyncEnabled: true,
            now: { clock.now },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        // Make `Item` person uploads hit `quotaExceeded`.
        await transport.setSaveItemHook { outgoing in
            if outgoing.metadata.kind == ItemSyncKind.person {
                throw CloudSyncTransportError(domain: "ck", code: CKError.quotaExceeded.rawValue, category: .quotaExceeded)
            }
        }

        // Create both a dirty Person AND a recorded Meeting M1 (with mic + remote audio).
        _ = try mac.db.savePerson(
            email: "quota.person@example.com",
            PersonChanges(name: "Quota Person"),
            at: clock.now
        )
        let (_, noteID1) = try await recordLocalMeeting(in: mac, store: store, title: "Meeting During Item Quota", at: clock.now)

        await service.recordingBecameReady(noteID: noteID1)
        await service.waitForIdle()

        // Item 6: Item hit quotaExceeded (status shows storage full), YET M1 text AND audio uploaded immediately!
        let status = await service.currentStatus()
        XCTAssertEqual(status.waitReason, CloudSyncStatus.storageFullMessage)
        let sync1 = try XCTUnwrap(try mac.db.syncMeeting(noteID1))
        XCTAssertEqual(sync1.stage, .synced, "Item quotaExceeded must not block meeting text or audio upload")
        XCTAssertEqual(sync1.audioRefs.count, 2, "Both mic and remote audio tracks must upload despite item quota")
        let serverMeeting1 = await server.fetch(since: 0).records.first(where: { $0.recordName == noteID1.uuidString })
        XCTAssertEqual(serverMeeting1?.metadata?.audio.count, 2)

        // Advance only 60 seconds (still inside the 3600 s item quota cooldown) and record a SECOND meeting M2:
        // M2 text and audio must ALSO upload immediately!
        clock.advance(by: 60)
        let (_, noteID2) = try await recordLocalMeeting(in: mac, store: store, title: "Second Meeting During Item Quota", at: clock.now)
        await service.recordingBecameReady(noteID: noteID2)
        await service.waitForIdle()

        let sync2 = try XCTUnwrap(try mac.db.syncMeeting(noteID2))
        XCTAssertEqual(sync2.stage, .synced, "Subsequent meeting must not wait for item quota cooldown")
        XCTAssertEqual(sync2.audioRefs.count, 2)
        let serverMeeting2 = await server.fetch(since: 0).records.first(where: { $0.recordName == noteID2.uuidString })
        XCTAssertEqual(serverMeeting2?.metadata?.audio.count, 2)

        await service.setEnabled(false)
    }

    func testUnknownTopLevelAndContentSectionsSurviveEditOnOlderVersion() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("unknown-sections", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-old")
        let service = makeService(db: mac.db, transport: transport, clock: clock)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()
        let rawKey = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key = try XCTUnwrap(rawKey)

        // Seed a server Item JSON payload from a newer Since version containing unknown top-level
        // sections (`futureLinks`, `futureRevisionMeta`), an unknown section inside `content`
        // (`futureBlocks`), AND an unknown field inside `content.fields` (`futureBadge`).
        let personID = AppDatabase.personID(for: "future.schema@example.com")
        let recordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID.uuidString, key: key)
        var baseRecord = ItemRecord(
            kind: ItemSyncKind.person,
            id: personID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "future-mac")
        )
        baseRecord.setField("email", value: .string("future.schema@example.com"), at: 1_000_000, writer: "future-mac")
        baseRecord.setField("name", value: .string("Original Future Name"), at: 1_000_000, writer: "future-mac")
        baseRecord.setField("futureBadge", value: .string("gold"), at: 1_000_000, writer: "future-mac")
        let baseData = try JSONEncoder().encode(baseRecord)
        var futurePayloadObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        futurePayloadObject["futureLinks"] = [
            ["id": "lnk-1", "weight": 2],
            ["id": "lnk-2", "weight": 5]
        ]
        futurePayloadObject["futureRevisionMeta"] = [
            "tag": "v9",
            "active": true
        ]
        var contentDict = try XCTUnwrap(futurePayloadObject["content"] as? [String: Any])
        contentDict["futureBlocks"] = ["alpha", "beta"]
        futurePayloadObject["content"] = contentDict
        let rawFutureJSON = try JSONSerialization.data(withJSONObject: futurePayloadObject, options: [.sortedKeys])

        await server.put(CloudSyncIncomingRecord(
            recordName: recordName,
            recordType: CloudSyncSchema.itemRecordType,
            item: CloudSyncIncomingItem(
                metadata: SyncItemMetadata(
                    recordName: recordName,
                    format: 1,
                    minReader: 1,
                    revision: 1,
                    writer: "future-mac",
                    kind: ItemSyncKind.person
                ),
                inlinePayload: rawFutureJSON
            ),
            serverRecordArchive: Data("future-sections-etag".utf8)
        ))

        // Older Mac fetches the record, edits `name`, and uploads rev 2.
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()
        XCTAssertEqual(try mac.db.person(personID)?.name, "Original Future Name")

        clock.advance(by: 10)
        try mac.db.updatePerson(personID, PersonChanges(name: "Edited On Older Mac"), at: clock.now)
        await service.localItemsChanged()
        await service.waitForIdle()

        // Item 7: Server's new JSON payload must preserve ALL unknown top-level, content, and field sections verbatim!
        let updatedRecord = await server.itemRecord(named: recordName)
        XCTAssertEqual(updatedRecord?.item?.metadata.revision, 2)
        let uploadedBytes = try XCTUnwrap(updatedRecord?.item?.inlinePayload)
        let uploadedJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: uploadedBytes) as? [String: Any])

        // Check unknown top-level sections.
        let futureLinks = try XCTUnwrap(uploadedJSON["futureLinks"] as? [[String: Any]])
        XCTAssertEqual(futureLinks.count, 2)
        XCTAssertEqual(futureLinks[0]["id"] as? String, "lnk-1")
        XCTAssertEqual(futureLinks[0]["weight"] as? Int, 2)
        XCTAssertEqual(futureLinks[1]["id"] as? String, "lnk-2")
        XCTAssertEqual(futureLinks[1]["weight"] as? Int, 5)
        let futureMeta = try XCTUnwrap(uploadedJSON["futureRevisionMeta"] as? [String: Any])
        XCTAssertEqual(futureMeta["tag"] as? String, "v9")
        XCTAssertEqual(futureMeta["active"] as? Bool, true)

        // Check unknown section inside `content` + unknown field + updated `name`.
        let contentObj = try XCTUnwrap(uploadedJSON["content"] as? [String: Any])
        XCTAssertEqual(contentObj["futureBlocks"] as? [String], ["alpha", "beta"])
        let fieldsObj = try XCTUnwrap(contentObj["fields"] as? [String: Any])
        let badgeObj = try XCTUnwrap(fieldsObj["futureBadge"] as? [String: Any])
        XCTAssertEqual(badgeObj["value"] as? String, "gold")
        let nameObj = try XCTUnwrap(fieldsObj["name"] as? [String: Any])
        XCTAssertEqual(nameObj["value"] as? String, "Edited On Older Mac")

        await service.setEnabled(false)
    }

    // MARK: - Round 2 P1 Regression Tests

    func testKeyRotationSucceedsWhenOwnerEmailsSyncedOnSecondMac() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("owner-emails-rotate-a", clock: clock)
        let macB = try makeMac("owner-emails-rotate-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Sync `ownerEmails` (which has empty `fieldStamps`) plus a person on both Macs under key1.
        let event = CalendarEvent(
            calendarItemExternalID: "cal-owner-key-rotate",
            occurrenceStart: clock.now,
            calendarID: "cal-1",
            calendarTitle: "Work",
            title: "Sync",
            start: clock.now,
            end: clock.now.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: [],
            participants: [],
            ownerEmails: ["owner.rotate@example.com"]
        )
        try await macB.db.writer.write { db in
            _ = try AppDatabase.reconcilePeople([event], enabledIDs: ["cal-1"], at: clock.now, in: db)
        }
        let person = try macA.db.savePerson(
            email: "peer.rotate@example.com",
            PersonChanges(name: "Peer Rotate", role: "v1"),
            at: clock.now
        ).person
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        XCTAssertEqual(
            try macB.db.syncItemState(kind: ItemSyncKind.ownerEmails, id: ItemSyncKind.ownerEmailsID)?.serverRevision,
            1
        )
        let rawKey1 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Mac B goes offline; server zone wiped; Mac A recovers with key2.
        await serviceB.setEnabled(false)
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        clock.advance(by: 5)
        try macA.db.updatePerson(person.id, PersonChanges(role: "v2-after-reset"), at: clock.now)
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let rawKey2 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)
        XCTAssertNotEqual(key1, key2)

        // Mac B reconnects with normal fetch: `requeueSyncItemsAfterKeyReset` must encode empty
        // `fieldStamps` for `ownerEmails` as `"{}"` (never NULL) and adopt `key2` cleanly!
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let adoptedKeyB = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        XCTAssertEqual(adoptedKeyB, key2, "ownerEmails row must not break requeueSyncItemsAfterKeyReset or key adoption")
        XCTAssertEqual(try macB.db.person(person.id)?.role, "v2-after-reset")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testUnknownItemKeyCheckNetworkFailureDoesNotDuplicateRecordUnderOldKeyEvenAfterRestart() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("unknown-item-net-a", clock: clock)
        let macB = try makeMac("unknown-item-net-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let person = try macA.db.savePerson(
            email: "retry.keycheck@example.com",
            PersonChanges(name: "Retry KeyCheck", role: "v1"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let rawKey1 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Mac A resets zone and establishes key2 + edits `role`.
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        clock.advance(by: 10)
        try macA.db.updatePerson(person.id, PersonChanges(role: "v2-mac-a"), at: clock.now)
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let rawKey2 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)
        XCTAssertNotEqual(key1, key2)

        // Mac B edits `about` and uploads via `.localChange` (hits `.unknownItem` on stale archive),
        // while a transient network error interrupts `fetchItem("item-key")`!
        await transportB.setFetchItemHook { recordName in
            if recordName == CloudSyncSchema.namingKeyRecordName {
                throw CloudSyncTransportError(
                    domain: "ck",
                    code: CKError.networkFailure.rawValue,
                    category: .networkTransient,
                    retryAfterSeconds: 0.02
                )
            }
        }
        clock.advance(by: 10)
        try macB.db.updatePerson(person.id, PersonChanges(about: "edit-from-b"), at: clock.now)
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        // Server MUST NOT have any duplicate person record under old key1!
        let oldRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key1)
        let duplicateUnderOldKey = await server.itemRecord(named: oldRecordName)
        XCTAssertNil(duplicateUnderOldKey, "Transient error checking item-key must never fall through to inserting under old key1")

        // Simulate full app restart on Mac B, still triggering upload-first `.localChange`, now with network healthy:
        // stale archive MUST still be intact so Mac B hits `.unknownItem` again, detects key2, merges, and publishes under key2!
        await serviceB.setEnabled(false)
        await serviceB.waitForIdle()
        let reopenedB = try reopenMac(macB)
        let restartedTransportB = FakeCloudTransport(server: server, clientID: "mac-b-restarted")
        let restartedServiceB = makeService(db: reopenedB, transport: restartedTransportB, clock: clock)
        await restartedServiceB.setEnabled(true, trigger: .localChange)
        await restartedServiceB.waitForIdle()

        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let serverPeople = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        let expectedNewName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key2)
        XCTAssertEqual(serverPeople.map(\.recordName), [expectedNewName], "Server must hold only one person record under key2")
        XCTAssertEqual(try macA.db.person(person.id)?.role, "v2-mac-a")
        XCTAssertEqual(try macA.db.person(person.id)?.about, "edit-from-b")
        XCTAssertEqual(try reopenedB.person(person.id)?.role, "v2-mac-a")
        XCTAssertEqual(try reopenedB.person(person.id)?.about, "edit-from-b")

        await serviceA.setEnabled(false)
        await restartedServiceB.setEnabled(false)
    }

    func testAccountSwitchABANeverLeaksAItemsToBAndDeliversAccumulatedAEditsOnReturn() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("aba-strict-a", clock: clock)
        let macC = try makeMac("aba-strict-c", clock: clock)

        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-strict")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-strict")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transportA = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: acctA))
        let transportC = FakeCloudTransport(server: serverA, clientID: "mac-c", accountState: .available(accountHash: acctA))
        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceC = makeService(db: macC.db, transport: transportC, clock: clock)

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceC.setEnabled(true, trigger: .startup)
        await serviceC.waitForIdle()

        // Create TWO synced people in Account A:
        // - `cleanPerson`: clean (no unsent edits) when leaving Account A.
        // - `dirtyPerson`: has an UNSENT edit to `about` when leaving Account A.
        let photoA = Data(repeating: 0x1A, count: 256)
        let photoB = Data(repeating: 0x2B, count: 256)
        let cleanPerson = try macA.db.savePerson(
            email: "clean.switch@example.com",
            PersonChanges(name: "Clean Switch", about: "about-in-A"),
            at: clock.now
        ).person
        try macA.db.setPersonPhoto(cleanPerson.id, jpeg: photoA, at: clock.now)

        let dirtyPerson = try macA.db.savePerson(
            email: "dirty.switch@example.com",
            PersonChanges(name: "Dirty Switch", about: "orig-A"),
            at: clock.now
        ).person

        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceC.syncNow(trigger: .poll)
        await serviceC.waitForIdle()

        // Make an UNSENT edit to `dirtyPerson.about` in Account A before switching to B.
        clock.advance(by: 5)
        try macA.db.updatePerson(dirtyPerson.id, PersonChanges(about: "unsent-A-same-field"), at: clock.now)

        // Switch A -> B.
        await transportA.setAccountState(.available(accountHash: acctB), server: serverB)
        await serviceA.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await serviceA.waitForIdle()

        // Under Account B: edit Account A's cards AND create a new Account B card.
        clock.advance(by: 5)
        try macA.db.updatePerson(cleanPerson.id, PersonChanges(about: "edited-clean-while-on-B"), at: clock.now)
        try macA.db.setPersonPhoto(cleanPerson.id, jpeg: photoB, at: clock.now)
        try macA.db.updatePerson(dirtyPerson.id, PersonChanges(about: "edited-dirty-while-on-B"), at: clock.now)
        try macA.db.setPersonPhoto(dirtyPerson.id, jpeg: photoB, at: clock.now)
        let createdUnderB = try macA.db.savePerson(
            email: "created.under.b@example.com",
            PersonChanges(name: "Created Under B", about: "B-only-secret"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        // Under foreign Account B: ZERO items and ZERO naming keys reach Server B!
        let rawKeyB = await serviceA.itemNamingKey(forAccountHash: acctB)
        XCTAssertNil(rawKeyB, "Foreign Account B must never create an item naming key")
        let serverBItems = await serverB.itemRecords()
        XCTAssertTrue(serverBItems.isEmpty, "Server B must receive ZERO items under the one-home-account rule")
        XCTAssertEqual(macA.db.itemSyncHomeAccountHash(), acctA)

        // Switch B -> A: ALL edits and newly created local cards made while on B upload to home Server A and reach Peer Mac C.
        await transportA.setAccountState(.available(accountHash: acctA), server: serverA)
        await serviceA.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await serviceA.waitForIdle()

        await serviceC.syncNow(trigger: .poll)
        await serviceC.waitForIdle()

        XCTAssertEqual(try macC.db.person(cleanPerson.id)?.about, "edited-clean-while-on-B")
        XCTAssertEqual(try macC.db.personPhoto(cleanPerson.id), photoB)
        XCTAssertEqual(try macC.db.person(dirtyPerson.id)?.about, "edited-dirty-while-on-B")
        XCTAssertEqual(try macC.db.personPhoto(dirtyPerson.id), photoB)
        XCTAssertEqual(try macC.db.person(createdUnderB.id)?.name, "Created Under B", "Local card created while on foreign Account B uploads to home Account A upon return")
        XCTAssertEqual(macA.db.itemSyncHomeAccountHash(), acctA)

        await serviceA.setEnabled(false)
        await serviceC.setEnabled(false)
    }

    // MARK: - QA Blocking Regression Tests (Deferred Key Rotation & Post-Deletion Re-Enable)

    func testDeferredItemsWithRotatedKeySurviveRestartAtKeyAdoptionFor300People() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("deferred-keyrot-300-a", clock: clock)
        let macB = try makeMac("deferred-keyrot-300-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)

        // Capture an atomic SQLite snapshot of Mac B's database at the exact instant the rotated
        // naming key is adopted from the deferred queue (before any of the 300 deferred people apply).
        let crashSnapshotURL = root.appending(path: "deferred-keyrot-300-b-crash.sqlite")
        let capturedCrashCopy = LockedFlag()
        let armCrashCapture = LockedFlag()
        let serviceB = CloudSyncService(
            database: macB.db,
            recordingStore: { nil },
            expectsRecordingStore: false,
            transportFactory: { transportB },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.1,
            itemSyncEnabled: true,
            itemTypingPauseSeconds: 10.0,
            now: { clock.now },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            log: { event in
                guard event.kind == .itemKeyAdopted else { return }
                // Second key adoption is key2 during deferred drain; snapshot DB immediately!
                if !armCrashCapture.claim() && capturedCrashCopy.claim() {
                    if let copyQueue = try? DatabaseQueue(path: crashSnapshotURL.path) {
                        try? macB.db.writer.backup(to: copyQueue)
                    }
                }
            }
        )

        // Converge both Macs on key1 with an initial person.
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        _ = try macA.db.savePerson(
            email: "seed.person@example.com",
            PersonChanges(name: "Seed Person"),
            at: clock.now
        )
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let rawKey1 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Encrypted data key reset on Mac A creates key2.
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        let rawKey2 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)
        XCTAssertNotEqual(key1, key2)

        // Populate 300 distinct people on the server under key2.
        var expectedPersonIDs: [UUID] = []
        expectedPersonIDs.reserveCapacity(300)
        for index in 0..<300 {
            let email = String(format: "batch.person.%03d@example.com", index)
            let personID = AppDatabase.personID(for: email)
            expectedPersonIDs.append(personID)
            var record = ItemRecord(
                kind: ItemSyncKind.person,
                id: personID.uuidString,
                version: ItemSyncVersion(revision: 1, writer: "mac-a")
            )
            record.setField("email", value: .string(email), at: 2_000_000 + Int64(index), writer: "mac-a")
            record.setField("name", value: .string("Person \(index)"), at: 2_000_000 + Int64(index), writer: "mac-a")
            let recordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID.uuidString, key: key2)
            await server.put(CloudSyncIncomingRecord(
                recordName: recordName,
                recordType: CloudSyncSchema.itemRecordType,
                item: CloudSyncIncomingItem(
                    metadata: SyncItemMetadata(
                        recordName: recordName,
                        revision: 1,
                        writer: "mac-a",
                        kind: ItemSyncKind.person
                    ),
                    inlinePayload: try JSONEncoder().encode(record)
                ),
                serverRecordArchive: Data("etag-300-\(index)".utf8)
            ))
        }

        // Mac B polls while actively typing: `[item-key(key2), 300 people]` are durably held in
        // `sync_deferred_item` and the fetch cursor advances past all of them.
        await serviceB.setTypingActive(true)
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertNil(try macB.db.person(expectedPersonIDs[0]), "Held items must not apply during typing")

        // Typing stops and quiet period elapses -> Mac B starts draining, adopts key2, and our
        // log hook snapshots the database right at key adoption.
        await serviceB.setTypingActive(false)
        clock.advance(by: 11.0)
        await serviceB.syncNow(trigger: .itemTypingSettled)
        await serviceB.waitForIdle()

        XCTAssertTrue(FileManager.default.fileExists(atPath: crashSnapshotURL.path),
                      "Database snapshot must be captured right at rotated key adoption")

        // Reopen the crashed snapshot DB on a fresh service whose transport cursor is ALREADY past
        // all 300 server records (server returns 0 changes on fetch): all 300 people must still arrive!
        let recoveredDB = try AppDatabase(url: crashSnapshotURL, syncClock: { clock.now }, itemSyncEnabled: true)
        let recoveredTransport = FakeCloudTransport(server: server, clientID: "mac-b-recovered")
        await recoveredTransport.seedCursorToLatest()
        let recoveredService = makeService(db: recoveredDB, transport: recoveredTransport, clock: clock)

        await recoveredService.setEnabled(true, trigger: .startup)
        await recoveredService.waitForIdle()

        var arrivedCount = 0
        for personID in expectedPersonIDs {
            if try recoveredDB.person(personID) != nil {
                arrivedCount += 1
            }
        }
        XCTAssertEqual(arrivedCount, 300,
                       "All 300 deferred people must arrive after restarting right at rotated key adoption")
        let remainingDeferred = try recoveredDB.syncStateValues(
            withPrefix: "sync_deferred_item:\(FakeCloudTransport.defaultAccountHash):"
        )
        XCTAssertTrue(remainingDeferred.isEmpty)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
        await recoveredService.setEnabled(false)
    }

    func testDeferredItemsWithRotatedKeyRecoverAfterMidQueueDatabaseWriteFailure() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("deferred-midfail-a", clock: clock)
        let macB = try makeMac("deferred-midfail-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(
            db: macB.db,
            transport: transportB,
            clock: clock,
            itemTypingPauseSeconds: 10.0,
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Key reset on Mac A establishes key2.
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
        ])
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        let rawKey2 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)

        // Put 6 people under key2 and identify the 3rd one in `orderedIncomingItems` (sorted by recordName).
        var entries: [(id: UUID, recordName: String)] = []
        for index in 0..<6 {
            let email = "midfail.person.\(index)@example.com"
            let personID = AppDatabase.personID(for: email)
            var record = ItemRecord(
                kind: ItemSyncKind.person,
                id: personID.uuidString,
                version: ItemSyncVersion(revision: 1, writer: "mac-a")
            )
            record.setField("email", value: .string(email), at: 2_000_000 + Int64(index), writer: "mac-a")
            record.setField("name", value: .string("MidFail \(index)"), at: 2_000_000 + Int64(index), writer: "mac-a")
            let recordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: personID.uuidString, key: key2)
            entries.append((id: personID, recordName: recordName))
            await server.put(CloudSyncIncomingRecord(
                recordName: recordName,
                recordType: CloudSyncSchema.itemRecordType,
                item: CloudSyncIncomingItem(
                    metadata: SyncItemMetadata(
                        recordName: recordName,
                        revision: 1,
                        writer: "mac-a",
                        kind: ItemSyncKind.person
                    ),
                    inlinePayload: try JSONEncoder().encode(record)
                ),
                serverRecordArchive: Data("etag-midfail-\(index)".utf8)
            ))
        }
        let orderedEntries = entries.sorted { $0.recordName < $1.recordName }
        let failingPersonID = orderedEntries[2].id

        // Mac B polls while typing -> `[item-key(key2), 6 people]` persisted to `sync_deferred_item`,
        // fetch cursor advances past all of them.
        await serviceB.setTypingActive(true)
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        // Inject a SQLite write failure specifically on the 3rd person in the deferred queue.
        try await macB.db.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_third_deferred_person
                BEFORE INSERT ON people
                WHEN new.id = '\(failingPersonID.uuidString)'
                BEGIN
                    SELECT RAISE(ABORT, 'simulated mid-queue db failure');
                END;
                """)
        }

        // Stop typing and drain: key2 is adopted, first 2 people apply, 3rd person fails mid-queue.
        await serviceB.setTypingActive(false)
        clock.advance(by: 11.0)
        await serviceB.syncNow(trigger: .itemTypingSettled)
        await serviceB.waitForIdle()

        XCTAssertNotNil(try macB.db.person(orderedEntries[0].id))
        XCTAssertNotNil(try macB.db.person(orderedEntries[1].id))
        XCTAssertNil(try macB.db.person(failingPersonID))

        // Remove the injected write failure and run another pass (server cursor already past all 6):
        // remaining 4 deferred people MUST still be on disk and ALL 6 must arrive!
        try await macB.db.writer.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS fail_third_deferred_person")
        }
        clock.advance(by: 1.0)
        await serviceB.syncNow(trigger: .manual)
        await serviceB.waitForIdle()

        var arrived = 0
        for entry in orderedEntries {
            if try macB.db.person(entry.id) != nil {
                arrived += 1
            }
        }
        XCTAssertEqual(arrived, 6, "All 6 deferred people must arrive once mid-queue DB write failure clears")

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    func testEditsAfterUserDeletedZoneAndReEnableUploadOnSingleMac() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("post-delete-single", clock: clock)
        let server = FakeCloudServer()
        let transport = FakeCloudTransport(server: server, clientID: "mac-a")
        let service = makeService(db: mac.db, transport: transport, clock: clock)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        // Sync a person under key1.
        let person = try mac.db.savePerson(
            email: "recreate.single@example.com",
            PersonChanges(name: "Single Recreate", role: "v1"),
            at: clock.now
        ).person
        await service.localItemsChanged()
        await service.waitForIdle()
        let rawKey1 = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Path A: iCloud data deleted -> Mac receives `userDeletedZone` (sync turns OFF) -> user re-enables sync -> edits person.
        await server.clear()
        await transport.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.userDeletedZone.rawValue, category: .userDeletedZone)
        ])
        await service.syncNow(trigger: .poll)
        await service.waitForIdle()
        let disabledStatus = await service.currentStatus()
        XCTAssertTrue(disabledStatus.disabledByRemoteDeletion)

        await service.setEnabled(true, trigger: .toggleOn)
        await service.waitForIdle()
        clock.advance(by: 5)
        try mac.db.updatePerson(person.id, PersonChanges(role: "v2-after-delete"), at: clock.now)
        await service.localItemsChanged()
        await service.waitForIdle()

        let rawKey2 = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key2 = try XCTUnwrap(rawKey2)
        XCTAssertNotEqual(key1, key2)
        let expectedName2 = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key2)
        let serverRecord2 = await server.itemRecord(named: expectedName2)
        XCTAssertNotNil(serverRecord2, "Edited person must upload under newly created key after userDeletedZone + re-enable")
        let statusAfterPathA = await service.currentStatus()
        XCTAssertNil(statusAfterPathA.waitReason)

        // Path B: Zone deleted & recreated empty while sync did NOT receive `userDeletedZone`
        // (Mac still holds cached key2 + stale serverArchive -> upload hits `.unknownItem` and confirms `item-key` is absent!).
        await server.clear()
        clock.advance(by: 5)
        try mac.db.updatePerson(person.id, PersonChanges(role: "v3-after-silent-clear"), at: clock.now)
        await service.localItemsChanged()
        await service.waitForIdle()

        let rawKey3 = await service.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key3 = try XCTUnwrap(rawKey3)
        XCTAssertNotEqual(key2, key3, "Confirmed missing item-key after unknownItem must trigger fresh insert-only key creation")
        let expectedName3 = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: key3)
        let serverRecord3 = await server.itemRecord(named: expectedName3)
        XCTAssertNotNil(serverRecord3, "Edited person must upload under key3 when server confirms item-key is absent")
        let statusAfterPathB = await service.currentStatus()
        XCTAssertNil(statusAfterPathB.waitReason)

        await service.setEnabled(false)
    }

    func testEditsAfterUserDeletedZoneAndReEnableConvergeAcrossTwoMacsWithInsertOnlyKeyRace() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("post-delete-two-a", clock: clock)
        let macB = try makeMac("post-delete-two-b", clock: clock)

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")

        let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock)

        // Both Macs sync the same person under key1.
        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        let person = try macA.db.savePerson(
            email: "two.mac.recreate@example.com",
            PersonChanges(name: "Two Mac Recreate", role: "v1", about: "orig"),
            at: clock.now
        ).person
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(person.id)?.role, "v1")

        let rawKey1 = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let key1 = try XCTUnwrap(rawKey1)

        // Delete all iCloud data on server. Mac A receives `userDeletedZone` (sync turns OFF);
        // Mac B is turned OFF manually without ever receiving `userDeletedZone` (still holds stale key1 + serverArchive).
        await serviceB.setEnabled(false)
        await serviceB.waitForIdle()
        await server.clear()
        await transportA.queueFetchErrors([
            CloudSyncTransportError(domain: "ck", code: CKError.userDeletedZone.rawValue, category: .userDeletedZone)
        ])
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        // Both Macs re-enable sync and edit DIFFERENT fields on the previously synced person,
        // then sync concurrently so both race to recreate `item-key` insert-only.
        clock.advance(by: 10)
        try macA.db.updatePerson(person.id, PersonChanges(role: "edited-on-A"), at: clock.now)
        clock.advance(by: 10)
        try macB.db.updatePerson(person.id, PersonChanges(about: "edited-on-B"), at: clock.now)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await serviceA.setEnabled(true, trigger: .toggleOn)
                await serviceA.waitForIdle()
            }
            group.addTask {
                await serviceB.setEnabled(true, trigger: .toggleOn)
                await serviceB.waitForIdle()
            }
        }

        // One convergence poll on each Mac.
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        await serviceA.syncNow(trigger: .poll)
        await serviceA.waitForIdle()

        let rawKeyA = await serviceA.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let rawKeyB = await serviceB.itemNamingKey(forAccountHash: FakeCloudTransport.defaultAccountHash)
        let finalKeyA = try XCTUnwrap(rawKeyA)
        let finalKeyB = try XCTUnwrap(rawKeyB)
        XCTAssertNotEqual(finalKeyA, key1)
        XCTAssertEqual(finalKeyA, finalKeyB, "Both Macs racing after iCloud data deletion must adopt the first saved naming key")

        let serverKeys = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.namingKey }
        XCTAssertEqual(serverKeys.count, 1)
        let serverPeople = await server.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        let expectedRecordName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: person.id.uuidString, key: finalKeyA)
        XCTAssertEqual(serverPeople.map(\.recordName), [expectedRecordName], "Server must hold exactly one person record with zero duplicates")

        // Both edits must survive on both Macs with clean status!
        XCTAssertEqual(try macA.db.person(person.id)?.role, "edited-on-A")
        XCTAssertEqual(try macA.db.person(person.id)?.about, "edited-on-B")
        XCTAssertEqual(try macB.db.person(person.id)?.role, "edited-on-A")
        XCTAssertEqual(try macB.db.person(person.id)?.about, "edited-on-B")
        XCTAssertEqual(try macA.db.people().count, 1)
        XCTAssertEqual(try macB.db.people().count, 1)
        let statusA = await serviceA.currentStatus()
        let statusB = await serviceB.currentStatus()
        XCTAssertNil(statusA.waitReason)
        XCTAssertNil(statusB.waitReason)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Stale-Key Non-Canonical Merge Regression Tests (K7 / K8 / K9)

    /// Deterministically picks a fictional person email whose HMAC recordName under `oldKey`
    /// sorts strictly before (`oldFirst == true`) or after (`oldFirst == false`) its recordName under `newKey`.
    private func findPersonEmailForHMACOrder(
        prefix: String,
        oldKey: Data,
        newKey: Data,
        oldFirst: Bool
    ) -> (email: String, id: UUID) {
        for index in 0..<2048 {
            let email = "\(prefix).\(index)@example.com"
            let id = AppDatabase.personID(for: email)
            let oldName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: id.uuidString, key: oldKey)
            let newName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: id.uuidString, key: newKey)
            if (oldName < newName) == oldFirst {
                return (email, id)
            }
        }
        fatalError("Failed to find deterministic HMAC ordering for \(prefix)")
    }

    /// Deterministically picks a space UUID whose HMAC recordName under `oldKey` sorts strictly
    /// before (`oldFirst == true`) or after (`oldFirst == false`) its recordName under `newKey`.
    private func findSpaceIDForHMACOrder(
        oldKey: Data,
        newKey: Data,
        oldFirst: Bool
    ) -> UUID {
        for _ in 0..<2048 {
            let id = UUID()
            let oldName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.space, id: id.uuidString, key: oldKey)
            let newName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.space, id: id.uuidString, key: newKey)
            if (oldName < newName) == oldFirst {
                return id
            }
        }
        fatalError("Failed to find deterministic space HMAC ordering")
    }

    func testStaleHeldOldKeyCardOnlyNeverOverwritesNewKeyEditAndPreservesPeerOtherFieldEdit() async throws {
        for editOtherFieldOnB in [false, true] {
            let clock = TestClock(baseTime)
            let macA = try makeMac("stale-old-only-a-\(editOtherFieldOnB)", clock: clock)
            let macB = try makeMac("stale-old-only-b-\(editOtherFieldOnB)", clock: clock)
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
            let serviceB = makeService(
                db: macB.db,
                transport: transportB,
                clock: clock,
                itemTypingPauseSeconds: 10.0,
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
            )

            await serviceA.setEnabled(true, trigger: .startup)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true, trigger: .startup)
            await serviceB.waitForIdle()

            // Converge both Macs on v1 under key1.
            let person = try macA.db.savePerson(
                email: "held.old.only@example.com",
                PersonChanges(name: "v1"),
                at: clock.now
            ).person
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()

            // Mac A publishes v2 under key1; Mac B holds v2 in `sync_deferred_item` while typing.
            clock.advance(by: 5)
            try macA.db.updatePerson(person.id, PersonChanges(name: "v2"), at: clock.now)
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()

            await serviceB.setTypingActive(true)
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()

            // Key reset on Mac A -> recreates zone with key2 and renames person to v3!
            await server.clear()
            await transportA.queueFetchErrors([
                CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
            ])
            await serviceA.syncNow(trigger: .poll)
            await serviceA.waitForIdle()
            clock.advance(by: 5)
            try macA.db.updatePerson(person.id, PersonChanges(name: "v3"), at: clock.now)
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()

            if editOtherFieldOnB {
                clock.advance(by: 5)
                try macB.db.updatePerson(person.id, PersonChanges(role: "B-side role"), at: clock.now)
            }

            // Typing settles on Mac B -> Mac B fetches [item-key(key2), v3(key2)] and drains held v2(key1).
            await serviceB.setTypingActive(false)
            clock.advance(by: 11)
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()
            for _ in 0..<3 {
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()
                await serviceA.syncNow(trigger: .poll)
                await serviceA.waitForIdle()
            }

            XCTAssertEqual(try macA.db.person(person.id)?.name, "v3", "v3 must never be overwritten by held old-key v2")
            XCTAssertEqual(try macB.db.person(person.id)?.name, "v3", "Mac B must keep v3 over held old-key v2")
            if editOtherFieldOnB {
                XCTAssertEqual(try macA.db.person(person.id)?.role, "B-side role")
                XCTAssertEqual(try macB.db.person(person.id)?.role, "B-side role")
            }

            // Follow-up edit on Mac B must NOT overwrite v3 on either Mac.
            clock.advance(by: 5)
            try macB.db.updatePerson(person.id, PersonChanges(about: "after-drain"), at: clock.now)
            await serviceB.localItemsChanged()
            await serviceB.waitForIdle()
            await serviceA.syncNow(trigger: .poll)
            await serviceA.waitForIdle()

            XCTAssertEqual(try macA.db.person(person.id)?.name, "v3")
            XCTAssertEqual(try macB.db.person(person.id)?.name, "v3")
            XCTAssertEqual(try macA.db.person(person.id)?.about, "after-drain")

            // Stale-key deletion tombstone must never delete a live local card.
            let oldKeyRecordName = "stale-tombstone-\(UUID().uuidString)"
            var staleTombstone = ItemRecord(
                kind: ItemSyncKind.person,
                id: person.id.uuidString,
                version: ItemSyncVersion(revision: 99, writer: "mac-a")
            )
            staleTombstone.tombstone = ItemTombstone(deletedAt: AppDatabase.syncMicroseconds(clock.now) + 1_000_000, writer: "mac-a")
            await server.put(CloudSyncIncomingRecord(
                recordName: oldKeyRecordName,
                recordType: CloudSyncSchema.itemRecordType,
                item: CloudSyncIncomingItem(
                    metadata: SyncItemMetadata(
                        recordName: oldKeyRecordName,
                        revision: 99,
                        writer: "mac-a",
                        deletedAt: AppDatabase.timestamp(clock.now),
                        kind: ItemSyncKind.person
                    ),
                    inlinePayload: try JSONEncoder().encode(staleTombstone)
                ),
                serverRecordArchive: Data("stale-tombstone-etag".utf8)
            ))
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()
            XCTAssertEqual(try macB.db.person(person.id)?.name, "v3", "Stale-key tombstone must not delete live local card")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    func testStaleHeldOldAndNewKeyCardsConvergeInBothDeterministicOrdersWithAndWithoutLocalOtherFieldEdit() async throws {
        for oldFirst in [true, false] {
            for editOtherFieldOnB in [false, true] {
                let tag = "held-both-\(oldFirst ? "oldFirst" : "newFirst")-\(editOtherFieldOnB)"
                let clock = TestClock(baseTime)
                let macA = try makeMac("\(tag)-a", clock: clock)
                let macB = try makeMac("\(tag)-b", clock: clock)
                let server = FakeCloudServer()
                let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
                let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
                let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
                let serviceB = makeService(
                    db: macB.db,
                    transport: transportB,
                    clock: clock,
                    itemTypingPauseSeconds: 10.0,
                    sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
                )

                // Pre-pick key1 and key2 deterministically so we can pick a person email with
                // exact recordName ordering (`oldName < newName` vs `newName < oldName`).
                let key1 = CloudSyncSchema.generateNamingKey()
                let key2 = CloudSyncSchema.generateNamingKey()
                let chosen = findPersonEmailForHMACOrder(prefix: "order.\(tag)", oldKey: key1, newKey: key2, oldFirst: oldFirst)

                // Seed key1 on server before startup so both Macs adopt key1.
                await server.put(CloudSyncIncomingRecord(
                    recordName: CloudSyncSchema.namingKeyRecordName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: CloudSyncSchema.namingKeyRecordName, revision: 1, writer: "seed", kind: ItemSyncKind.namingKey),
                        inlinePayload: try JSONEncoder().encode(SyncItemNamingKeyPayload(key: key1))
                    ),
                    serverRecordArchive: Data("key1-etag".utf8)
                ))
                await serviceA.setEnabled(true, trigger: .startup)
                await serviceA.waitForIdle()
                await serviceB.setEnabled(true, trigger: .startup)
                await serviceB.waitForIdle()

                // Converge both Macs on v1 plus an unknown-kind record under key1.
                let person = try macA.db.savePerson(email: chosen.email, PersonChanges(name: "v1"), at: clock.now).person
                XCTAssertEqual(person.id, chosen.id)
                await serviceA.localItemsChanged()
                await serviceA.waitForIdle()

                let unknownOldName = CloudSyncSchema.itemRecordName(kind: "futureCard", id: "fc-1", key: key1)
                let unknownOldRec = ItemRecord(kind: "futureCard", id: "fc-1", version: ItemSyncVersion(revision: 2, writer: "future-mac"))
                let unknownOldBytes = try JSONEncoder().encode(unknownOldRec)
                await server.put(CloudSyncIncomingRecord(
                    recordName: unknownOldName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: unknownOldName, revision: 2, writer: "future-mac", kind: "futureCard"),
                        inlinePayload: unknownOldBytes
                    ),
                    serverRecordArchive: Data("unk-old-etag".utf8)
                ))
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()

                // Mac A updates to v2 and adds an old-only person `r`; Mac B holds them while typing!
                clock.advance(by: 5)
                try macA.db.updatePerson(person.id, PersonChanges(name: "v2"), at: clock.now)
                let oldOnlyPerson = try macA.db.savePerson(email: "oldonly.\(tag)@example.com", PersonChanges(name: "Old Only"), at: clock.now).person
                await serviceA.localItemsChanged()
                await serviceA.waitForIdle()

                await serviceB.setTypingActive(true)
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()

                // Server zone recreated with explicit key2, Mac A updates to v3 under key2, and server gets new-key unknownCard rev 1.
                await server.clear()
                await server.put(CloudSyncIncomingRecord(
                    recordName: CloudSyncSchema.namingKeyRecordName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: CloudSyncSchema.namingKeyRecordName, revision: 1, writer: "seed2", kind: ItemSyncKind.namingKey),
                        inlinePayload: try JSONEncoder().encode(SyncItemNamingKeyPayload(key: key2))
                    ),
                    serverRecordArchive: Data("key2-etag".utf8)
                ))
                await serviceA.syncNow(trigger: .poll)
                await serviceA.waitForIdle()
                clock.advance(by: 5)
                try macA.db.updatePerson(person.id, PersonChanges(name: "v3"), at: clock.now)
                await serviceA.localItemsChanged()
                await serviceA.waitForIdle()

                let unknownNewName = CloudSyncSchema.itemRecordName(kind: "futureCard", id: "fc-1", key: key2)
                let unknownNewRec = ItemRecord(kind: "futureCard", id: "fc-1", version: ItemSyncVersion(revision: 1, writer: "future-mac-2"))
                let unknownNewBytes = try JSONEncoder().encode(unknownNewRec)
                await server.put(CloudSyncIncomingRecord(
                    recordName: unknownNewName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: unknownNewName, revision: 1, writer: "future-mac-2", kind: "futureCard"),
                        inlinePayload: unknownNewBytes
                    ),
                    serverRecordArchive: Data("unk-new-etag".utf8)
                ))

                if editOtherFieldOnB {
                    clock.advance(by: 5)
                    try macB.db.updatePerson(person.id, PersonChanges(role: "B-edited"), at: clock.now)
                }

                // Mac B fetches [item-key(key2), v3(key2), oldOnly(key2), unknownNew(key2)] STILL while typing,
                // so BOTH old-key v2 AND new-key v3 sit side-by-side in `sync_deferred_item` in the exact deterministic order!
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()

                // Typing settles -> drain deferred queue!
                await serviceB.setTypingActive(false)
                clock.advance(by: 11)
                await serviceB.syncNow(trigger: .itemTypingSettled)
                await serviceB.waitForIdle()
                for _ in 0..<3 {
                    await serviceB.syncNow(trigger: .poll)
                    await serviceB.waitForIdle()
                    await serviceA.syncNow(trigger: .poll)
                    await serviceA.waitForIdle()
                }

                XCTAssertEqual(try macA.db.person(person.id)?.name, "v3", "Failed for \(tag)")
                XCTAssertEqual(try macB.db.person(person.id)?.name, "v3", "Failed for \(tag)")
                XCTAssertEqual(try macB.db.person(oldOnlyPerson.id)?.name, "Old Only", "Failed for \(tag)")
                if editOtherFieldOnB {
                    XCTAssertEqual(try macA.db.person(person.id)?.role, "B-edited", "Failed for \(tag)")
                    XCTAssertEqual(try macB.db.person(person.id)?.role, "B-edited", "Failed for \(tag)")
                }

                // Both local old-key unknown-kind payload and canonical new-key unknown-kind state survive cleanly!
                let keptOldUnknown = try macB.db.syncStateValue(forKey: "sync_unknown_item:\(FakeCloudTransport.defaultAccountHash):\(unknownOldName)")
                let keptNewUnknown = try macB.db.syncStateValue(forKey: "sync_unknown_item:\(FakeCloudTransport.defaultAccountHash):\(unknownNewName)")
                XCTAssertEqual(keptOldUnknown, unknownOldBytes, "Local unknown-kind payload must not be lost on key reset")
                XCTAssertEqual(keptNewUnknown, unknownNewBytes, "New-key unknown-kind payload must be preserved")
                let unknownState = try macB.db.syncItemState(kind: "futureCard", id: "fc-1")
                XCTAssertEqual(unknownState?.serverRevision, 1, "Old-key unknown-kind rev 2 must never overwrite new-key rev 1")

                await serviceA.setEnabled(false)
                await serviceB.setEnabled(false)
            }
        }
    }

    func testOldKeyUploadAgainstNewKeyCardPreservesLaterEditInBothDeterministicOrdersAndAcrossModes() async throws {
        let modes = ["push", "lostReply", "lostReplyTyping", "lostReplyRestart", "rejectedOnce", "twoResets"]
        for oldFirst in [true, false] {
            for mode in modes {
                let tag = "old-upload-\(oldFirst ? "oldFirst" : "newFirst")-\(mode)"
                let clock = TestClock(baseTime)
                let macA = try makeMac("\(tag)-a", clock: clock)
                let macB = try makeMac("\(tag)-b", clock: clock)
                let server = FakeCloudServer()
                let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
                let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
                let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
                let serviceB = makeService(
                    db: macB.db,
                    transport: transportB,
                    clock: clock,
                    itemTypingPauseSeconds: 10.0,
                    sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
                )

                let key1 = CloudSyncSchema.generateNamingKey()
                let key2 = CloudSyncSchema.generateNamingKey()
                let spaceID = findSpaceIDForHMACOrder(oldKey: key1, newKey: key2, oldFirst: oldFirst)

                // Seed the same never-uploaded space ID on both Macs (like a built-in/shared space) and key1 on server.
                let stamp = AppDatabase.timestamp(clock.now)
                for db in [macA.db, macB.db] {
                    try await db.writer.write { rawDB in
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
                        try rawDB.execute(
                            sql: """
                                INSERT INTO spaces(id, name, description, icon, color, context, position, createdAt, updatedAt)
                                VALUES (?, 'Shared Space', '', 'folder', '#888888', '', 99, ?, ?)
                                """,
                            arguments: [spaceID.uuidString, stamp, stamp]
                        )
                    }
                }
                await server.put(CloudSyncIncomingRecord(
                    recordName: CloudSyncSchema.namingKeyRecordName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: CloudSyncSchema.namingKeyRecordName, revision: 1, writer: "seed1", kind: ItemSyncKind.namingKey),
                        inlinePayload: try JSONEncoder().encode(SyncItemNamingKeyPayload(key: key1))
                    ),
                    serverRecordArchive: Data("k1-etag".utf8)
                ))
                await serviceA.setEnabled(true, trigger: .startup)
                await serviceA.waitForIdle()
                await serviceB.setEnabled(true, trigger: .startup)
                await serviceB.waitForIdle()

                // Server zone recreated with key2; Mac A adopts key2 and writes "older" at t+5 under key2.
                await server.clear()
                await server.put(CloudSyncIncomingRecord(
                    recordName: CloudSyncSchema.namingKeyRecordName,
                    recordType: CloudSyncSchema.itemRecordType,
                    item: CloudSyncIncomingItem(
                        metadata: SyncItemMetadata(recordName: CloudSyncSchema.namingKeyRecordName, revision: 1, writer: "seed2", kind: ItemSyncKind.namingKey),
                        inlinePayload: try JSONEncoder().encode(SyncItemNamingKeyPayload(key: key2))
                    ),
                    serverRecordArchive: Data("k2-etag".utf8)
                ))
                await serviceA.syncNow(trigger: .poll)
                await serviceA.waitForIdle()
                clock.advance(by: 5)
                try macA.db.updateSpace(spaceID, SpaceChanges(description: "older"), at: clock.now)
                await serviceA.localItemsChanged()
                await serviceA.waitForIdle()

                if mode == "twoResets" {
                    await server.clear()
                    await transportA.queueFetchErrors([
                        CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
                    ])
                    await serviceA.syncNow(trigger: .poll)
                    await serviceA.waitForIdle()
                }

                // Mac B (still on key1!) writes "later" at t+10 and pushes under key1!
                clock.advance(by: 5)
                try macB.db.updateSpace(spaceID, SpaceChanges(description: "later"), at: clock.now)
                if mode.hasPrefix("lostReply") {
                    await transportB.loseNextItemSaveResponse(count: 1)
                }
                if mode == "rejectedOnce" {
                    let rejectOnce = LockedFlag()
                    await transportB.setSaveItemHook { outgoing in
                        if outgoing.metadata.kind != ItemSyncKind.namingKey && rejectOnce.claim() {
                            throw CloudSyncTransportError(domain: "ck", code: CKError.invalidArguments.rawValue, category: .other)
                        }
                    }
                }
                await serviceB.localItemsChanged()
                await serviceB.waitForIdle()
                await transportB.setSaveItemHook(nil)

                var activeB = serviceB
                var activeDBB = macB.db
                if mode == "lostReplyTyping" {
                    await activeB.setTypingActive(true)
                    await activeB.syncNow(trigger: .poll)
                    await activeB.waitForIdle()
                    await activeB.setTypingActive(false)
                    clock.advance(by: 11)
                    await activeB.syncNow(trigger: .itemTypingSettled)
                    await activeB.waitForIdle()
                } else if mode == "lostReplyRestart" {
                    await activeB.setEnabled(false)
                    await activeB.waitForIdle()
                    activeDBB = try reopenMac(macB)
                    let restartedTransportB = FakeCloudTransport(server: server, clientID: "mac-b-restarted")
                    activeB = makeService(db: activeDBB, transport: restartedTransportB, clock: clock)
                    await activeB.setEnabled(true, trigger: .startup)
                    await activeB.waitForIdle()
                }

                for _ in 0..<4 {
                    clock.advance(by: 1)
                    await activeB.syncNow(trigger: .poll)
                    await activeB.waitForIdle()
                    await serviceA.syncNow(trigger: .poll)
                    await serviceA.waitForIdle()
                }

                let descA = try macA.db.spaces().first(where: { $0.id == spaceID })?.description
                let descB = try activeDBB.spaces().first(where: { $0.id == spaceID })?.description
                XCTAssertEqual(descA, "later", "Mac A lost later old-key edit in \(tag)")
                XCTAssertEqual(descB, "later", "Mac B lost later old-key edit in \(tag)")

                await serviceA.setEnabled(false)
                await activeB.setEnabled(false)
            }
        }
    }

    func testStaleKeyScenariosZeroLossAcrossTwelveIterations() async throws {
        // Run randomized-key K7/K8/K9 scenarios 12 times each to guarantee 0/12 losses regardless of random HMAC ordering.
        for run in 0..<12 {
            // 1. K7 + K8 (held old + new cards across random keys)
            let clock = TestClock(baseTime)
            let macA = try makeMac("k78-12-a-\(run)", clock: clock)
            let macB = try makeMac("k78-12-b-\(run)", clock: clock)
            let server = FakeCloudServer()
            let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
            let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
            let serviceA = makeService(db: macA.db, transport: transportA, clock: clock)
            let serviceB = makeService(
                db: macB.db,
                transport: transportB,
                clock: clock,
                itemTypingPauseSeconds: 10.0,
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
            )

            await serviceA.setEnabled(true, trigger: .startup)
            await serviceA.waitForIdle()
            await serviceB.setEnabled(true, trigger: .startup)
            await serviceB.waitForIdle()

            let p = try macA.db.savePerson(email: "k78.person.\(run)@example.com", PersonChanges(name: "v1"), at: clock.now).person
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()

            clock.advance(by: 5)
            try macA.db.updatePerson(p.id, PersonChanges(name: "v2"), at: clock.now)
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()

            await serviceB.setTypingActive(true)
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()

            await server.clear()
            await transportA.queueFetchErrors([
                CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
            ])
            await serviceA.syncNow(trigger: .poll)
            await serviceA.waitForIdle()
            clock.advance(by: 5)
            try macA.db.updatePerson(p.id, PersonChanges(name: "v3"), at: clock.now)
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()

            if run % 2 == 0 {
                // heldOldAndNew
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()
            }
            await serviceB.setTypingActive(false)
            clock.advance(by: 11)
            await serviceB.syncNow(trigger: .poll)
            await serviceB.waitForIdle()
            for _ in 0..<3 {
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()
                await serviceA.syncNow(trigger: .poll)
                await serviceA.waitForIdle()
            }
            XCTAssertEqual(try macA.db.person(p.id)?.name, "v3", "K7/K8 run \(run): Mac A lost v3")
            XCTAssertEqual(try macB.db.person(p.id)?.name, "v3", "K7/K8 run \(run): Mac B lost v3")

            // 2. K9 (old-key later space upload vs new-key older space card)
            let spaceA = try XCTUnwrap(try macA.db.spaces().first)
            let spaceB = try XCTUnwrap(try macB.db.spaces().first(where: { $0.id == spaceA.id }))
            await server.clear()
            await transportA.queueFetchErrors([
                CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .encryptedDataReset)
            ])
            await serviceA.syncNow(trigger: .poll)
            await serviceA.waitForIdle()
            clock.advance(by: 5)
            try macA.db.updateSpace(spaceA.id, SpaceChanges(description: "older-\(run)"), at: clock.now)
            await serviceA.localItemsChanged()
            await serviceA.waitForIdle()

            clock.advance(by: 5)
            try macB.db.updateSpace(spaceB.id, SpaceChanges(description: "later-\(run)"), at: clock.now)
            if run % 3 == 0 {
                await transportB.loseNextItemSaveResponse(count: 1)
            }
            await serviceB.localItemsChanged()
            await serviceB.waitForIdle()

            for _ in 0..<4 {
                clock.advance(by: 1)
                await serviceB.syncNow(trigger: .poll)
                await serviceB.waitForIdle()
                await serviceA.syncNow(trigger: .poll)
                await serviceA.waitForIdle()
            }
            XCTAssertEqual(try macA.db.spaces().first(where: { $0.id == spaceA.id })?.description, "later-\(run)", "K9 run \(run): Mac A lost later")
            XCTAssertEqual(try macB.db.spaces().first(where: { $0.id == spaceA.id })?.description, "later-\(run)", "K9 run \(run): Mac B lost later")

            await serviceA.setEnabled(false)
            await serviceB.setEnabled(false)
        }
    }

    // MARK: - Meeting Test Helpers

    private func makeIncomingMeetingRecord(
        plaudID: String,
        title: String,
        revision: Int64 = 1,
        audio: [SyncAudioRef] = [],
        people: [(id: UUID, email: String, name: String)] = [],
        at date: Date
    ) async throws -> (noteID: UUID, record: CloudSyncIncomingRecord) {
        let noteID = AppDatabase.noteID(for: plaudID)
        let scratch = try makeMac("scratch-meeting-\(UUID().uuidString)")
        let stamp = AppDatabase.timestamp(date)
        try await scratch.db.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                    VALUES (?, ?, ?, ?, 60, 'ready', '', '')
                    """,
                arguments: [noteID.uuidString, plaudID, title, stamp]
            )
            if !people.isEmpty {
                let meetingID = UUID().uuidString
                try db.execute(
                    sql: """
                        INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                        VALUES (?, ?, ?, 'cal-1', 'Work', ?, ?, ?, '')
                        """,
                    arguments: [meetingID, "cal-\(meetingID)", stamp, title, stamp, stamp]
                )
                try db.execute(
                    sql: "INSERT INTO noteMeetings(noteID, meetingID) VALUES (?, ?)",
                    arguments: [noteID.uuidString, meetingID]
                )
                for person in people {
                    try db.execute(
                        sql: """
                            INSERT OR REPLACE INTO people(id, email, name, role, companyID, companyManual, labelID, about, createdAt, updatedAt)
                            VALUES (?, ?, ?, '', NULL, 0, NULL, '', ?, ?)
                            """,
                        arguments: [person.id.uuidString, person.email, person.name, stamp, stamp]
                    )
                    try db.execute(
                        sql: """
                            INSERT INTO meetingPeople(meetingID, personID, declined, organizer)
                            VALUES (?, ?, 0, 0)
                            """,
                        arguments: [meetingID, person.id.uuidString]
                    )
                }
            }
        }
        let transfer = SyncMeetingTransfer(database: scratch.db, store: nil)
        let pkg = try await transfer.exportPackage(
            noteID: noteID,
            writer: "peer-mac",
            revision: revision,
            baseRevision: revision > 1 ? revision - 1 : nil,
            baseWriter: revision > 1 ? "peer-mac" : nil,
            audio: audio
        )
        let record = CloudSyncIncomingRecord(
            recordName: noteID.uuidString,
            recordType: CloudSyncSchema.meetingRecordType,
            zoneName: CloudSyncZones.contentZoneName,
            metadata: pkg.metadata,
            compressedContent: pkg.compressedContent,
            serverRecordArchive: Data("meeting-etag-\(noteID.uuidString)-\(revision)".utf8)
        )
        return (noteID, record)
    }

    private func recordLocalMeeting(
        in rig: ItemMacRig,
        store: MeetingStore,
        title: String,
        at startedAt: Date
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let sec: Int64 = 1_000_000
        let recordingID = UUID()
        let durationUS: Int64 = 4 * sec
        let totalFrames = Int(durationUS * 3 / 125)
        let micSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 8_000.0).rounded()) }
        let remoteSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 660.0 * Double(i) / 24_000.0) * 7_500.0).rounded()) }
        let writer = try await store.createRecording(id: recordingID)
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(micSamples[frame..<frame + count]), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(remoteSamples[frame..<frame + count]), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: durationUS)

        let micWords = [TimedWord(text: "Quick update", span: Span(0, 2 * sec)!)]
        let remoteWords = [TimedWord(text: "Confirmed", span: Span(2 * sec, 4 * sec)!)]
        let activities = [Activity(group: 1, span: Span(2 * sec, 4 * sec)!)]
        let queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(
            recordingID,
            for: nil,
            at: startedAt,
            callApp: "Zoom",
            syncEligible: true,
            syncAccountHash: FakeCloudTransport.defaultAccountHash
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let text = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: 4, text: text)
        let noteID = RecordingNote.id(recordingID)
        try rig.db.rename(noteID, to: title)
        return (recordingID, noteID)
    }

    // MARK: - Merge Seam Tests (Main + Item Sync Engine)

    func testImportedMeetingUpdatesForeignAccountPersonByMainRulesWithoutRebindingOrUploading() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("seam-foreign-meeting", clock: clock)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-seam")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-seam")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport = FakeCloudTransport(
            server: serverA,
            clientID: "mac-seam",
            accountState: .available(accountHash: acctA)
        )
        let service = makeService(
            db: mac.db,
            transport: transport,
            clock: clock,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        // Account A owns two cards: one unnamed (eligible for incoming meeting fill) and one already named
        // (must be preserved untouched via main's preservedPeopleNames rules).
        let unnamedForeign = try mac.db.savePerson(
            email: "clara.foreign@example.test",
            PersonChanges(name: "", role: "Partner", about: "Account A private note"),
            at: clock.now
        ).person
        let namedForeign = try mac.db.savePerson(
            email: "diego.foreign@example.test",
            PersonChanges(name: "Diego Local", role: "Advisor", about: "Account A second note"),
            at: clock.now
        ).person
        await service.localItemsChanged()
        await service.waitForIdle()

        XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA)

        // Switch to Account B.
        await transport.setAccountState(.available(accountHash: acctB), server: serverB)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service.waitForIdle()

        // Import rev 1 of a received meeting under foreign Account B with itemSyncEnabled == true:
        // foreign meetings must NOT fill, modify, or insert `people` cards.
        let transfer = SyncMeetingTransfer(
            database: mac.db,
            store: nil,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let foreignOnlyID = AppDatabase.personID(for: "new.foreign@b-only.example")
        let plaudID = "plaud-seam-foreign-\(UUID().uuidString)"
        let (noteID, rev1Record) = try await makeIncomingMeetingRecord(
            plaudID: plaudID,
            title: "Partner Sync",
            revision: 1,
            people: [
                (id: unnamedForeign.id, email: "clara.foreign@example.test", name: "Clara Meeting"),
                (id: namedForeign.id, email: "diego.foreign@example.test", name: "Diego Peer"),
                (id: foreignOnlyID, email: "new.foreign@b-only.example", name: "Nadia Foreign")
            ],
            at: clock.now
        )
        _ = try await transfer.importPackage(
            SyncMeetingPackage(metadata: try XCTUnwrap(rev1Record.metadata), compressedContent: rev1Record.compressedContent),
            accountHash: acctB,
            localWriter: "mac-seam",
            now: clock.now
        )

        // One-home-account Rule 4: foreign meeting leaves all home `people` cards untouched and inserts no new person.
        XCTAssertEqual(try mac.db.person(unnamedForeign.id)?.name, "")
        XCTAssertEqual(try mac.db.person(namedForeign.id)?.name, "Diego Local")
        XCTAssertNil(try mac.db.person(foreignOnlyID), "Foreign meeting must not create new people cards")
        let syncAfterRev1 = try XCTUnwrap(try mac.db.syncMeeting(noteID))
        XCTAssertEqual(syncAfterRev1.origin, .received)
        XCTAssertEqual(syncAfterRev1.stage, .synced)
        XCTAssertNil(syncAfterRev1.dirtyAt)
        XCTAssertEqual(syncAfterRev1.lastAccepted?.peopleNames?[unnamedForeign.id.uuidString], "Clara Meeting")

        // Import rev 2 under foreign Account B: still never touches home cards and never uploads items to serverB.
        clock.advance(by: 10)
        let (_, rev2Record) = try await makeIncomingMeetingRecord(
            plaudID: plaudID,
            title: "Partner Sync",
            revision: 2,
            people: [
                (id: unnamedForeign.id, email: "clara.foreign@example.test", name: "Clara Revised"),
                (id: namedForeign.id, email: "diego.foreign@example.test", name: "Diego Peer")
            ],
            at: clock.now
        )
        _ = try await transfer.importPackage(
            SyncMeetingPackage(metadata: try XCTUnwrap(rev2Record.metadata), compressedContent: rev2Record.compressedContent),
            accountHash: acctB,
            localWriter: "mac-seam",
            now: clock.now
        )
        XCTAssertEqual(try mac.db.person(unnamedForeign.id)?.name, "")
        XCTAssertEqual(try mac.db.person(namedForeign.id)?.name, "Diego Local")

        await service.syncNow(trigger: .poll)
        await service.waitForIdle()

        let stateUnnamed = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.person, id: unnamedForeign.id.uuidString))
        let stateNamed = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.person, id: namedForeign.id.uuidString))
        XCTAssertFalse(stateUnnamed.dirty)
        XCTAssertFalse(stateNamed.dirty)
        let serverBItems = await serverB.itemRecords()
        XCTAssertTrue(serverBItems.isEmpty, "Foreign Account B server must receive zero Item records")

        // Disabled mode (`itemSyncEnabled == false`) preserves exact `main` behavior for incoming meeting people!
        let disabledMac = try makeMac("seam-disabled-main", clock: clock, itemSyncEnabled: false)
        let disabledUnnamed = try disabledMac.db.savePerson(
            email: "clara.disabled@example.test",
            PersonChanges(name: ""),
            at: clock.now
        ).person
        let disabledNamed = try disabledMac.db.savePerson(
            email: "diego.disabled@example.test",
            PersonChanges(name: "Diego Local"),
            at: clock.now
        ).person
        let mainTransfer = SyncMeetingTransfer(
            database: disabledMac.db,
            store: nil,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: false
        )
        let (disabledNoteID, disabledRev1) = try await makeIncomingMeetingRecord(
            plaudID: "plaud-seam-disabled-\(UUID().uuidString)",
            title: "Main Mode Sync",
            revision: 1,
            people: [
                (id: disabledUnnamed.id, email: "clara.disabled@example.test", name: "Clara Main"),
                (id: disabledNamed.id, email: "diego.disabled@example.test", name: "Diego Peer")
            ],
            at: clock.now
        )
        _ = try await mainTransfer.importPackage(
            SyncMeetingPackage(metadata: try XCTUnwrap(disabledRev1.metadata), compressedContent: disabledRev1.compressedContent),
            accountHash: acctB,
            localWriter: "mac-disabled",
            now: clock.now
        )
        XCTAssertEqual(try disabledMac.db.person(disabledUnnamed.id)?.name, "Clara Main")
        XCTAssertEqual(try disabledMac.db.person(disabledNamed.id)?.name, "Diego Local")
        XCTAssertEqual(
            try disabledMac.db.syncMeeting(disabledNoteID)?.lastAccepted?.preservedPeopleNames?[disabledNamed.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Diego Local", incoming: "Diego Peer")
        )

        await service.setEnabled(false)
    }

    func testApplyRemoteBatchWithNonCanonicalRecordPreservesBaselineAndReconcilesNamesOnce() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("seam-batch-noncanonical", clock: clock)
        let accountHash = FakeCloudTransport.defaultAccountHash

        let p1 = try mac.db.savePerson(
            email: "elena.batch@example.test",
            PersonChanges(name: "Elena Local", role: "Designer"),
            at: clock.now
        ).person
        let p2 = try mac.db.savePerson(
            email: "farid.batch@example.test",
            PersonChanges(name: "Farid Local", role: "Lead"),
            at: clock.now
        ).person

        let itemStore = ItemSyncStore(
            database: mac.db,
            writer: "mac-b",
            accountHash: accountHash,
            enabled: true
        )

        // Establish canonical server baseline rev 5 for p2 before applying the mixed batch.
        let t0Micros: Int64 = 1_798_700_000_000_000
        let baselineP2 = ItemRecord(
            kind: ItemSyncKind.person,
            id: p2.id.uuidString,
            version: ItemSyncVersion(revision: 5, writer: "mac-a"),
            content: ItemContent(fields: [
                "email": ItemField(value: .string("farid.batch@example.test"), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "name": ItemField(value: .string("Farid Local"), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "role": ItemField(value: .string("Lead"), stamp: .edited(updatedAt: t0Micros + 100, writer: "mac-a")),
                "about": ItemField(value: .string(""), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "companyManual": ItemField(value: .bool(false), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "createdAt": ItemField(value: .string(AppDatabase.timestamp(clock.now)), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "updatedAt": ItemField(value: .string(AppDatabase.timestamp(clock.now)), stamp: .edited(updatedAt: t0Micros + 100, writer: "mac-a"))
            ])
        )
        _ = try itemStore.applyRemote(baselineP2, isCanonicalServerRecord: true)
        XCTAssertEqual(try mac.db.syncItemState(kind: ItemSyncKind.person, id: p2.id.uuidString)?.serverRevision, 5)

        // Seed a received meeting with preservedPeopleNames referencing BOTH p1 and p2.
        let noteID = UUID()
        let stamp = AppDatabase.timestamp(clock.now)
        try await mac.db.writer.write { db in
            let syncRecord = SyncMeetingRecord(
                noteID: noteID,
                accountHash: accountHash,
                origin: .received,
                revision: 1,
                writer: "mac-a",
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: "sha-batch-test",
                format: SyncMeetingFormat.current,
                minReader: SyncMeetingFormat.legacy,
                stage: .synced,
                deletedAt: nil,
                lastAccepted: SyncLastAccepted(
                    note: SyncLastAccepted.Note(
                        plaudID: "plaud-batch-seam",
                        title: "Batch Sync",
                        start: stamp,
                        durationSeconds: 0,
                        transcriptStatus: "ready",
                        transcriptBodySHA256: "",
                        transcriptSHA256: "",
                        callApp: nil
                    ),
                    meetingPeople: [],
                    continuations: [],
                    peopleNames: [:],
                    preservedPeopleNames: [
                        p1.id.uuidString: SyncLastAccepted.PreservedPersonName(local: "Elena Local", incoming: "Elena Peer"),
                        p2.id.uuidString: SyncLastAccepted.PreservedPersonName(local: "Farid Local", incoming: "Farid Peer")
                    ],
                    seenRevisions: ["mac-a": 1]
                ),
                sortTime: stamp,
                updatedAt: stamp
            )
            try AppDatabase.saveSyncMeeting(syncRecord, in: db)

            // Count how many times reconcilePreservedPeopleNames writes syncMeetings and externalPersonNames.
            try db.execute(sql: """
                CREATE TABLE test_reconcile_counts (target TEXT NOT NULL);
                CREATE TRIGGER test_count_sync_meeting_updates
                AFTER UPDATE OF lastAccepted ON syncMeetings
                BEGIN
                    INSERT INTO test_reconcile_counts(target) VALUES ('syncMeetings');
                END;
                CREATE TRIGGER test_count_external_names_writes
                AFTER INSERT ON syncState
                WHEN new.key = 'sync_external_person_names'
                BEGIN
                    INSERT INTO test_reconcile_counts(target) VALUES ('externalNames');
                END;
                """)
        }

        // Mixed batch: canonical rev 3 for p1 (matches preserved incoming) + non-canonical stale-key rev 99 for p2
        // (newer name timestamp, older role timestamp).
        let canonicalP1 = ItemRecord(
            kind: ItemSyncKind.person,
            id: p1.id.uuidString,
            version: ItemSyncVersion(revision: 3, writer: "mac-a"),
            content: ItemContent(fields: [
                "email": ItemField(value: .string("elena.batch@example.test"), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a")),
                "name": ItemField(value: .string("Elena Peer"), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a")),
                "role": ItemField(value: .string("Designer"), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a")),
                "about": ItemField(value: .string(""), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a")),
                "companyManual": ItemField(value: .bool(false), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a")),
                "createdAt": ItemField(value: .string(stamp), stamp: .edited(updatedAt: t0Micros, writer: "mac-a")),
                "updatedAt": ItemField(value: .string(stamp), stamp: .edited(updatedAt: t0Micros + 50, writer: "mac-a"))
            ])
        )
        let staleNonCanonicalP2 = ItemRecord(
            kind: ItemSyncKind.person,
            id: p2.id.uuidString,
            version: ItemSyncVersion(revision: 99, writer: "stale-mac"),
            content: ItemContent(fields: [
                "email": ItemField(value: .string("farid.batch@example.test"), stamp: .edited(updatedAt: t0Micros, writer: "stale-mac")),
                "name": ItemField(value: .string("Farid StaleNewer"), stamp: .edited(updatedAt: t0Micros + 200, writer: "stale-mac")),
                "role": ItemField(value: .string("OldRole"), stamp: .edited(updatedAt: t0Micros - 10, writer: "stale-mac")),
                "about": ItemField(value: .string(""), stamp: .edited(updatedAt: t0Micros, writer: "stale-mac")),
                "companyManual": ItemField(value: .bool(false), stamp: .edited(updatedAt: t0Micros, writer: "stale-mac")),
                "createdAt": ItemField(value: .string(stamp), stamp: .edited(updatedAt: t0Micros, writer: "stale-mac")),
                "updatedAt": ItemField(value: .string(stamp), stamp: .edited(updatedAt: t0Micros + 200, writer: "stale-mac"))
            ])
        )

        let results = try itemStore.applyRemoteBatch(entries: [
            (record: canonicalP1, isCanonicalServerRecord: true),
            (record: staleNonCanonicalP2, isCanonicalServerRecord: false)
        ])
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].applied)
        XCTAssertTrue(results[1].applied)
        XCTAssertTrue(results[1].needsUpload, "Newer field from non-canonical record must queue upload under canonical key")

        // Branch invariant: non-canonical record did NOT overwrite p2's canonical server baseline/revision,
        // and merged fields strictly by timestamp (newer name kept, older role rejected).
        let stateP1 = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.person, id: p1.id.uuidString))
        let stateP2 = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.person, id: p2.id.uuidString))
        XCTAssertEqual(stateP1.serverRevision, 3)
        XCTAssertEqual(stateP2.serverRevision, 5, "Non-canonical record must never overwrite canonical serverRevision")
        XCTAssertEqual(stateP2.serverWriter, "mac-a", "Non-canonical record must never overwrite canonical serverWriter")
        XCTAssertEqual(stateP2.baseline?.accepted?.version, ItemSyncVersion(revision: 5, writer: "mac-a"))
        XCTAssertTrue(stateP2.dirty)
        XCTAssertEqual(try mac.db.person(p2.id)?.name, "Farid StaleNewer")
        XCTAssertEqual(try mac.db.person(p2.id)?.role, "Lead")

        // Main invariant: both p1 and p2 reconciled into preservedPeopleNames in ONE batched pass.
        let syncAfter = try XCTUnwrap(try mac.db.syncMeeting(noteID))
        XCTAssertNil(syncAfter.lastAccepted?.preservedPeopleNames?[p1.id.uuidString])
        XCTAssertEqual(syncAfter.lastAccepted?.peopleNames?[p1.id.uuidString], "Elena Peer")
        XCTAssertEqual(
            syncAfter.lastAccepted?.preservedPeopleNames?[p2.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Farid StaleNewer", incoming: "Farid Peer")
        )

        let counts = try await mac.db.writer.read { db -> (meetings: Int, external: Int) in
            let meetings = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM test_reconcile_counts WHERE target = 'syncMeetings'") ?? 0
            let external = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM test_reconcile_counts WHERE target = 'externalNames'") ?? 0
            return (meetings, external)
        }
        XCTAssertEqual(counts.meetings, 1, "applyRemoteBatch must reconcile preservedPeopleNames once per batch")
        XCTAssertEqual(counts.external, 1, "applyRemoteBatch must update externalPersonNames once per batch")
    }

    func testUneditedReceivedMeetingDoesNotReuploadWhenItemSyncIsEnabled() async throws {
        let clock = TestClock(baseTime)
        let macA = try makeMac("seam-received-a", clock: clock)
        let macB = try makeMac("seam-received-b", clock: clock)
        let storeA = try await MeetingStore.open(in: EngineDirectory(root: macA.dir.appending(path: "Recordings")))
        let storeB = try await MeetingStore.open(in: EngineDirectory(root: macB.dir.appending(path: "Recordings")))

        let server = FakeCloudServer()
        let transportA = FakeCloudTransport(server: server, clientID: "mac-a")
        let transportB = FakeCloudTransport(server: server, clientID: "mac-b")
        let serviceA = makeService(
            db: macA.db,
            transport: transportA,
            clock: clock,
            recordingStore: { storeA },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceB = makeService(
            db: macB.db,
            transport: transportB,
            clock: clock,
            recordingStore: { storeB },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )

        await serviceA.setEnabled(true, trigger: .startup)
        await serviceA.waitForIdle()
        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Mac B already has Greta (different local name) and Henry (empty name) locally before receiving the meeting.
        let gretaEmail = "greta.seam@example.test"
        let henryEmail = "henry.seam@example.test"
        let gretaB = try macB.db.savePerson(email: gretaEmail, PersonChanges(name: "Greta Local"), at: clock.now).person
        let henryB = try macB.db.savePerson(email: henryEmail, PersonChanges(name: ""), at: clock.now).person
        // Clear item dirty flags on Mac B so only the received meeting + Mac A's person item drive sync.
        try await macB.db.writer.write { db in
            try db.execute(sql: "UPDATE syncItems SET dirty = 0, dirtyAt = ''")
        }

        // Seed a recorded meeting on Mac A with speakers assigned to Greta ("Greta Peer") and Henry (""),
        // then upload it to server via Mac A.
        let gretaA = try macA.db.savePerson(email: gretaEmail, PersonChanges(name: "Greta Peer"), at: clock.now).person
        let henryA = try macA.db.savePerson(email: henryEmail, PersonChanges(name: ""), at: clock.now).person
        let (recID, noteID) = try await recordLocalMeeting(
            in: macA,
            store: storeA,
            title: "Weekly Design",
            at: clock.now
        )
        let runA = try await storeA.analysisRun(for: recID)
        try await storeA.assign(.new(henryA.displayName), to: .group(1), in: runA.key, externalID: henryA.id.uuidString)
        let calMeetingID = UUID().uuidString
        let calStamp = AppDatabase.timestamp(clock.now)
        try await macA.db.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                    VALUES (?, ?, ?, 'cal-1', 'Work', 'Weekly Design', ?, ?, '')
                    """,
                arguments: [calMeetingID, "cal-seam-weekly", calStamp, calStamp, calStamp]
            )
            try db.execute(
                sql: "INSERT INTO noteMeetings(noteID, meetingID) VALUES (?, ?)",
                arguments: [noteID.uuidString, calMeetingID]
            )
            try db.execute(
                sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 0)",
                arguments: [calMeetingID, gretaA.id.uuidString]
            )
        }
        let reviewA = try await storeA.review(runA.key)
        let namesA = try await macA.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let textA = try await RecordingTranscript(review: reviewA, names: namesA, showVoiceNames: true).text()
        try await macA.db.updateRecording(recID, status: .ready, seconds: 4, text: textA)

        // Clear item dirty flags on Mac A before syncing the meeting so Greta's Item is published
        // explicitly in step 2 (after Mac B already received the meeting with preservedPeopleNames).
        try await macA.db.writer.write { db in
            try db.execute(sql: "UPDATE syncItems SET dirty = 0, dirtyAt = ''")
        }

        await serviceA.syncNow(trigger: .localChange)
        await serviceA.waitForIdle()
        let initialServerMeeting = await server.fetch(since: 0).records.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == noteID.uuidString
        }
        let revAfterInitialUpload = try XCTUnwrap(initialServerMeeting?.metadata?.revision)
        let macAWriter = try XCTUnwrap(initialServerMeeting?.metadata?.writer)

        // Mac B fetches the recorded meeting (origin = .received, stage = .synced).
        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()

        let receivedRev1 = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        XCTAssertEqual(receivedRev1.origin, .received)
        XCTAssertEqual(receivedRev1.stage, .synced)
        XCTAssertNil(receivedRev1.dirtyAt)
        XCTAssertEqual(receivedRev1.revision, revAfterInitialUpload)
        XCTAssertEqual(
            receivedRev1.lastAccepted?.preservedPeopleNames?[gretaB.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Greta Local", incoming: "Greta Peer")
        )

        // 1. Automatic calendar reconcile on Mac B fills Henry's empty name (includeReceived: false).
        clock.advance(by: 10)
        let calEvent = CalendarEvent(
            calendarItemExternalID: "cal-seam-henry",
            occurrenceStart: clock.now,
            calendarID: "cal-1",
            calendarTitle: "Work",
            title: "Weekly Design",
            start: clock.now,
            end: clock.now.addingTimeInterval(1800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: ["Henry Calendar"],
            participants: [
                CalendarParticipant(email: henryEmail, name: "Henry Calendar", declined: false, organizer: false)
            ],
            ownerEmails: []
        )
        try await macB.db.writer.write { db in
            _ = try AppDatabase.reconcilePeople([calEvent], enabledIDs: ["cal-1"], at: clock.now, in: db)
        }
        XCTAssertEqual(try macB.db.person(henryB.id)?.name, "Henry Calendar")

        // 2. Mac A publishes Greta's card via Item sync ("Greta ItemSync") and Mac B receives it with itemSyncEnabled = true.
        //    Keep Mac A's meeting untouched during step 2 so only the person Item travels to Mac B.
        clock.advance(by: 10)
        _ = try macA.db.updatePerson(gretaA.id, PersonChanges(name: "Greta ItemSync"), at: clock.now)
        try await macA.db.writer.write { db in
            try db.execute(sql: "UPDATE syncMeetings SET stage = 'synced', dirtyAt = NULL WHERE noteID = ?", arguments: [noteID.uuidString])
            try db.execute(sql: "DELETE FROM syncDirtyPeople")
        }
        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        XCTAssertEqual(try macB.db.person(gretaB.id)?.name, "Greta ItemSync", "Item sync must update Greta on Mac B")

        // After calendar fill (Henry) + Item sync update (Greta), Mac B must NOT have uploaded the received meeting,
        // and preservedPeopleNames must reflect Greta's external Item sync update.
        let meetingAfterStep2 = await server.fetch(since: 0).records.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == noteID.uuidString
        }
        XCTAssertEqual(
            meetingAfterStep2?.metadata?.revision,
            revAfterInitialUpload,
            "Calendar fill and Item sync update must never cause Mac B to re-upload an unedited received meeting"
        )
        XCTAssertEqual(meetingAfterStep2?.metadata?.writer, macAWriter)
        let receivedAfterStep2 = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        XCTAssertEqual(receivedAfterStep2.stage, .synced)
        XCTAssertNil(receivedAfterStep2.dirtyAt)
        XCTAssertEqual(
            receivedAfterStep2.lastAccepted?.preservedPeopleNames?[gretaB.id.uuidString],
            SyncLastAccepted.PreservedPersonName(local: "Greta ItemSync", incoming: "Greta Peer")
        )

        // 3. Mac A edits the meeting title (keeping Greta's name in the meeting as "Greta Peer") and uploads rev+1.
        //    Mac B must accept it cleanly and NEVER re-upload the unedited received meeting back to the server.
        clock.advance(by: 10)
        try await macA.db.writer.write { db in
            try db.execute(sql: "UPDATE people SET name = 'Greta Peer' WHERE id = ?", arguments: [gretaA.id.uuidString])
            try db.execute(sql: "UPDATE syncItems SET dirty = 0, dirtyAt = '' WHERE kind = ? AND id = ?", arguments: [ItemSyncKind.person, gretaA.id.uuidString])
        }
        try macA.db.rename(noteID, to: "Weekly Design Revised")
        await serviceA.syncNow(trigger: .localChange)
        await serviceA.waitForIdle()
        let expectedServerRev = revAfterInitialUpload + 1

        await serviceB.syncNow(trigger: .poll)
        await serviceB.waitForIdle()
        await serviceB.localItemsChanged()
        await serviceB.waitForIdle()

        let receivedRev2 = try XCTUnwrap(try macB.db.syncMeeting(noteID))
        XCTAssertEqual(receivedRev2.origin, .received)
        XCTAssertEqual(receivedRev2.stage, .synced, "Unedited received meeting must stay synced with item sync enabled")
        XCTAssertNil(receivedRev2.dirtyAt)
        XCTAssertEqual(receivedRev2.revision, expectedServerRev)
        XCTAssertEqual(receivedRev2.writer, macAWriter)

        let serverMeeting = await server.fetch(since: 0).records.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == noteID.uuidString
        }
        XCTAssertEqual(serverMeeting?.metadata?.revision, expectedServerRev, "Mac B must never upload a new revision for an unedited received meeting")
        XCTAssertEqual(serverMeeting?.metadata?.writer, macAWriter)

        await serviceA.setEnabled(false)
        await serviceB.setEnabled(false)
    }

    // MARK: - Foreign-Account Automatic-Write Isolation & Return-to-A

    private func makeRecordingController(
        for rig: ItemMacRig,
        store: MeetingStore,
        receivedEdits: Bool = true
    ) async throws -> (controller: MeetingRecording, task: Task<Void, Never>) {
        let settings = RecordingSettings(
            root: rig.dir.appending(path: "Recordings"),
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in })
        )
        let controller = MeetingRecording(
            database: rig.db,
            settings: settings,
            receivedMeetingEditsEnabled: receivedEdits
        )
        let task = Task { await controller.run(store: store) }
        for _ in 0..<200 where controller.store == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.store)
        return (controller, task)
    }

    private func recordTwoHalfMeeting(
        in rig: ItemMacRig,
        store: MeetingStore,
        title: String,
        accountHash: String,
        at startedAt: Date
    ) async throws -> (recordingID: UUID, noteID: UUID) {
        let recordingID = UUID()
        let durationUS: Int64 = 1_000_000
        let totalFrames = Int(durationUS * 3 / 125)
        let micSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 8_000.0).rounded()) }
        let remoteSamples = (0..<totalFrames).map { i in Int16((sin(2.0 * .pi * 660.0 * Double(i) / 24_000.0) * 7_500.0).rounded()) }
        let writer = try await store.createRecording(id: recordingID)
        _ = try await writer.accept(micSamples, channel: .mic, startUS: 0)
        _ = try await writer.accept(remoteSamples, channel: .remote, startUS: 0)
        _ = try await writer.close(endUS: durationUS)

        let micWords = [
            TimedWord(text: "Alpha", span: Span(50_000, 180_000)!),
            TimedWord(text: "opening", span: Span(200_000, 380_000)!)
        ]
        let remoteWords = [
            TimedWord(text: "Deliver", span: Span(600_000, 720_000)!),
            TimedWord(text: "roadmap", span: Span(730_000, 840_000)!),
            TimedWord(text: "Friday", span: Span(850_000, 960_000)!)
        ]
        let activities = [Activity(group: 1, span: Span(580_000, 980_000)!)]
        let queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in (track.channel == .mic ? micWords : remoteWords, 0) },
            diarize: { _, _, _ in activities },
            voiceNamingEnabled: false
        )
        try await queue.process(meeting: recordingID)
        let run = try await store.analysisRun(for: recordingID)

        try await rig.db.beginRecording(
            recordingID,
            for: nil,
            at: startedAt,
            callApp: "Zoom",
            syncEligible: true,
            syncAccountHash: accountHash
        )
        try await rig.db.attachRecording(recordingID)
        let review = try await store.review(run.key)
        let people = try await rig.db.writer.read { try AppDatabase.recordingPeople($0) }
        let text = try await RecordingTranscript(review: review, names: people.names, showVoiceNames: true).text()
        try await rig.db.updateRecording(recordingID, status: .ready, seconds: 1, text: text)
        let noteID = RecordingNote.id(recordingID)
        try rig.db.rename(noteID, to: title)
        return (recordingID, noteID)
    }

    private enum ForeignAccountAction: String, CaseIterable {
        case splitRecording
        case trimRecording
        case restoreCutPiece
        case undoSplitMerge
        case deleteRecording
        case expireCutPieceCleanup
        case migrateQuoteSources
        case retranscribeUpdate
        case speakerAssignAndCalendarReconcile
        case incomingMeetingImport
        case deletePerson
        case explicitManualEditsAllKinds
    }

    private func assertServerContainsNone(
        _ forbiddenSubstrings: [String],
        in server: FakeCloudServer,
        context: String
    ) async {
        for rec in await server.itemRecords() {
            let kind = rec.item?.metadata.kind ?? ""
            guard kind != ItemSyncKind.namingKey else { continue }
            let raw = (rec.item?.inlinePayload ?? rec.item?.assetPayload) ?? Data()
            let text = String(decoding: raw, as: UTF8.self)
            for token in forbiddenSubstrings {
                XCTAssertFalse(
                    text.contains(token),
                    "[\(context)] Server leaked forbidden value '\(token)' inside item kind='\(kind)' record='\(rec.recordName)'"
                )
            }
        }
    }

    func testForeignAccountItemsNeverLeakToNewAccountAcrossAllKindsAndActions() async throws {
        for action in ForeignAccountAction.allCases {
            let clock = TestClock(baseTime)
            let mac = try makeMac("foreign-all-\(action.rawValue)", clock: clock)
            let store = try await MeetingStore.open(in: EngineDirectory(root: mac.dir.appending(path: "Recordings")))
            let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-\(action.rawValue)")
            let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-\(action.rawValue)")
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport = FakeCloudTransport(
                server: serverA,
                clientID: "mac-a",
                accountState: .available(accountHash: acctA)
            )
            let service = makeService(
                db: mac.db,
                transport: transport,
                clock: clock,
                recordingStore: { store },
                expectsRecordingStore: true,
                receivedMeetingEditsEnabled: true,
                itemSyncEnabled: true
            )
            await service.setEnabled(true, trigger: .startup)
            await service.waitForIdle()

            // Seed ALL 7 item kinds under Account A with unmistakable sentinel tokens ("ASECRET-...").
            let tag = action.rawValue
            let labelA = try mac.db.createLabel(name: "ASECRET-Label-\(tag)", icon: "star", color: "blue", at: clock.now)
            let spaceA = try mac.db.createSpace(name: "ASECRET-Space-\(tag)", description: "ASECRET-SpaceDesc", at: clock.now)
            let statusA = try mac.db.addPromiseStatus(stage: .started, name: "ASECRET-St-\(tag.prefix(16))", at: clock.now)
            _ = try mac.db.updatePromiseStatus(statusA.id, description: "ASECRET-StatusDesc", at: clock.now)
            let personA = try mac.db.savePerson(
                email: "asecret.nina.\(tag)@asecret-trellis.example",
                PersonChanges(name: "", label: .id(labelA.id), role: "ASECRET-Director", about: "ASECRET-PersonAbout"),
                at: clock.now
            ).person
            let companyAID = try XCTUnwrap(try mac.db.person(personA.id)?.companyID)
            _ = try mac.db.updateCompany(companyAID, CompanyChanges(name: "ASECRET-Company-\(tag)", description: "ASECRET-CompDesc"), at: clock.now)
            let ownerEvtA = CalendarEvent(
                calendarItemExternalID: "owner-a-\(tag)",
                occurrenceStart: clock.now,
                calendarID: "cal-a",
                calendarTitle: "Work",
                title: "A Cal",
                start: clock.now,
                end: clock.now.addingTimeInterval(1800),
                isAllDay: false,
                isDeclined: false,
                hasRecurrenceRules: false,
                isDetached: false,
                attendees: [],
                participants: [],
                ownerEmails: ["asecret.owner.\(tag)@asecret-owner.example"]
            )
            try await mac.db.writer.write { db in
                _ = try AppDatabase.reconcilePeople([ownerEvtA], enabledIDs: ["cal-a"], at: clock.now, in: db)
            }
            let (recID, noteID) = try await recordTwoHalfMeeting(
                in: mac,
                store: store,
                title: "Account A Planning",
                accountHash: acctA,
                at: clock.now
            )
            let promiseA = try mac.db.createPromise(
                PromiseDraft(
                    title: "ASECRET-Promise-\(tag)",
                    description: "ASECRET-PromiseDesc",
                    status: statusA,
                    direction: .owe,
                    personID: personA.id,
                    cardID: noteID,
                    quote: "Deliver roadmap Friday",
                    quoteAt: 0
                ),
                at: clock.now
            ).promise

            if action != .migrateQuoteSources {
                try await mac.db.migratePromiseQuoteSources(using: store, recordingID: recID)
            }

            let (controller, controllerTask) = try await makeRecordingController(for: mac, store: store)
            defer { controllerTask.cancel() }

            var cutPieceID: UUID?
            if action == .restoreCutPiece || action == .expireCutPieceCleanup {
                clock.advance(by: 5)
                cutPieceID = try await controller.editRecording(recID, .trim(.after, at: 500_000))
            } else if action == .undoSplitMerge {
                clock.advance(by: 5)
                _ = try await controller.editRecording(recID, .split(at: 500_000))
            }

            // Sync everything cleanly under Account A.
            await service.localItemsChanged()
            await service.syncNow(trigger: .localChange)
            await service.waitForIdle()

            let trackedAKeys: [(kind: String, id: String)] = [
                (ItemSyncKind.person, personA.id.uuidString),
                (ItemSyncKind.company, companyAID.uuidString),
                (ItemSyncKind.label, labelA.id.uuidString),
                (ItemSyncKind.space, spaceA.id.uuidString),
                (ItemSyncKind.promiseStatus, statusA.id),
                (ItemSyncKind.promise, promiseA.id.uuidString),
                (ItemSyncKind.ownerEmails, ItemSyncKind.ownerEmailsID)
            ]
            for (kind, id) in trackedAKeys {
                let st = try XCTUnwrap(try mac.db.syncItemState(kind: kind, id: id), "[\(tag)] missing state for \(kind)")
                XCTAssertFalse(st.dirty, "[\(tag)] pre-switch dirty mismatch for \(kind)")
            }

            // Switch to foreign Account B.
            clock.advance(by: 10)
            await transport.setAccountState(.available(accountHash: acctB), server: serverB)
            await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
            await service.waitForIdle()

            // Create fresh items while on foreign Account B alongside the action: under the single
            // home-account rule they stay local and wait for home Account A, never hitting Server B.
            clock.advance(by: 5)
            let labelB = try mac.db.createLabel(name: "LOCAL-UNDER-B-Label-\(tag)", icon: "bookmark", color: "green", at: clock.now)
            let spaceB = try mac.db.createSpace(name: "LOCAL-UNDER-B-Space-\(tag)", description: "LOCAL-UNDER-B-SpaceDesc", at: clock.now)
            let statusB = try mac.db.addPromiseStatus(stage: .started, name: "LOCAL-B-\(tag.prefix(14))", at: clock.now)
            _ = try mac.db.updatePromiseStatus(statusB.id, description: "LOCAL-UNDER-B-StatusDesc", at: clock.now)
            let personB = try mac.db.savePerson(
                email: "local.under.b.\(tag)@local-b-corp.example",
                PersonChanges(name: "LOCAL-UNDER-B-Person", label: .id(labelB.id), role: "LOCAL-UNDER-B-Role"),
                at: clock.now
            ).person
            let companyBID = try XCTUnwrap(try mac.db.person(personB.id)?.companyID)
            let promiseB = try mac.db.createPromise(
                PromiseDraft(title: "LOCAL-UNDER-B-Promise-\(tag)", status: statusB, direction: .owe, personID: personB.id),
                at: clock.now
            ).promise

            // Execute the action under Account B.
            clock.advance(by: 10)
            switch action {
            case .splitRecording:
                let secondID = try await controller.editRecording(recID, .split(at: 500_000))
                XCTAssertEqual(try mac.db.promise(promiseA.id)?.promise.cardID, RecordingNote.id(secondID))
            case .trimRecording:
                _ = try await controller.editRecording(recID, .trim(.after, at: 500_000))
                XCTAssertEqual(try mac.db.promise(promiseA.id)?.promise.quote, "")
            case .restoreCutPiece:
                let piece = try XCTUnwrap(cutPieceID)
                _ = try await controller.editRecording(recID, .restore(piece))
                XCTAssertEqual(try mac.db.promise(promiseA.id)?.promise.quote, "Deliver roadmap Friday")
            case .undoSplitMerge:
                _ = try await controller.editRecording(recID, .undoSplit)
                XCTAssertEqual(try mac.db.promise(promiseA.id)?.promise.cardID, noteID)
            case .deleteRecording:
                try await controller.delete(recID, at: clock.now)
                XCTAssertNil(try mac.db.promise(promiseA.id)?.promise.cardID)
            case .expireCutPieceCleanup:
                try await mac.db.expireRecordingPieces(now: clock.now.addingTimeInterval(40 * 86_400), store: store)
            case .migrateQuoteSources:
                try await mac.db.migratePromiseQuoteSources(using: store, recordingID: recID)
            case .retranscribeUpdate:
                try await mac.db.updateRecording(recID, status: .ready, seconds: 1, text: "00:00 Me: Alpha opening\n00:01 Speaker 1: Deliver roadmap Friday")
            case .speakerAssignAndCalendarReconcile:
                let run = try await store.analysisRun(for: recID)
                try await store.assign(.new("Nina Assigned"), to: .group(1), in: run.key, externalID: personA.id.uuidString)
                try await mac.db.updateRecording(recID, status: .ready, seconds: 1, text: "00:00 Me: Alpha opening\n00:01 Nina Assigned: Deliver roadmap Friday")
                let calEvent = CalendarEvent(
                    calendarItemExternalID: "cal-auto-\(tag)",
                    occurrenceStart: clock.now,
                    calendarID: "cal-1",
                    calendarTitle: "Work",
                    title: "Sync",
                    start: clock.now,
                    end: clock.now.addingTimeInterval(1800),
                    isAllDay: false,
                    isDeclined: false,
                    hasRecurrenceRules: false,
                    isDetached: false,
                    attendees: ["Nina Calendar"],
                    participants: [
                        CalendarParticipant(email: "asecret.nina.\(tag)@asecret-trellis.example", name: "Nina Calendar", declined: false, organizer: false)
                    ],
                    ownerEmails: ["extra.owner.\(tag)@beta-cal.example"]
                )
                try await mac.db.writer.write { db in
                    _ = try AppDatabase.reconcilePeople([calEvent], enabledIDs: ["cal-1"], at: clock.now, in: db)
                }
            case .incomingMeetingImport:
                let transfer = SyncMeetingTransfer(
                    database: mac.db,
                    store: store,
                    receivedMeetingEditsEnabled: true,
                    itemSyncEnabled: true
                )
                let (_, incomingRecord) = try await makeIncomingMeetingRecord(
                    plaudID: "plaud-b-incoming-\(UUID().uuidString)",
                    title: "Account B Meeting",
                    people: [(id: personA.id, email: "asecret.nina.\(tag)@asecret-trellis.example", name: "Nina From Meeting")],
                    at: clock.now
                )
                _ = try await transfer.importPackage(
                    SyncMeetingPackage(metadata: try XCTUnwrap(incomingRecord.metadata), compressedContent: incomingRecord.compressedContent),
                    accountHash: acctB,
                    localWriter: "mac-a",
                    now: clock.now
                )
            case .deletePerson:
                try mac.db.deletePerson(personA.id)
                XCTAssertNil(try mac.db.promise(promiseA.id)?.promise.personID)
            case .explicitManualEditsAllKinds:
                _ = try mac.db.updatePerson(personA.id, PersonChanges(about: "Edited A person under B"), at: clock.now)
                _ = try mac.db.updateCompany(companyAID, CompanyChanges(description: "Edited A company under B"), at: clock.now)
                _ = try mac.db.updateLabel(labelA.id, color: "red", at: clock.now)
                _ = try mac.db.updateSpace(spaceA.id, SpaceChanges(description: "Edited A space under B"), at: clock.now)
                _ = try mac.db.updatePromiseStatus(statusA.id, description: "Edited A status under B")
                _ = try mac.db.updatePromise(promiseA.id, PromiseChanges(title: "Edited A promise under B"), at: clock.now)
            }

            // Full sync under foreign Account B: Server B MUST have ZERO Item records (not even `item-key`)
            // and ZERO Account A meetings.
            await service.localItemsChanged()
            await service.syncNow(trigger: .poll)
            await service.waitForIdle()

            let rawKeyB = await service.itemNamingKey(forAccountHash: acctB)
            XCTAssertNil(rawKeyB, "[\(tag)] Foreign Account B must never create an Item naming key")
            let serverBAllItems = await serverB.itemRecords()
            XCTAssertTrue(serverBAllItems.isEmpty, "[\(tag)] Foreign Server B must have ZERO Item records: \(serverBAllItems.map(\.recordName))")
            let leakedMeetings = await serverB.fetch(since: 0).records.filter {
                $0.recordType == CloudSyncSchema.meetingRecordType
            }
            XCTAssertTrue(leakedMeetings.isEmpty, "[\(tag)] Account A meeting leaked to Server B")

            // Switch BACK to home Account A and sync: items created while on B upload to home A cleanly.
            clock.advance(by: 10)
            await transport.setAccountState(.available(accountHash: acctA), server: serverA)
            await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
            await service.waitForIdle()

            let rawKeyA = await service.itemNamingKey(forAccountHash: acctA)
            let keyA = try XCTUnwrap(rawKeyA)
            let serverARecordNames = Set(await serverA.itemRecords().map(\.recordName))
            for (kind, id) in [
                (ItemSyncKind.person, personB.id.uuidString),
                (ItemSyncKind.company, companyBID.uuidString),
                (ItemSyncKind.label, labelB.id.uuidString),
                (ItemSyncKind.space, spaceB.id.uuidString),
                (ItemSyncKind.promiseStatus, statusB.id),
                (ItemSyncKind.promise, promiseB.id.uuidString)
            ] {
                let expectedName = CloudSyncSchema.itemRecordName(kind: kind, id: id, key: keyA)
                XCTAssertTrue(serverARecordNames.contains(expectedName), "[\(tag)] Local \(kind) created under B must upload to home Account A on return")
            }

            controllerTask.cancel()
            await controllerTask.value
            await service.setEnabled(false)
        }
    }

    func testReturnToAccountAUploadsMovedQuoteAfterSplitUnderAccountB() async throws {
        let clock = TestClock(baseTime)
        let macA1 = try makeMac("return-a-mac1", clock: clock)
        let macA2 = try makeMac("return-a-mac2", clock: clock)
        let storeA1 = try await MeetingStore.open(in: EngineDirectory(root: macA1.dir.appending(path: "Recordings")))
        let storeA2 = try await MeetingStore.open(in: EngineDirectory(root: macA2.dir.appending(path: "Recordings")))
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-a-return")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_acct-b-return")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport1 = FakeCloudTransport(
            server: serverA,
            clientID: "mac-a1",
            accountState: .available(accountHash: acctA)
        )
        let transport2 = FakeCloudTransport(
            server: serverA,
            clientID: "mac-a2",
            accountState: .available(accountHash: acctA)
        )
        let service1 = makeService(
            db: macA1.db,
            transport: transport1,
            clock: clock,
            recordingStore: { storeA1 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let service2 = makeService(
            db: macA2.db,
            transport: transport2,
            clock: clock,
            recordingStore: { storeA2 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await service2.setEnabled(true, trigger: .startup)
        await service2.waitForIdle()

        // 1. Under Account A: create recording + promise with quote in second half and sync to Server A and Mac A2
        // BEFORE starting the recording controller so its background scheduler never races with seeding.
        let (recID, note1ID) = try await recordTwoHalfMeeting(
            in: macA1,
            store: storeA1,
            title: "Roadmap Call",
            accountHash: acctA,
            at: clock.now
        )
        let promise = try macA1.db.createPromise(
            PromiseDraft(
                title: "Ship roadmap",
                direction: .owe,
                personName: "Alex",
                cardID: note1ID,
                quote: "Deliver roadmap Friday",
                quoteAt: 0
            ),
            at: clock.now
        ).promise
        try await macA1.db.migratePromiseQuoteSources(using: storeA1, recordingID: recID)

        let (controller1, controllerTask) = try await makeRecordingController(for: macA1, store: storeA1)
        defer { controllerTask.cancel() }

        await service1.localItemsChanged()
        await service1.syncNow(trigger: .localChange)
        await service1.waitForIdle()
        await service2.syncNow(trigger: .poll)
        await service2.waitForIdle()

        XCTAssertEqual(try macA2.db.promise(promise.id)?.promise.cardID, note1ID)
        let revBeforeSplit = try XCTUnwrap(try macA1.db.syncItemState(kind: ItemSyncKind.promise, id: promise.id.uuidString)?.serverRevision)

        // 2. Switch Mac 1 to Account B and split the recording at 500_000 µs (moving quote to Part 2).
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()

        clock.advance(by: 10)
        let secondID = try await controller1.editRecording(recID, .split(at: 500_000))
        let note2ID = RecordingNote.id(secondID)
        XCTAssertEqual(try macA1.db.promise(promise.id)?.promise.cardID, note2ID)

        // Sync under Account B: serverB gets nothing, promise remains owned by Account A with dirty == true
        // queued for Account A's return.
        await service1.localItemsChanged()
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()

        let stateUnderB = try XCTUnwrap(try macA1.db.syncItemState(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        XCTAssertTrue(stateUnderB.dirty)
        let serverBItems = await serverB.itemRecords()
        XCTAssertTrue(serverBItems.isEmpty, "Foreign Server B must receive zero Item records (including naming key)")

        // 3. Switch Mac 1 BACK to home Account A: the moved quote must upload to Server A and reach Mac A2!
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await service1.waitForIdle()

        let stateAfterReturnA = try XCTUnwrap(try macA1.db.syncItemState(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        XCTAssertFalse(stateAfterReturnA.dirty)
        XCTAssertGreaterThan(stateAfterReturnA.serverRevision, revBeforeSplit, "Moved quote must upload to Account A after returning")

        await service2.syncNow(trigger: .poll)
        await service2.waitForIdle()

        let syncedOnA2 = try XCTUnwrap(try macA2.db.promise(promise.id))
        XCTAssertEqual(syncedOnA2.promise.cardID, note2ID, "Peer Mac on Account A must receive moved cardID")
        let quoteSourceOnA2: String? = try await macA2.db.writer.read { db in
            try String.fetchOne(db, sql: "SELECT recordingID FROM promiseQuoteSources WHERE ownerKind = 'promise' AND ownerID = ?", arguments: [promise.id.uuidString])
        }
        XCTAssertEqual(quoteSourceOnA2, secondID.uuidString, "Peer Mac on Account A must receive moved promiseQuoteSources recordingID")

        controllerTask.cancel()
        await controllerTask.value
        await service1.setEnabled(false)
        await service2.setEnabled(false)
    }

    func testDisabledItemSyncReconcilePeopleIssuesZeroSyncItemQueriesAndStaysFast() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("disabled-reconcile-perf", clock: clock, itemSyncEnabled: false)
        XCTAssertFalse(mac.db.isItemSyncTrackingEnabled)

        // Build 500 participants across calendar events (first empty-name insert, then non-empty fill).
        let emptyParticipants = (0..<500).map { i in
            CalendarParticipant(email: "guest.\(i)@example.test", name: "", declined: false, organizer: false)
        }
        let namedParticipants = (0..<500).map { i in
            CalendarParticipant(email: "guest.\(i)@example.test", name: "Guest \(i)", declined: false, organizer: false)
        }
        let event1 = CalendarEvent(
            calendarItemExternalID: "perf-evt-1",
            occurrenceStart: clock.now,
            calendarID: "cal-perf",
            calendarTitle: "Work",
            title: "All Hands 1",
            start: clock.now,
            end: clock.now.addingTimeInterval(3600),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: [],
            participants: emptyParticipants,
            ownerEmails: []
        )
        let event2 = CalendarEvent(
            calendarItemExternalID: "perf-evt-2",
            occurrenceStart: clock.now.addingTimeInterval(7200),
            calendarID: "cal-perf",
            calendarTitle: "Work",
            title: "All Hands 2",
            start: clock.now.addingTimeInterval(7200),
            end: clock.now.addingTimeInterval(10_800),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: [],
            participants: namedParticipants,
            ownerEmails: []
        )

        let window = DateInterval(start: clock.now.addingTimeInterval(-3600), end: clock.now.addingTimeInterval(86_400))
        let firstDay = clock.now.addingTimeInterval(-86_400)
        // Seed 500 unnamed people first so the measured pass exercises both INSERT OR IGNORE and UPDATE name.
        try await mac.db.reconcile(ReconcileInput(
            events: [event1],
            lookups: [:],
            availableIDs: ["cal-perf"],
            enabledIDs: ["cal-perf"],
            interval: window,
            now: clock.now,
            firstDay: firstDay
        ))

        // Measure clean wall-clock time without db.trace overhead first.
        let cleanStart = ContinuousClock.now
        try await mac.db.reconcile(ReconcileInput(
            events: [event1, event2],
            lookups: [:],
            availableIDs: ["cal-perf"],
            enabledIDs: ["cal-perf"],
            interval: window,
            now: clock.now,
            firstDay: firstDay
        ))
        let cleanElapsed = ContinuousClock.now - cleanStart
        let cleanMS = Double(cleanElapsed.components.seconds) * 1000.0 + Double(cleanElapsed.components.attoseconds) / 1e15

        // Now trace a fresh disabled DB to verify the wrapper issues literally 0 SQL queries.
        let macTraced = try makeMac("disabled-reconcile-trace", clock: clock, itemSyncEnabled: false)
        try await macTraced.db.reconcile(ReconcileInput(
            events: [event1],
            lookups: [:],
            availableIDs: ["cal-perf"],
            enabledIDs: ["cal-perf"],
            interval: window,
            now: clock.now,
            firstDay: firstDay
        ))

        final class QueryCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        let syncItemQueries = QueryCounter()
        try await macTraced.db.writer.write { db in
            db.trace { event in
                if case .statement(let stmt) = event {
                    let sql = stmt.sql
                    if sql.contains("syncItems") || sql.contains("sync_items_home_account") {
                        syncItemQueries.increment()
                    }
                }
            }
        }

        try await macTraced.db.reconcile(ReconcileInput(
            events: [event1, event2],
            lookups: [:],
            availableIDs: ["cal-perf"],
            enabledIDs: ["cal-perf"],
            interval: window,
            now: clock.now,
            firstDay: firstDay
        ))
        print(String(format: "BENCH disabled-item-sync reconcile 500 participants: %.2f ms (no-trace), syncItemQueries=%d", cleanMS, syncItemQueries.value))

        XCTAssertEqual(syncItemQueries.value, 0, "Disabled item sync must issue zero syncItems SQL queries")
        let peopleCount = try await mac.db.writer.read { try AppDatabase.allPeople(in: $0).count }
        XCTAssertEqual(peopleCount, 500)
        XCTAssertEqual(try mac.db.person(AppDatabase.personID(for: "guest.499@example.test"))?.name, "Guest 499")
    }

    func testThreeReviewScenariosNeverLeakAcrossAccountsAndPreserveMovedQuote() async throws {
        // Scenario 1: Split under B moves A's promise quote, then explicit promise edit under B ->
        // must never leak to B and must preserve BOTH moved quote and edit upon returning to A.
        do {
            let clock = TestClock(baseTime)
            let mac1 = try makeMac("rev-s1-m1", clock: clock)
            let macA2 = try makeMac("rev-s1-a2", clock: clock)
            let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir.appending(path: "Recordings")))
            let storeA2 = try await MeetingStore.open(in: EngineDirectory(root: macA2.dir.appending(path: "Recordings")))
            let acctA = CloudSyncAccountIdentity.hash(recordName: "_rev-s1-a")
            let acctB = CloudSyncAccountIdentity.hash(recordName: "_rev-s1-b")
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transport2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock, recordingStore: { store1 }, expectsRecordingStore: true, receivedMeetingEditsEnabled: true, itemSyncEnabled: true)
            let service2 = makeService(db: macA2.db, transport: transport2, clock: clock, recordingStore: { storeA2 }, expectsRecordingStore: true, receivedMeetingEditsEnabled: true, itemSyncEnabled: true)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await service2.setEnabled(true, trigger: .startup)
            await service2.waitForIdle()

            let (recID, note1ID) = try await recordTwoHalfMeeting(in: mac1, store: store1, title: "S1 Call", accountHash: acctA, at: clock.now)
            let promise = try mac1.db.createPromise(
                PromiseDraft(title: "S1 Promise", direction: .owe, personName: "Alex", cardID: note1ID, quote: "Deliver roadmap Friday", quoteAt: 0),
                at: clock.now
            ).promise
            try await mac1.db.migratePromiseQuoteSources(using: store1, recordingID: recID)
            let (controller, controllerTask) = try await makeRecordingController(for: mac1, store: store1)
            defer { controllerTask.cancel() }

            await service1.localItemsChanged()
            await service1.syncNow(trigger: .localChange)
            await service1.waitForIdle()
            await service2.syncNow(trigger: .poll)
            await service2.waitForIdle()

            // Switch to B, split (moving quote), AND explicitly edit the promise under B.
            clock.advance(by: 10)
            await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
            await service1.waitForIdle()

            clock.advance(by: 10)
            let secondID = try await controller.editRecording(recID, .split(at: 500_000))
            let note2ID = RecordingNote.id(secondID)
            clock.advance(by: 5)
            _ = try mac1.db.updatePromise(promise.id, PromiseChanges(title: "S1 Promise Updated"), at: clock.now)

            await service1.localItemsChanged()
            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()

            let leakedToB = await serverB.itemRecords()
            XCTAssertTrue(leakedToB.isEmpty, "[Scenario 1] Foreign Server B must receive zero Item records: \(leakedToB.map(\.recordName))")

            // Return to A: moved quote AND edit must arrive on Mac A2.
            clock.advance(by: 10)
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
            await service1.waitForIdle()
            await service2.syncNow(trigger: .poll)
            await service2.waitForIdle()

            let syncedA2 = try XCTUnwrap(try macA2.db.promise(promise.id))
            XCTAssertEqual(syncedA2.promise.cardID, note2ID, "[Scenario 1] Moved quote cardID must not be lost after explicit edit under B")
            XCTAssertEqual(syncedA2.promise.title, "S1 Promise Updated")

            controllerTask.cancel()
            await controllerTask.value
            await service1.setEnabled(false)
            await service2.setEnabled(false)
        }

        // Scenario 2: Deleting a person under B must never upload Account A's promise to B.
        do {
            let clock = TestClock(baseTime)
            let mac1 = try makeMac("rev-s2-m1", clock: clock)
            let macA2 = try makeMac("rev-s2-a2", clock: clock)
            let acctA = CloudSyncAccountIdentity.hash(recordName: "_rev-s2-a")
            let acctB = CloudSyncAccountIdentity.hash(recordName: "_rev-s2-b")
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transport2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
            let service2 = makeService(db: macA2.db, transport: transport2, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await service2.setEnabled(true, trigger: .startup)
            await service2.waitForIdle()

            let personA = try mac1.db.savePerson(email: "s2.person@alpha.example", PersonChanges(name: "S2 Person"), at: clock.now).person
            let promiseA = try mac1.db.createPromise(
                PromiseDraft(title: "S2 Confidential Promise", direction: .owe, personID: personA.id, personName: "S2 Person"),
                at: clock.now
            ).promise
            await service1.localItemsChanged()
            await service1.waitForIdle()
            await service2.syncNow(trigger: .poll)
            await service2.waitForIdle()

            clock.advance(by: 10)
            await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
            await service1.waitForIdle()

            clock.advance(by: 10)
            try mac1.db.deletePerson(personA.id)
            await service1.localItemsChanged()
            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()

            let leakedToB = await serverB.itemRecords()
            XCTAssertTrue(leakedToB.isEmpty, "[Scenario 2] Foreign Server B must receive zero Item records: \(leakedToB.map(\.recordName))")

            clock.advance(by: 10)
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
            await service1.waitForIdle()
            await service2.syncNow(trigger: .poll)
            await service2.waitForIdle()
            XCTAssertNil(try macA2.db.promise(promiseA.id)?.promise.personID)

            await service1.setEnabled(false)
            await service2.setEnabled(false)
        }

        // Scenario 3: ownerEmails calendar reconcile under B must never transfer A's ownerEmails to B.
        do {
            let clock = TestClock(baseTime)
            let mac1 = try makeMac("rev-s3-m1", clock: clock)
            let acctA = CloudSyncAccountIdentity.hash(recordName: "_rev-s3-a")
            let acctB = CloudSyncAccountIdentity.hash(recordName: "_rev-s3-b")
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()

            let evtA = CalendarEvent(
                calendarItemExternalID: "s3-evt-a",
                occurrenceStart: clock.now,
                calendarID: "cal-a",
                calendarTitle: "Work",
                title: "A Sync",
                start: clock.now,
                end: clock.now.addingTimeInterval(1800),
                isAllDay: false,
                isDeclined: false,
                hasRecurrenceRules: false,
                isDetached: false,
                attendees: [],
                participants: [],
                ownerEmails: ["owner-secret-a@alpha.example"]
            )
            try await mac1.db.writer.write { db in
                _ = try AppDatabase.reconcilePeople([evtA], enabledIDs: ["cal-a"], at: clock.now, in: db)
            }
            await service1.localItemsChanged()
            await service1.waitForIdle()

            clock.advance(by: 10)
            await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
            await service1.waitForIdle()

            let evtB = CalendarEvent(
                calendarItemExternalID: "s3-evt-b",
                occurrenceStart: clock.now,
                calendarID: "cal-b",
                calendarTitle: "Personal",
                title: "B Sync",
                start: clock.now,
                end: clock.now.addingTimeInterval(1800),
                isAllDay: false,
                isDeclined: false,
                hasRecurrenceRules: false,
                isDetached: false,
                attendees: [],
                participants: [],
                ownerEmails: ["owner-b@beta.example"]
            )
            try await mac1.db.writer.write { db in
                _ = try AppDatabase.reconcilePeople([evtB], enabledIDs: ["cal-b"], at: clock.now, in: db)
            }
            await service1.localItemsChanged()
            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()

            let leakedToB = await serverB.itemRecords()
            XCTAssertTrue(leakedToB.isEmpty, "[Scenario 3] Foreign Server B must receive zero Item records: \(leakedToB.map(\.recordName))")

            await service1.setEnabled(false)
        }
    }

    func testSplitRecordingWithUnchangedPromiseContentCreatesNoUpload() async throws {
        let clock = TestClock(baseTime)
        let mac = try makeMac("split-no-upload", clock: clock)
        let store = try await MeetingStore.open(in: EngineDirectory(root: mac.dir.appending(path: "Recordings")))
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-split-noop")
        let serverA = FakeCloudServer()
        let transport = FakeCloudTransport(server: serverA, clientID: "mac-a", accountState: .available(accountHash: acctA))
        let service = makeService(db: mac.db, transport: transport, clock: clock, recordingStore: { store }, expectsRecordingStore: true, receivedMeetingEditsEnabled: true, itemSyncEnabled: true)

        await service.setEnabled(true, trigger: .startup)
        await service.waitForIdle()

        let (recID, note1ID) = try await recordTwoHalfMeeting(in: mac, store: store, title: "Split No-Op", accountHash: acctA, at: clock.now)
        // Promise 1: quote in first half (stays in Part 1 unchanged on split at 500_000 µs).
        let pFirstHalf = try mac.db.createPromise(
            PromiseDraft(title: "First half promise", direction: .owe, personName: "Alex", cardID: note1ID, quote: "Alpha opening", quoteAt: 0),
            at: clock.now
        ).promise
        // Promise 2: no quote at all (stays on Part 1 unchanged).
        let pNoQuote = try mac.db.createPromise(
            PromiseDraft(title: "No quote promise", direction: .owe, personName: "Alex", cardID: note1ID),
            at: clock.now
        ).promise
        // Promise 3: quote in second half (moves to Part 2 -> MUST upload).
        let pSecondHalf = try mac.db.createPromise(
            PromiseDraft(title: "Second half promise", direction: .owe, personName: "Alex", cardID: note1ID, quote: "Deliver roadmap Friday", quoteAt: 0),
            at: clock.now
        ).promise
        try await mac.db.migratePromiseQuoteSources(using: store, recordingID: recID)

        let (controller, controllerTask) = try await makeRecordingController(for: mac, store: store)
        defer { controllerTask.cancel() }

        await service.localItemsChanged()
        await service.syncNow(trigger: .localChange)
        await service.waitForIdle()

        let revFirstBefore = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pFirstHalf.id.uuidString)?.serverRevision)
        let revNoQuoteBefore = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pNoQuote.id.uuidString)?.serverRevision)
        let revSecondBefore = try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pSecondHalf.id.uuidString)?.serverRevision)

        clock.advance(by: 10)
        let secondID = try await controller.editRecording(recID, .split(at: 500_000))

        XCTAssertFalse(try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pFirstHalf.id.uuidString)?.dirty),
                       "Unchanged first-half promise must not be marked dirty by split")
        XCTAssertFalse(try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pNoQuote.id.uuidString)?.dirty),
                       "Unchanged no-quote promise must not be marked dirty by split")
        XCTAssertTrue(try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pSecondHalf.id.uuidString)?.dirty),
                      "Moved second-half promise must be marked dirty by split")

        await service.localItemsChanged()
        await service.waitForIdle()

        XCTAssertEqual(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pFirstHalf.id.uuidString)?.serverRevision, revFirstBefore,
                       "Split that did not change first-half promise content must not upload it")
        XCTAssertEqual(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pNoQuote.id.uuidString)?.serverRevision, revNoQuoteBefore,
                       "Split that did not change no-quote promise content must not upload it")
        XCTAssertGreaterThan(try XCTUnwrap(try mac.db.syncItemState(kind: ItemSyncKind.promise, id: pSecondHalf.id.uuidString)?.serverRevision), revSecondBefore)
        XCTAssertEqual(try mac.db.promise(pSecondHalf.id)?.promise.cardID, RecordingNote.id(secondID))

        controllerTask.cancel()
        await controllerTask.value
        await service.setEnabled(false)
    }

    func testFourThousandForeignAccountCardsReconcileAndLinkCompaniesAtOwnCardSpeed() async throws {
        let count = 4_000
        let clock = TestClock(baseTime)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_acct-4k-a")

        let participants = (0..<count).map { i in
            CalendarParticipant(
                email: "member.\(i)@org\(i % 200).example",
                name: "Member \(i)",
                declined: false,
                organizer: false
            )
        }
        let event = CalendarEvent(
            calendarItemExternalID: "perf-4k-evt",
            occurrenceStart: clock.now,
            calendarID: "cal-4k",
            calendarTitle: "Work",
            title: "Company Sync",
            start: clock.now,
            end: clock.now.addingTimeInterval(3600),
            isAllDay: false,
            isDeclined: false,
            hasRecurrenceRules: false,
            isDetached: false,
            attendees: [],
            participants: participants,
            ownerEmails: []
        )

        func seedFourThousandUnnamed(in db: AppDatabase) async throws {
            let stamp = AppDatabase.timestamp(clock.now)
            try await db.writer.write { rawDB in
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
                for p in participants {
                    let id = AppDatabase.personID(for: p.email).uuidString
                    try rawDB.execute(
                        sql: "INSERT INTO people(id, email, name, createdAt, updatedAt) VALUES (?, ?, '', ?, ?)",
                        arguments: [id, p.email, stamp, stamp]
                    )
                    try rawDB.execute(
                        sql: "INSERT INTO syncItems(kind, id, serverRevision, serverWriter, dirty, dirtyAt, updatedAt) VALUES (?, ?, 1, 'mac-a', 0, '', ?)",
                        arguments: [ItemSyncKind.person, id, stamp]
                    )
                }
            }
        }

        // 1. Measure 4,000 cards with itemSync disabled (baseline).
        let macDisabled = try makeMac("perf-4k-disabled", clock: clock, itemSyncEnabled: false)
        try await seedFourThousandUnnamed(in: macDisabled.db)

        let disabledStart = ContinuousClock.now
        try await macDisabled.db.writer.write { db in
            _ = try AppDatabase.reconcilePeople([event], enabledIDs: ["cal-4k"], at: clock.now, in: db)
        }
        let disabledElapsed = ContinuousClock.now - disabledStart
        let disabledMS = Double(disabledElapsed.components.seconds) * 1000.0 + Double(disabledElapsed.components.attoseconds) / 1e15

        // 2. Measure 4,000 cards with itemSync enabled and home account A persisted.
        let macEnabled = try makeMac("perf-4k-enabled", clock: clock, itemSyncEnabled: true)
        _ = try macEnabled.db.resolveOrPersistItemSyncHomeAccount(acctA)
        try await seedFourThousandUnnamed(in: macEnabled.db)

        let enabledStart = ContinuousClock.now
        try await macEnabled.db.writer.write { db in
            _ = try AppDatabase.reconcilePeople([event], enabledIDs: ["cal-4k"], at: clock.now, in: db)
        }
        let enabledElapsed = ContinuousClock.now - enabledStart
        let enabledMS = Double(enabledElapsed.components.seconds) * 1000.0 + Double(enabledElapsed.components.attoseconds) / 1e15

        print(String(format: "BENCH 4000-cards reconcile+linkCompanies: disabled=%.2f ms, enabled=%.2f ms", disabledMS, enabledMS))

        let dirtyPeople = try await macEnabled.db.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncItems WHERE kind = ? AND dirty = 1", arguments: [ItemSyncKind.person]) ?? 0
        }
        let autoCompanies = try await macEnabled.db.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM companies WHERE auto = 1") ?? 0
        }
        XCTAssertEqual(dirtyPeople, count)
        XCTAssertEqual(autoCompanies, 200)
        XCTAssertLessThan(enabledMS, max(disabledMS * 4.0, disabledMS + 500.0),
                          "4,000 cards must reconcile quickly (disabled=\(disabledMS)ms, enabled=\(enabledMS)ms)")
    }

    func testHomeAccountChosenOnceFromArchiveOrLastOrFirstConfirmedAndNeverChanges() async throws {
        let clock = TestClock(baseTime)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_home-rule-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_home-rule-b")
        let acctC = CloudSyncAccountIdentity.hash(recordName: "_home-rule-c")

        // Case 1: Archive account exists alongside a newer lastAccountHash -> archive wins and never changes.
        do {
            let mac = try makeMac("home-from-archive", clock: clock, itemSyncEnabled: true)
            try mac.db.setSyncStateValue(Data(acctA.utf8), forKey: CloudSyncService.archiveAccountHashKey)
            try mac.db.setSyncStateValue(Data(acctB.utf8), forKey: CloudSyncService.lastAccountHashKey)
            let serverB = FakeCloudServer()
            let transport = FakeCloudTransport(server: serverB, clientID: "m1", accountState: .available(accountHash: acctB))
            let service = makeService(db: mac.db, transport: transport, clock: clock)

            _ = try mac.db.savePerson(email: "pre.archive@example.test", PersonChanges(name: "Pre Archive"), at: clock.now)
            await service.setEnabled(true, trigger: .startup)
            await service.waitForIdle()

            XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA, "Saved archive account must win over lastAccountHash")
            let persisted = try mac.db.syncStateValue(forKey: CloudSyncService.itemHomeAccountHashKey).flatMap { String(data: $0, encoding: .utf8) }
            XCTAssertEqual(persisted, acctA)
            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty, "Zero items may upload when active account B differs from archive home account A")
            let ensureZoneCalls = await transport.ensureZoneCalls
            XCTAssertEqual(ensureZoneCalls, 0, "Foreign account with no meetings must not create zones for Item sync")
            await service.setEnabled(false)
        }

        // Case 2: No archive account, only lastAccountHash == A -> lastAccountHash wins even if active is B.
        do {
            let mac = try makeMac("home-from-last", clock: clock, itemSyncEnabled: true)
            try mac.db.setSyncStateValue(Data(acctA.utf8), forKey: CloudSyncService.lastAccountHashKey)
            let serverB = FakeCloudServer()
            let transport = FakeCloudTransport(server: serverB, clientID: "m2", accountState: .available(accountHash: acctB))
            let service = makeService(db: mac.db, transport: transport, clock: clock)

            _ = try mac.db.savePerson(email: "pre.last@example.test", PersonChanges(name: "Pre Last"), at: clock.now)
            await service.setEnabled(true, trigger: .startup)
            await service.waitForIdle()

            XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA)
            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty)
            await service.setEnabled(false)
        }

        // Case 3: Neither archive nor last exists -> first confirmed account wins and never changes across switches/restarts.
        do {
            let mac = try makeMac("home-from-first", clock: clock, itemSyncEnabled: true)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let serverC = FakeCloudServer()
            let transport = FakeCloudTransport(server: serverA, clientID: "m3", accountState: .temporarilyUnavailable)
            let service = makeService(db: mac.db, transport: transport, clock: clock)

            // Card created BEFORE enabling sync or confirming any account.
            let preCard = try mac.db.savePerson(email: "before.sync@example.test", PersonChanges(name: "Before Sync"), at: clock.now).person
            await service.setEnabled(true, trigger: .startup)
            await service.waitForIdle()
            XCTAssertNil(mac.db.itemSyncHomeAccountHash(), "Unconfirmed account must not pick home account")
            let itemsWhileUnconfirmed = await serverA.itemRecords()
            XCTAssertTrue(itemsWhileUnconfirmed.isEmpty)

            // First confirmed account is A -> becomes home and receives the pre-sync card.
            clock.advance(by: 60)
            await transport.setAccountState(.available(accountHash: acctA), server: serverA)
            await service.syncNow(trigger: .manual)
            await service.waitForIdle()
            XCTAssertEqual(mac.db.itemSyncHomeAccountHash(), acctA)
            let rawKeyA = await service.itemNamingKey(forAccountHash: acctA)
            let keyA = try XCTUnwrap(rawKeyA)
            let expectedPreCardName = CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: preCard.id.uuidString, key: keyA)
            let serverANames = Set(await serverA.itemRecords().map(\.recordName))
            XCTAssertTrue(serverANames.contains(expectedPreCardName))

            // Switch to B and then C: home stays A forever, and neither B nor C gets any Item or naming key.
            await transport.setAccountState(.available(accountHash: acctB), server: serverB)
            await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
            await service.waitForIdle()
            await transport.setAccountState(.available(accountHash: acctC), server: serverC)
            await service.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctC))
            await service.waitForIdle()
            await service.setEnabled(false)

            let reopened = try reopenMac(mac)
            XCTAssertEqual(reopened.itemSyncHomeAccountHash(), acctA)
            let serverBItems = await serverB.itemRecords()
            let serverCItems = await serverC.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty)
            XCTAssertTrue(serverCItems.isEmpty)
        }
    }

    func testOneHomeAccountCoversReviewBlockers1To6AndUniversalServerBInvariant() async throws {
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("blockers-m1", clock: clock)
        let macA2 = try makeMac("blockers-a2", clock: clock)
        let macB2 = try makeMac("blockers-b2", clock: clock)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_blockers-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_blockers-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()
        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
        let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
        let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)
        let serviceB2 = makeService(db: macB2.db, transport: transportB2, clock: clock)

        // Blocker 5: Card created BEFORE enabling sync on Mac 1.
        let preSyncPerson = try mac1.db.savePerson(
            email: "presync@alpha.example",
            PersonChanges(name: "PreSync Person", role: "Founder"),
            at: clock.now
        ).person

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        // Seed Account A cards on Mac 1 (including shared domain, label, ownerEmails, and two companies to merge).
        let sharedEmail = "sam.shared@shared-co.example"
        let personA = try mac1.db.savePerson(
            email: sharedEmail,
            PersonChanges(name: "ASECRET-Sam-A", about: "ASECRET-About-A"),
            at: clock.now
        ).person
        let deletablePersonA = try mac1.db.savePerson(
            email: "recreate.me@alpha-recreate.example",
            PersonChanges(name: "ASECRET-Recreate-Old", role: "Old Role"),
            at: clock.now
        ).person
        let companyKeepID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let companyMergeFromID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let companyKeepA = try mac1.db.createCompany(
            name: "ASECRET-KeepCo",
            description: "Keep desc",
            domains: ["keep-co.example"],
            at: clock.now,
            id: companyKeepID
        )
        let companyMergeFromA = try mac1.db.createCompany(
            name: "ASECRET-MergeSource",
            description: "Source desc",
            domains: ["merge-src.example"],
            at: clock.now,
            id: companyMergeFromID
        )
        let mergeEmployeeA = try mac1.db.savePerson(
            email: "emp@merge-src.example",
            PersonChanges(name: "ASECRET-Emp"),
            at: clock.now
        ).person
        let labelA = try mac1.db.createLabel(name: "Priority", icon: "star", color: "blue", at: clock.now)
        try await mac1.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('owner-a1@alpha.example')")
        }

        await service1.localItemsChanged()
        await service1.waitForIdle()
        await serviceA2.syncNow(trigger: .poll)
        await serviceA2.waitForIdle()
        XCTAssertEqual(try macA2.db.person(preSyncPerson.id)?.name, "PreSync Person", "Blocker 5: pre-sync card must upload to home A")

        // Seed colliding & non-colliding cards on Server B via another Mac B2 (Account B).
        let b2Person = try macB2.db.savePerson(
            email: sharedEmail,
            PersonChanges(name: "BONLY-Sam-B2", about: "BONLY-About-B2"),
            at: clock.now
        ).person
        let b2OnlyPerson = try macB2.db.savePerson(
            email: "exclusive@b2-only.example",
            PersonChanges(name: "BONLY-Exclusive-B2"),
            at: clock.now
        ).person
        let b2Label = try macB2.db.createLabel(name: "Priority", icon: "bookmark", color: "red", at: clock.now)
        let b2Company = try macB2.db.createCompany(
            name: "BONLY-SharedDomainCo",
            domains: ["keep-co.example"],
            at: clock.now
        )
        try await macB2.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('owner-b2@beta.example')")
        }
        await serviceB2.localItemsChanged()
        await serviceB2.waitForIdle()

        // Capture exact Server B snapshot before Mac 1 ever touches Account B.
        let serverBBaseline = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
        XCTAssertGreaterThanOrEqual(serverBBaseline.count, 5, "Mac B2 must have published real items onto Server B")

        // Helper: verify universal invariant on Server B and Mac 1.
        func assertUniversalServerBInvariant(_ stage: String) async throws {
            let currentB = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
            XCTAssertEqual(currentB, serverBBaseline, "[\(stage)] Server B items must remain byte-for-byte unchanged by Mac 1")
            let keyBOnMac1 = await service1.itemNamingKey(forAccountHash: acctB)
            XCTAssertNil(keyBOnMac1, "[\(stage)] Mac 1 must never store a naming key for foreign Account B")
            XCTAssertNil(try mac1.db.person(b2OnlyPerson.id), "[\(stage)] Mac B2's exclusive card must never reach Mac 1")
            XCTAssertNil(try mac1.db.company(b2Company.id), "[\(stage)] Mac B2's company must never reach Mac 1")
            XCTAssertNil(try mac1.db.labels().first { $0.id == b2Label.id }, "[\(stage)] Mac B2's label must never reach Mac 1")
            XCTAssertEqual(try mac1.db.person(personA.id)?.name, "ASECRET-Sam-A", "[\(stage)] Mac B2's colliding person must never overwrite Mac 1")
            XCTAssertFalse(try mac1.db.ownerProfile().emails.contains("owner-b2@beta.example"), "[\(stage)] Mac B2's ownerEmail must never enter Mac 1")
            _ = b2Person
        }

        // Switch Mac 1 to foreign Account B (A -> B).
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()
        try await assertUniversalServerBInvariant("after-initial-switch-to-B")

        // Blocker 1: Promise created under B referencing A's person.
        clock.advance(by: 5)
        let promiseUnderB = try mac1.db.createPromise(
            PromiseDraft(title: "Promise Created Under B", direction: .owe, personID: personA.id, personName: personA.name),
            at: clock.now
        ).promise

        // Blocker 2: ownerEmails updated under B.
        try await mac1.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('owner-added-under-b@alpha.example')")
        }

        // Blocker 3: Same domain & label touched under B.
        let labelUnderB = try mac1.db.createLabel(name: "Urgent-B-Bounce", icon: "bookmark", color: "green", at: clock.now)

        // Blocker 4: Delete AND re-create a person under B.
        try mac1.db.deletePerson(deletablePersonA.id)
        clock.advance(by: 5)
        let recreatedPerson = try mac1.db.savePerson(
            email: "recreate.me@alpha-recreate.example",
            PersonChanges(name: "ASECRET-Recreate-New", role: "New Role Under B"),
            at: clock.now
        ).person
        XCTAssertEqual(recreatedPerson.id, deletablePersonA.id)

        // Blocker 6: Merge companies under B.
        clock.advance(by: 5)
        _ = try mac1.db.mergeCompanies(into: companyKeepA.id, from: companyMergeFromA.id, at: clock.now)

        // Sync twice under B: universal invariant must hold with ZERO saveItem calls on Server B!
        let savesBeforeSyncUnderB = await transport1.saveItemCalls.count
        await service1.localItemsChanged()
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()
        let savesAfterSyncUnderB = await transport1.saveItemCalls.count
        XCTAssertEqual(savesAfterSyncUnderB, savesBeforeSyncUnderB, "Zero saveItem calls may be issued while on foreign Account B")
        try await assertUniversalServerBInvariant("after-blockers-1-to-6-under-B")

        // Switch Mac 1 back to A -> B -> A (Blocker 3 bounce) and verify Mac A2 receives ALL edits cleanly!
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await service1.waitForIdle()

        // Bounce A -> B again (Blocker 3: A -> B -> A -> B) with colliding domains & labels on Server B.
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()
        try await assertUniversalServerBInvariant("after-second-bounce-to-B")

        // Return to A and sync Mac A2.
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await service1.waitForIdle()
        await serviceA2.syncNow(trigger: .poll)
        await serviceA2.waitForIdle()

        // Verify Server A NEVER received any Mac B2 values, and Mac A2 converged on ALL edits made under B!
        await assertServerContainsNone(["BONLY-", "owner-b2@beta.example"], in: serverA, context: "blockers->serverA")
        XCTAssertEqual(try macA2.db.promise(promiseUnderB.id)?.promise.title, "Promise Created Under B", "Blocker 1: promise created under B reaches Mac A2")
        XCTAssertEqual(try macA2.db.promise(promiseUnderB.id)?.promise.personID, personA.id)
        XCTAssertTrue(try macA2.db.ownerProfile().emails.contains("owner-a1@alpha.example"), "Blocker 2: A ownerEmail preserved")
        XCTAssertTrue(try macA2.db.ownerProfile().emails.contains("owner-added-under-b@alpha.example"), "Blocker 2: local ownerEmail reaches A2")
        XCTAssertFalse(try macA2.db.ownerProfile().emails.contains("owner-b2@beta.example"), "Blocker 2: B2 ownerEmail never leaks to A2")
        XCTAssertNotNil(try macA2.db.labels().first { $0.id == labelA.id })
        XCTAssertNotNil(try macA2.db.labels().first { $0.id == labelUnderB.id })
        XCTAssertEqual(try macA2.db.person(recreatedPerson.id)?.name, "ASECRET-Recreate-New", "Blocker 4: recreated person reaches Mac A2")
        XCTAssertEqual(try macA2.db.person(recreatedPerson.id)?.role, "New Role Under B")
        let mergedCompanyOnA2 = try XCTUnwrap(try macA2.db.company(companyKeepA.id))
        XCTAssertEqual(mergedCompanyOnA2.name, "ASECRET-KeepCo", "Blocker 6: surviving home company stays intact on Mac A2")
        XCTAssertEqual(try macA2.db.person(mergeEmployeeA.id)?.companyID, companyKeepA.id, "Blocker 6: repointed employee reaches Mac A2")

        await service1.setEnabled(false)
        await serviceA2.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testFetchTokenAdvancesOnForeignBMeetingsAndDeliversMissedAItemsAfterReturnAndRestart() async throws {
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("token-m1", clock: clock)
        let macA2 = try makeMac("token-a2", clock: clock)
        let macB2 = try makeMac("token-b2", clock: clock)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_token-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_token-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
        let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
        let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)
        let serviceB2 = makeService(db: macB2.db, transport: transportB2, clock: clock)

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        // 1. Seed initial Item on A, and seed BOTH a Meeting AND an Item on Server B via Mac B2.
        let initialA = try macA2.db.savePerson(email: "init.a@alpha.example", PersonChanges(name: "Init A"), at: clock.now).person
        await serviceA2.localItemsChanged()
        await serviceA2.waitForIdle()
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()
        XCTAssertEqual(try mac1.db.person(initialA.id)?.name, "Init A")

        let foreignItemB = try macB2.db.savePerson(email: "foreign.b@beta.example", PersonChanges(name: "Foreign Item B"), at: clock.now).person
        await serviceB2.localItemsChanged()
        await serviceB2.waitForIdle()
        let (meetingBID, meetingBRecord) = try await makeIncomingMeetingRecord(
            plaudID: "plaud-b-token-\(UUID().uuidString)",
            title: "Server B Meeting",
            people: [(id: foreignItemB.id, email: "foreign.b@beta.example", name: "Foreign Item B")],
            at: clock.now
        )
        await serverB.put(meetingBRecord)
        let serverBItemsBaseline = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }

        // 2. Switch Mac 1 to foreign Account B:
        //    Meeting B imports cleanly, B's fetch token advances (second poll sees 0 new records),
        //    and Server B's Item record is completely ignored.
        let commitsBeforeB = await transport1.commitCalls
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()

        let commitsAfterFirstB = await transport1.commitCalls
        XCTAssertGreaterThan(commitsAfterFirstB, commitsBeforeB, "Confirmed foreign Account B must advance its own fetch token for meetings")
        XCTAssertEqual(try mac1.db.note(meetingBID)?.title, "Server B Meeting")
        XCTAssertNil(try mac1.db.person(foreignItemB.id), "Foreign Account B Item must be ignored on Mac 1")
        let rollbacksBeforeSecondPollB = await transport1.rollbackCalls
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()
        let rollbacksAfterSecondPollB = await transport1.rollbackCalls
        XCTAssertEqual(rollbacksAfterSecondPollB, rollbacksBeforeSecondPollB, "Second poll on B must not roll back")
        let serverBItemsNow = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
        XCTAssertEqual(serverBItemsNow, serverBItemsBaseline)

        // 3. While Mac 1 is on B, Mac A2 uploads a new Item to Server A.
        clock.advance(by: 5)
        let missedWhileOnB = try macA2.db.savePerson(email: "missed.a1@alpha.example", PersonChanges(name: "Missed While On B"), at: clock.now).person
        await serviceA2.localItemsChanged()
        await serviceA2.waitForIdle()

        // 4. Return to home A (in-session A -> B -> A): missed Item arrives cleanly!
        await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await service1.waitForIdle()
        XCTAssertEqual(try mac1.db.person(missedWhileOnB.id)?.name, "Missed While On B",
                       "Items added to A while Mac 1 was on B must arrive after returning to A")

        // 5. Switch to B again, then RESTART the app while still on B, add another Item on Mac A2,
        //    and return to A AFTER the restart!
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()
        await service1.setEnabled(false)
        await service1.waitForIdle()

        clock.advance(by: 5)
        let missedAcrossRestart = try macA2.db.savePerson(email: "missed.a2@alpha.example", PersonChanges(name: "Missed Across Restart"), at: clock.now).person
        await serviceA2.localItemsChanged()
        await serviceA2.waitForIdle()

        // Reopen Mac 1 under B (simulated full app restart while on foreign Account B).
        let restartedDB = try reopenMac(mac1)
        let restartedTransport = FakeCloudTransport(server: serverB, clientID: "m1-restarted", accountState: .available(accountHash: acctB))
        let restartedService = makeService(db: restartedDB, transport: restartedTransport, clock: clock)
        await restartedService.setEnabled(true, trigger: .startup)
        await restartedService.waitForIdle()

        XCTAssertEqual(restartedDB.itemSyncHomeAccountHash(), acctA, "Home account must survive app restart under B")
        XCTAssertNil(try restartedDB.person(foreignItemB.id), "Restart under B must still ignore Server B items")
        let serverBItemsAfterRestart = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
        XCTAssertEqual(serverBItemsAfterRestart, serverBItemsBaseline, "Restart under B must write zero items to Server B")

        // Return to home A AFTER restart under B -> missed Item arrives cleanly!
        await restartedTransport.setAccountState(.available(accountHash: acctA), server: serverA)
        await restartedService.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await restartedService.waitForIdle()

        XCTAssertEqual(try restartedDB.person(missedAcrossRestart.id)?.name, "Missed Across Restart",
                       "Items added to A before/during a restart under B must arrive after returning to A")

        await restartedService.setEnabled(false)
        await serviceA2.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testAccountSwitchMidUploadAndMidReceiveNeverLeaksToBAndNeverAdvancesAToken() async throws {
        let clock = TestClock(baseTime)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_mid-pass-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_mid-pass-b")

        // Part 1: Account switches from home A to foreign B MID-UPLOAD (between two dirty items).
        do {
            let mac1 = try makeMac("mid-up-m1", clock: clock)
            let macA2 = try makeMac("mid-up-a2", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
            let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await serviceA2.setEnabled(true, trigger: .startup)
            await serviceA2.waitForIdle()

            // Ensure naming key is already established on A so the next pass goes directly to data items.
            _ = try mac1.db.savePerson(email: "seed@midup.example", PersonChanges(name: "Seed"), at: clock.now)
            await service1.localItemsChanged()
            await service1.waitForIdle()

            // Queue two new items (using personal domains so no auto-company confuses count).
            clock.advance(by: 5)
            let p1 = try mac1.db.savePerson(email: "mid1@gmail.com", PersonChanges(name: "Mid One"), at: clock.now).person
            let p2 = try mac1.db.savePerson(email: "mid2@gmail.com", PersonChanges(name: "Mid Two"), at: clock.now).person

            // Switch transport + service to Account B mid-flight during the 1st item upload!
            let switchedOnce = LockedFlag()
            await transport1.setSaveItemHook { outgoing in
                if outgoing.metadata.kind == ItemSyncKind.person && switchedOnce.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
                }
            }

            await service1.localItemsChanged()
            await service1.waitForIdle()
            await transport1.setSaveItemHook(nil)

            // Server B must have ZERO Item records (neither p1, p2, nor item-key!).
            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty, "Mid-upload account switch to B must leave Server B with zero Item records")

            // Returning to home A finishes uploading BOTH p1 and p2 cleanly so Mac A2 sees both!
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
            await service1.waitForIdle()
            await serviceA2.syncNow(trigger: .poll)
            await serviceA2.waitForIdle()

            XCTAssertEqual(try macA2.db.person(p1.id)?.name, "Mid One")
            XCTAssertEqual(try macA2.db.person(p2.id)?.name, "Mid Two")
            await service1.setEnabled(false)
            await serviceA2.setEnabled(false)
        }

        // Part 2: Account switches / signs out MID-RECEIVE on home A -> fetch token rolls back (never advances past skipped A Items).
        do {
            let mac1 = try makeMac("mid-rx-m1", clock: clock)
            let macA2 = try makeMac("mid-rx-a2", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
            let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await serviceA2.setEnabled(true, trigger: .startup)
            await serviceA2.waitForIdle()

            // Mac A2 publishes a new person on Server A.
            let remoteA = try macA2.db.savePerson(email: "midrx@gmail.com", PersonChanges(name: "Mid Receive A"), at: clock.now).person
            await serviceA2.localItemsChanged()
            await serviceA2.waitForIdle()

            // Hook fetchChanges on Mac 1 so right before fetchChanges returns, the account signs out!
            let signedOutMidFetch = LockedFlag()
            let rollbacksBefore = await transport1.rollbackCalls
            await transport1.setFetchHook {
                if signedOutMidFetch.claim() {
                    await transport1.setAccountState(.signedOut, server: serverA)
                    await service1.handleAccountEvent(.signOut(previousAccountHash: acctA))
                }
            }

            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()
            await transport1.setFetchHook(nil)

            let rollbacksAfter = await transport1.rollbackCalls
            XCTAssertGreaterThan(rollbacksAfter, rollbacksBefore, "Mid-fetch sign-out must roll back fetch state instead of advancing past skipped Items")
            XCTAssertNil(try mac1.db.person(remoteA.id), "Skipped Item must not apply after mid-fetch sign-out")

            // Sign back into home A: because A's token did NOT advance, remoteA arrives cleanly!
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.signIn(accountHash: acctA))
            await service1.waitForIdle()
            XCTAssertEqual(try mac1.db.person(remoteA.id)?.name, "Mid Receive A")

            // Repeat with mid-fetch switch A -> B.
            let remoteA2 = try macA2.db.savePerson(email: "midrx2@gmail.com", PersonChanges(name: "Mid Receive A2"), at: clock.now).person
            await serviceA2.localItemsChanged()
            await serviceA2.waitForIdle()

            let switchedMidFetch = LockedFlag()
            let rollbacksBeforeSwitch = await transport1.rollbackCalls
            await transport1.setFetchHook {
                if switchedMidFetch.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
                }
            }
            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()
            await transport1.setFetchHook(nil)

            let rollbacksAfterSwitch = await transport1.rollbackCalls
            XCTAssertGreaterThan(rollbacksAfterSwitch, rollbacksBeforeSwitch, "Mid-fetch switch to B must roll back A's fetch state")
            XCTAssertNil(try mac1.db.person(remoteA2.id), "Item fetched before mid-fetch switch to B must not apply")

            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
            await service1.waitForIdle()
            XCTAssertEqual(try mac1.db.person(remoteA2.id)?.name, "Mid Receive A2")

            await service1.setEnabled(false)
            await serviceA2.setEnabled(false)
        }
    }

    func testForeignMeetingBidirectionalPeopleIsolationAndForeignMeetingPromiseStaysLocal() async throws {
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("mtgb-m1", clock: clock)
        let macA2 = try makeMac("mtgb-a2", clock: clock)
        let macB2 = try makeMac("mtgb-b2", clock: clock)
        let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir.appending(path: "Recordings")))
        let storeA2 = try await MeetingStore.open(in: EngineDirectory(root: macA2.dir.appending(path: "Recordings")))
        let storeB2 = try await MeetingStore.open(in: EngineDirectory(root: macB2.dir.appending(path: "Recordings")))

        let acctA = CloudSyncAccountIdentity.hash(recordName: "_mtgb-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_mtgb-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))

        let service1 = makeService(
            db: mac1.db,
            transport: transport1,
            clock: clock,
            recordingStore: { store1 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceA2 = makeService(
            db: macA2.db,
            transport: transportA2,
            clock: clock,
            recordingStore: { storeA2 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceB2 = makeService(
            db: macB2.db,
            transport: transportB2,
            clock: clock,
            recordingStore: { storeB2 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        // 1. Mac 1 (home A) owns Alice (shared email) + Home Meeting A.
        let sharedEmail = "alice.shared@corp.example"
        let bobOnlyEmail = "bob.only@beta-only.example"
        let aliceA = try mac1.db.savePerson(
            email: sharedEmail,
            PersonChanges(name: "ASECRET-Alice-Home", about: "Private Home Note"),
            at: clock.now
        ).person
        let (_, homeMeetingNoteID) = try await recordTwoHalfMeeting(
            in: mac1,
            store: store1,
            title: "Home Meeting A",
            accountHash: acctA,
            at: clock.now
        )
        await service1.localItemsChanged()
        await service1.recordingBecameReady(noteID: homeMeetingNoteID)
        await service1.waitForIdle()

        // 2. Mac B2 (Account B) records Meeting B linked to a calendar meeting with Alice B & Bob B,
        //    assigns Bob B as speaker 1, and syncs to Server B.
        let aliceB = try macB2.db.savePerson(email: sharedEmail, PersonChanges(name: "Alice B"), at: clock.now).person
        let bobB = try macB2.db.savePerson(email: bobOnlyEmail, PersonChanges(name: "Bob B"), at: clock.now).person
        let (recBID, noteBID) = try await recordTwoHalfMeeting(
            in: macB2,
            store: storeB2,
            title: "Foreign Meeting B",
            accountHash: acctB,
            at: clock.now
        )
        let calMeetingBID = UUID()
        let stampB = AppDatabase.timestamp(clock.now)
        try await macB2.db.writer.write { db in
            let attendeesJSON = String(decoding: try JSONEncoder().encode(["Alice B", "Bob B"]), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, 'ext-b', ?, 'cal-b', 'Beta Cal', 'Foreign Meeting B', ?, ?, ?)
                """, arguments: [calMeetingBID.uuidString, stampB, stampB, stampB, attendeesJSON])
            try db.execute(sql: """
                INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 1), (?, ?, 0, 0)
                """, arguments: [calMeetingBID.uuidString, aliceB.id.uuidString, calMeetingBID.uuidString, bobB.id.uuidString])
            try db.execute(sql: """
                INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'automatic')
                """, arguments: [noteBID.uuidString, calMeetingBID.uuidString])
        }
        let runB = try await storeB2.analysisRun(for: recBID)
        try await storeB2.assign(.new("Bob B"), to: .group(1), in: runB.key, externalID: bobB.id.uuidString)
        let reviewB = try await storeB2.review(runB.key)
        let bNames = try await macB2.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let bTranscript = try await RecordingTranscript(review: reviewB, names: bNames, showVoiceNames: true).text()
        try await macB2.db.updateRecording(recBID, status: .ready, seconds: 1, text: bTranscript)
        await serviceB2.recordingBecameReady(noteID: noteBID)
        await serviceB2.waitForIdle()

        // 3. Switch Mac 1 to Account B and import Meeting B.
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()

        // Verify Meeting B imported cleanly, keeps B's labels, and did NOT touch Mac 1's `people` or `meetingPeople`!
        let importedNoteB = try XCTUnwrap(try mac1.db.note(noteBID))
        XCTAssertEqual(importedNoteB.title, "Foreign Meeting B")
        XCTAssertTrue(importedNoteB.transcript.contains("Bob B"), "Foreign meeting transcript must keep speaker name even without a local people card")
        XCTAssertEqual(try mac1.db.person(aliceA.id)?.name, "ASECRET-Alice-Home", "Foreign meeting must not modify home person card")
        XCTAssertNil(try mac1.db.person(bobB.id), "Foreign meeting must not insert foreign person into local people")
        let localMeetingBPeopleCount = try await mac1.db.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meetingPeople WHERE meetingID = ?", arguments: [calMeetingBID.uuidString]) ?? 0
        }
        XCTAssertEqual(localMeetingBPeopleCount, 0, "Foreign meeting must not link local meetingPeople rows")

        // 4. Edit Meeting B's title on Mac 1 under B and upload rev 2 to Server B:
        //    must NEVER leak "ASECRET-Alice-Home" to Server B, and Mac B2 keeps its participants & labels!
        clock.advance(by: 5)
        try mac1.db.rename(noteBID, to: "Foreign Meeting B Edited")
        _ = try await mac1.db.markSyncMeetingDirty(noteBID, at: clock.now, includeReceived: true)
        await service1.localMeetingsChanged()
        await service1.waitForIdle()

        // Inspect Server B's meeting payload to confirm zero leakage of home Alice's card name.
        let serverBRecords = await serverB.fetch(since: 0).records
        let serverBMeetingRec = try XCTUnwrap(serverBRecords.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == noteBID.uuidString
        })
        let serverBContent = try SyncMeetingContent.decompress(
            try XCTUnwrap(serverBMeetingRec.compressedContent),
            expectedSHA256: try XCTUnwrap(serverBMeetingRec.metadata?.contentSHA256)
        )
        let serverBContentText = String(decoding: try serverBContent.canonicalJSON(), as: UTF8.self)
        XCTAssertFalse(serverBContentText.contains("ASECRET-Alice-Home"), "Exporting foreign meeting B must never leak home people card names to Server B")

        await serviceB2.syncNow(trigger: .poll)
        await serviceB2.waitForIdle()
        XCTAssertEqual(try macB2.db.note(noteBID)?.title, "Foreign Meeting B Edited")
        XCTAssertTrue((try macB2.db.note(noteBID)?.transcript ?? "").contains("Bob B"), "Mac B2 must keep speaker names after Mac 1 edits Meeting B")
        let b2ParticipantIDs = try await macB2.db.writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT personID FROM meetingPeople WHERE meetingID = ?", arguments: [calMeetingBID.uuidString]))
        }
        XCTAssertEqual(b2ParticipantIDs, Set([aliceB.id.uuidString, bobB.id.uuidString]),
                       "Editing foreign meeting on Mac 1 must preserve participants on Mac B2")

        // 5. Create promises on Mac 1 referencing foreign Meeting B (all 4 reference paths)
        //    PLUS promises referencing Home Meeting A and standalone (no meeting).
        let promiseByNoteCardID = try mac1.db.createPromise(
            PromiseDraft(title: "FOREIGN-MTG-DirectCard", direction: .owe, personName: "Bob B", cardID: noteBID, quote: "Deliver roadmap Friday", quoteAt: 0),
            at: clock.now
        ).promise
        let promiseByCalMeetingID = try mac1.db.createPromise(
            PromiseDraft(title: "FOREIGN-MTG-CalCard", direction: .owe, personName: "Bob B", cardID: calMeetingBID),
            at: clock.now
        ).promise
        let promiseByEventCardID = try mac1.db.createPromise(
            PromiseDraft(title: "FOREIGN-MTG-EventCard", direction: .owe, personName: "Bob B"),
            at: clock.now
        ).promise
        _ = try mac1.db.mentionPromise(promiseByEventCardID.id, cardID: noteBID, quote: "Deliver roadmap Friday", at: 0, at: clock.now)
        let promiseByQuoteSource = try mac1.db.createPromise(
            PromiseDraft(title: "FOREIGN-MTG-QuoteSource", direction: .owe, personName: "Bob B"),
            at: clock.now
        ).promise
        try await mac1.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('promise', ?, ?, 'remote', 600000, 3, 0, 1)
                """, arguments: [promiseByQuoteSource.id.uuidString, recBID.uuidString])
        }

        let promiseOnHomeMeeting = try mac1.db.createPromise(
            PromiseDraft(title: "HOME-MTG-Promise", direction: .owe, personID: aliceA.id, cardID: homeMeetingNoteID),
            at: clock.now
        ).promise
        let promiseStandalone = try mac1.db.createPromise(
            PromiseDraft(title: "HOME-Standalone-Promise", direction: .owe, personID: aliceA.id),
            at: clock.now
        ).promise

        // 6. Return to home Account A, rename Alice A (triggers drainDirtyPeople), and sync with Mac A2!
        clock.advance(by: 10)
        await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        await service1.waitForIdle()

        clock.advance(by: 5)
        _ = try mac1.db.updatePerson(aliceA.id, PersonChanges(name: "ASECRET-Alice-Renamed"), at: clock.now)
        await service1.localItemsChanged()
        await service1.localMeetingsChanged()
        await service1.waitForIdle()
        await serviceA2.syncNow(trigger: .poll)
        await serviceA2.waitForIdle()

        // Rule 4a (after return to A): renaming Alice A + drainDirtyPeople must NOT mark foreign Meeting B dirty
        // or rewrite Meeting B's transcript, and Bob B must still NOT exist in `people`.
        XCTAssertEqual(try mac1.db.syncMeeting(noteBID)?.stage, .synced, "Returning to A and draining dirty people must not dirty foreign Meeting B")
        XCTAssertFalse((try mac1.db.note(noteBID)?.transcript ?? "").contains("ASECRET-Alice-Renamed"))
        XCTAssertNil(try mac1.db.person(bobB.id), "Returning to A must not retroactively create people from foreign Meeting B")

        // Rule 4b: ALL 4 promises referencing foreign Meeting B stay local on Mac 1 and NEVER reach Server A or Mac A2,
        // while Home Meeting A's promise and the standalone promise DO upload to Server A and reach Mac A2!
        await assertServerContainsNone(["FOREIGN-MTG-"], in: serverA, context: "foreign-meeting-promises->serverA")
        for localOnlyID in [promiseByNoteCardID.id, promiseByCalMeetingID.id, promiseByEventCardID.id, promiseByQuoteSource.id] {
            XCTAssertNotNil(try mac1.db.promise(localOnlyID), "Foreign-meeting promise must remain intact locally")
            XCTAssertNil(try macA2.db.promise(localOnlyID), "Promise referencing foreign Meeting B must never upload to home Account A")
        }
        XCTAssertEqual(try macA2.db.promise(promiseOnHomeMeeting.id)?.promise.title, "HOME-MTG-Promise")
        XCTAssertEqual(try macA2.db.promise(promiseStandalone.id)?.promise.title, "HOME-Standalone-Promise")

        // 7. Pending-account meeting behaves like `main` until bound to B, then becomes foreign!
        let (pendingRecID, pendingNoteID) = try await recordTwoHalfMeeting(
            in: mac1,
            store: store1,
            title: "Pending Then B",
            accountHash: AppDatabase.pendingSyncAccountHash,
            at: clock.now
        )
        _ = pendingRecID
        let pendingPromise = try mac1.db.createPromise(
            PromiseDraft(title: "Pending-Then-B-Promise", direction: .owe, personName: "Pat", cardID: pendingNoteID),
            at: clock.now
        ).promise
        let homeStore = ItemSyncStore(database: mac1.db, writer: "m1", accountHash: acctA, enabled: true)
        XCTAssertTrue(try homeStore.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.promise, id: pendingPromise.id.uuidString)),
                      "Pending-account meeting is not foreign before account binding")
        _ = try await mac1.db.claimPendingAccountSyncMeetings(for: acctB, now: clock.now)
        XCTAssertFalse(try homeStore.dirtyItemKeys().contains(ItemSyncKey(kind: ItemSyncKind.promise, id: pendingPromise.id.uuidString)),
                       "Once pending meeting is bound to foreign Account B, promise referencing it must stay local")

        await service1.setEnabled(false)
        await serviceA2.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testRandomizedAccountSwitchesSignOutsAndMutationsPreserveIsolationAndDeliverAllAEdits() async throws {
        struct SplitMix64: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9e3779b97f4a7c15
                var z = state
                z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
                z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
                return z ^ (z >> 31)
            }
            mutating func int(in range: Range<Int>) -> Int {
                range.lowerBound + Int(next() % UInt64(range.count))
            }
        }

        var rng = SplitMix64(state: 0x51A0_2027_0042)
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("rand-m1", clock: clock)
        let macA2 = try makeMac("rand-a2", clock: clock)
        let macB2 = try makeMac("rand-b2", clock: clock)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_rand-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_rand-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
        let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
        let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)
        let serviceB2 = makeService(db: macB2.db, transport: transportB2, clock: clock)

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceA2.setEnabled(true, trigger: .startup)
        await serviceA2.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        enum ActiveMode { case acctA, acctB, signedOut }
        var mode: ActiveMode = .acctA
        var localPeople: [UUID] = []
        var localCompanies: [UUID] = []
        var localPromises: [UUID] = []
        var localSpaces: [UUID] = []
        var localLabels: [UUID] = []
        var localStatuses: [String] = []

        // Seed initial items of all 7 kinds under home Account A and colliding/non-colliding items on Mac B2.
        for i in 0..<3 {
            clock.advance(by: 2)
            let p = try mac1.db.savePerson(email: "rand.a.\(i)@a-origin-\(i).example", PersonChanges(name: "ASEED-A-\(i)", about: "ASEED-init-\(i)"), at: clock.now).person
            localPeople.append(p.id)
            if let cid = try mac1.db.person(p.id)?.companyID {
                _ = try mac1.db.updateCompany(cid, CompanyChanges(name: "ASEED-Co-\(i)", description: "ASEED-cd-\(i)"), at: clock.now)
                localCompanies.append(cid)
            }
            let st = try mac1.db.addPromiseStatus(stage: .started, name: "ASEED-Status-\(i)", at: clock.now)
            _ = try mac1.db.updatePromiseStatus(st.id, description: "ASEED-st-\(i)", at: clock.now)
            localStatuses.append(st.id)
            let pr = try mac1.db.createPromise(PromiseDraft(title: "ASEED-Promise-\(i)", status: st, direction: .owe, personID: p.id), at: clock.now).promise
            localPromises.append(pr.id)
            let sp = try mac1.db.createSpace(name: "ASEED-Space-\(i)", description: "ASEED-sp-\(i)", at: clock.now)
            localSpaces.append(sp.id)
            let lb = try mac1.db.createLabel(name: "ASEED-Label-\(i)", icon: "star", color: "blue", at: clock.now)
            localLabels.append(lb.id)
        }
        try await mac1.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('aseed.owner@a-origin.example')")
        }
        await service1.localItemsChanged()
        await service1.waitForIdle()

        _ = try macB2.db.savePerson(email: "rand.a.0@a-origin-0.example", PersonChanges(name: "BSEED-Collide-B2", about: "BSEED-CollideAbout"), at: clock.now)
        let b2OnlyPerson = try macB2.db.savePerson(email: "rand.b2.only@b-origin.example", PersonChanges(name: "BSEED-Only-B2"), at: clock.now).person
        try await macB2.db.writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO ownerEmails(email) VALUES ('bseed.owner@b-origin.example')")
        }
        await serviceB2.localItemsChanged()
        await serviceB2.waitForIdle()
        let serverBBaseline = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }

        for step in 0..<60 {
            clock.advance(by: 3)
            let op = rng.int(in: 0..<11)
            switch op {
            case 0: // Switch to foreign Account B
                if mode == .acctA {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
                    await service1.waitForIdle()
                    mode = .acctB
                } else if mode == .signedOut {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await service1.handleAccountEvent(.signIn(accountHash: acctB))
                    await service1.waitForIdle()
                    mode = .acctB
                }
            case 1: // Switch to home Account A
                if mode == .acctB {
                    await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
                    await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
                    await service1.waitForIdle()
                    mode = .acctA
                } else if mode == .signedOut {
                    await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
                    await service1.handleAccountEvent(.signIn(accountHash: acctA))
                    await service1.waitForIdle()
                    mode = .acctA
                }
            case 2: // Sign out
                if mode != .signedOut {
                    let prevHash = mode == .acctA ? acctA : acctB
                    await transport1.setAccountState(.signedOut, server: serverA)
                    await service1.handleAccountEvent(.signOut(previousAccountHash: prevHash))
                    await service1.waitForIdle()
                    mode = .signedOut
                }
            case 3: // Create new local items (whether on A, B, or signed out -> all belong to home A)
                let p = try mac1.db.savePerson(email: "rand.local.new.\(step)@a-origin.example", PersonChanges(name: "ASEED-New-\(step)"), at: clock.now).person
                localPeople.append(p.id)
                let pr = try mac1.db.createPromise(PromiseDraft(title: "ASEED-NewPr-\(step)", direction: .owe, personID: p.id), at: clock.now).promise
                localPromises.append(pr.id)
            case 4: // Edit random local person
                if let pid = localPeople.randomElement(using: &rng), try mac1.db.person(pid) != nil {
                    _ = try mac1.db.updatePerson(pid, PersonChanges(about: "ASEED-edit-step-\(step)"), at: clock.now)
                }
            case 5: // Edit random local promise
                if let prid = localPromises.randomElement(using: &rng) {
                    _ = try mac1.db.updatePromise(prid, PromiseChanges(title: "ASEED-PrEdit-\(step)", description: "ASEED-desc-\(step)"), at: clock.now)
                }
            case 6: // Edit random local space, label, company, or status
                switch step % 4 {
                case 0:
                    if let sid = localSpaces.randomElement(using: &rng) {
                        _ = try mac1.db.updateSpace(sid, SpaceChanges(description: "ASEED-SpEdit-\(step)"), at: clock.now)
                    }
                case 1:
                    if let lid = localLabels.randomElement(using: &rng) {
                        _ = try mac1.db.updateLabel(lid, color: step % 3 == 0 ? "green" : "yellow", at: clock.now)
                    }
                case 2:
                    if let cid = localCompanies.randomElement(using: &rng) {
                        _ = try mac1.db.updateCompany(cid, CompanyChanges(description: "ASEED-CoEdit-\(step)"), at: clock.now)
                    }
                default:
                    if let stid = localStatuses.randomElement(using: &rng) {
                        _ = try mac1.db.updatePromiseStatus(stid, description: "ASEED-StEdit-\(step)")
                    }
                }
            case 7: // Delete a non-primary person
                if localPeople.count > 2, let pid = localPeople.last, try mac1.db.person(pid) != nil {
                    try mac1.db.deletePerson(pid)
                    localPeople.removeLast()
                }
            case 8: // Calendar reconcile touching an existing email
                let calEvt = CalendarEvent(
                    calendarItemExternalID: "rand-cal-\(step)",
                    occurrenceStart: clock.now,
                    calendarID: "cal-rand",
                    calendarTitle: "Work",
                    title: "Rand Sync",
                    start: clock.now,
                    end: clock.now.addingTimeInterval(1800),
                    isAllDay: false,
                    isDeclined: false,
                    hasRecurrenceRules: false,
                    isDetached: false,
                    attendees: ["ASEED-A-0"],
                    participants: [CalendarParticipant(email: "rand.a.0@a-origin-0.example", name: "ASEED-A-0", declined: false, organizer: false)],
                    ownerEmails: []
                )
                try await mac1.db.writer.write { db in
                    _ = try AppDatabase.reconcilePeople([calEvt], enabledIDs: ["cal-rand"], at: clock.now, in: db)
                }
            default: // Sync current Mac
                if mode != .signedOut {
                    await service1.localItemsChanged()
                    await service1.syncNow(trigger: .poll)
                    await service1.waitForIdle()
                }
            }

            if step % 5 == 0 {
                let currentB = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
                XCTAssertEqual(currentB, serverBBaseline, "[rand-step-\(step)] Server B must remain untouched by Mac 1")
                XCTAssertNil(try mac1.db.person(b2OnlyPerson.id), "[rand-step-\(step)] Mac B2 item must never reach Mac 1")
                await assertServerContainsNone(["BSEED-"], in: serverA, context: "rand-step-\(step)->serverA")
            }
        }

        // Return Mac 1 to home Account A and converge with Mac A2.
        clock.advance(by: 10)
        if mode == .acctB {
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctB, currentAccountHash: acctA))
        } else if mode == .signedOut {
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.handleAccountEvent(.signIn(accountHash: acctA))
        }
        await service1.localItemsChanged()
        await service1.syncNow(trigger: .poll)
        await service1.waitForIdle()
        await serviceA2.syncNow(trigger: .poll)
        await serviceA2.waitForIdle()

        // Final invariants: Server B untouched; Server A has zero B2 values; Mac A2 sees EVERY local edit/creation!
        let finalB = await serverB.itemRecords().sorted { $0.recordName < $1.recordName }
        XCTAssertEqual(finalB, serverBBaseline, "Server B must remain byte-for-byte identical to Mac B2's baseline")
        await assertServerContainsNone(["BSEED-"], in: serverA, context: "rand-final->serverA")
        XCTAssertNil(try mac1.db.person(b2OnlyPerson.id))
        XCTAssertNil(try macA2.db.person(b2OnlyPerson.id))

        for pid in localPeople {
            let localP = try XCTUnwrap(try mac1.db.person(pid))
            let peerP = try XCTUnwrap(try macA2.db.person(pid), "Peer Mac A2 missing local person \(pid)")
            XCTAssertEqual(peerP.about, localP.about)
            XCTAssertEqual(peerP.name, localP.name)
        }
        for cid in localCompanies {
            XCTAssertEqual(try macA2.db.company(cid)?.description, try mac1.db.company(cid)?.description)
        }
        for stid in localStatuses {
            let localDesc = try mac1.db.promiseStatuses().first(where: { $0.id == stid })?.description
            let peerDesc = try macA2.db.promiseStatuses().first(where: { $0.id == stid })?.description
            XCTAssertEqual(peerDesc, localDesc)
        }
        for prid in localPromises {
            let localPr = try XCTUnwrap(try mac1.db.promise(prid)?.promise)
            let peerPr = try XCTUnwrap(try macA2.db.promise(prid)?.promise, "Peer Mac A2 missing local promise \(prid)")
            XCTAssertEqual(peerPr.title, localPr.title)
            XCTAssertEqual(peerPr.description, localPr.description)
            XCTAssertEqual(peerPr.personID, localPr.personID)
        }
        for sid in localSpaces {
            XCTAssertEqual(try macA2.db.space(sid)?.description, try mac1.db.space(sid)?.description)
        }
        for lid in localLabels {
            let localColor = try mac1.db.labels().first(where: { $0.id == lid })?.color
            let peerColor = try macA2.db.labels().first(where: { $0.id == lid })?.color
            XCTAssertEqual(peerColor, localColor)
        }

        await service1.setEnabled(false)
        await serviceA2.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testAccountStatusChangeDuringConfirmationDelayHaltsItemsMeetingsKeyAndKeyReset() async throws {
        final class AsyncGate: @unchecked Sendable {
            private let lock = NSLock()
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func open() {
                let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                    guard !opened else { return [] }
                    opened = true
                    let list = waiters
                    waiters.removeAll()
                    return list
                }
                for c in toResume { c.resume() }
            }
            func wait() async {
                let already = lock.withLock { opened }
                if already { return }
                await withCheckedContinuation { cont in
                    let resumeNow: Bool = lock.withLock {
                        if opened { return true }
                        waiters.append(cont)
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
            }
        }

        let clock = TestClock(baseTime)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_confirm-delay-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_confirm-delay-b")

        // (a) Delayed confirmation during Item upload: 2nd A item must NEVER upload to Server B.
        do {
            let mac1 = try makeMac("delay-up-m1", clock: clock)
            let macA2 = try makeMac("delay-up-a2", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
            let serviceA2 = makeService(db: macA2.db, transport: transportA2, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await serviceA2.setEnabled(true, trigger: .startup)
            await serviceA2.waitForIdle()

            _ = try mac1.db.savePerson(email: "seed.delay@gmail.com", PersonChanges(name: "Seed"), at: clock.now)
            await service1.localItemsChanged()
            await service1.waitForIdle()

            clock.advance(by: 5)
            let p1 = try mac1.db.savePerson(email: "delay1@gmail.com", PersonChanges(name: "Delay One"), at: clock.now).person
            let p2 = try mac1.db.savePerson(email: "delay2@gmail.com", PersonChanges(name: "Delay Two"), at: clock.now).person

            let triggered = LockedFlag()
            let enteredConfirm = AsyncGate()
            await transport1.setSaveItemHook { outgoing in
                if outgoing.metadata.kind == ItemSyncKind.person && triggered.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await transport1.setCurrentAccountHook {
                        enteredConfirm.open()
                        try await Task.sleep(for: .milliseconds(80))
                    }
                    Task { await service1.accountStatusDidChange() }
                    await enteredConfirm.wait()
                }
            }

            await service1.localItemsChanged()
            await service1.waitForIdle()
            await transport1.setSaveItemHook(nil)
            await transport1.setCurrentAccountHook(nil)

            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty, "(a) Delayed account confirmation during item upload must leave Server B with zero items")

            // Return to A: both p1 and p2 converge onto Mac A2.
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)
            await service1.accountStatusDidChange()
            await service1.waitForIdle()
            await serviceA2.syncNow(trigger: .poll)
            await serviceA2.waitForIdle()
            XCTAssertEqual(try macA2.db.person(p1.id)?.name, "Delay One")
            XCTAssertEqual(try macA2.db.person(p2.id)?.name, "Delay Two")

            await service1.setEnabled(false)
            await serviceA2.setEnabled(false)
        }

        // (b) Delayed confirmation during Item receive: Server B's cards must NEVER enter Mac 1's DB.
        do {
            let mac1 = try makeMac("delay-rx-m1", clock: clock)
            let macB2 = try makeMac("delay-rx-b2", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)
            let serviceB2 = makeService(db: macB2.db, transport: transportB2, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await serviceB2.setEnabled(true, trigger: .startup)
            await serviceB2.waitForIdle()

            let bSecret = try macB2.db.savePerson(email: "b.delay.rx@gmail.com", PersonChanges(name: "BONLY-Delay-Rx"), at: clock.now).person
            await serviceB2.localItemsChanged()
            await serviceB2.waitForIdle()

            let triggered = LockedFlag()
            let enteredConfirm = AsyncGate()
            await transport1.setFetchHook {
                if triggered.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await transport1.setCurrentAccountHook {
                        enteredConfirm.open()
                        try await Task.sleep(for: .milliseconds(80))
                    }
                    Task { await service1.accountStatusDidChange() }
                    await enteredConfirm.wait()
                }
            }

            await service1.syncNow(trigger: .poll)
            await service1.waitForIdle()
            await transport1.setCurrentAccountHook(nil)

            XCTAssertNil(try mac1.db.person(bSecret.id), "(b) Delayed account confirmation during fetch must never apply Account B's items into Mac 1")
            let keyBOnMac1 = await service1.itemNamingKey(forAccountHash: acctB)
            XCTAssertNil(keyBOnMac1)

            await service1.setEnabled(false)
            await serviceB2.setEnabled(false)
        }

        // (c) Delayed confirmation during Naming Key creation: Server B must NEVER receive `item-key`.
        do {
            let mac1 = try makeMac("delay-key-m1", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()

            // Force zoneNotFound on the first `item-key` save so `ensureItemNamingKey` awaits `ensureZones()`.
            // During `ensureZones()`, switch transport to B and fire delayed `accountStatusDidChange()`.
            _ = try mac1.db.savePerson(email: "key.delay@gmail.com", PersonChanges(name: "Key Delay"), at: clock.now)
            await transport1.queueSaveItemErrors([
                CloudSyncTransportError(domain: "ck", code: CKError.zoneNotFound.rawValue, category: .zoneNotFound)
            ])
            let triggered = LockedFlag()
            let enteredConfirm = AsyncGate()
            await transport1.setEnsureZonesHook {
                if triggered.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await transport1.setCurrentAccountHook {
                        enteredConfirm.open()
                        try await Task.sleep(for: .milliseconds(80))
                    }
                    Task { await service1.accountStatusDidChange() }
                    await enteredConfirm.wait()
                }
            }

            await service1.localItemsChanged()
            await service1.waitForIdle()
            await transport1.setEnsureZonesHook(nil)
            await transport1.setCurrentAccountHook(nil)

            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty, "(c) Delayed confirmation during naming-key creation must leave Server B with zero items/keys")
            let keyB = await service1.itemNamingKey(forAccountHash: acctB)
            XCTAssertNil(keyB)

            await service1.setEnabled(false)
        }

        // (d) Delayed confirmation during Key Reset (`encryptedDataReset`): must stop before writing to Server B.
        do {
            let mac1 = try makeMac("delay-reset-m1", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            let seeded = try mac1.db.savePerson(email: "reset.delay@gmail.com", PersonChanges(name: "Reset Delay"), at: clock.now).person
            await service1.localItemsChanged()
            await service1.waitForIdle()

            clock.advance(by: 5)
            try mac1.db.updatePerson(seeded.id, PersonChanges(about: "after-reset"), at: clock.now)
            await transport1.queueSaveItemErrors([
                CloudSyncTransportError(domain: "ck", code: CKError.userDeletedZone.rawValue, category: .encryptedDataReset)
            ])
            let triggered = LockedFlag()
            let enteredConfirm = AsyncGate()
            await transport1.setEnsureZonesHook {
                if triggered.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await transport1.setCurrentAccountHook {
                        enteredConfirm.open()
                        try await Task.sleep(for: .milliseconds(80))
                    }
                    Task { await service1.accountStatusDidChange() }
                    await enteredConfirm.wait()
                }
            }

            await service1.localItemsChanged()
            await service1.waitForIdle()
            await transport1.setEnsureZonesHook(nil)
            await transport1.setCurrentAccountHook(nil)

            let serverBItems = await serverB.itemRecords()
            XCTAssertTrue(serverBItems.isEmpty, "(d) Delayed confirmation during encryptedDataReset must leave Server B with zero items/keys")
            await service1.setEnabled(false)
        }

        // (e) Routine `accountStatusDidChange()` WITHOUT an actual account change + meeting upload protection.
        do {
            let mac1 = try makeMac("delay-noop-m1", clock: clock)
            let serverA = FakeCloudServer()
            let serverB = FakeCloudServer()
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let service1 = makeService(db: mac1.db, transport: transport1, clock: clock)

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()

            // Idle Mac receives routine CKAccountChanged with same acctA: ZERO extra fetchChanges calls!
            let fetchesBeforeIdleNotify = await transport1.fetchCalls.count
            await transport1.setCurrentAccountHook {
                try await Task.sleep(for: .milliseconds(40))
            }
            await service1.accountStatusDidChange()
            await service1.waitForIdle()
            let fetchesAfterIdleNotify = await transport1.fetchCalls.count
            XCTAssertEqual(fetchesAfterIdleNotify, fetchesBeforeIdleNotify,
                           "(e1) Routine CKAccountChanged without an account change must not trigger an unnecessary extra full pass")

            // In-flight item upload interrupted by routine CKAccountChanged (same acctA): completes cleanly without extra fetch!
            let pSame1 = try mac1.db.savePerson(email: "same1@gmail.com", PersonChanges(name: "Same One"), at: clock.now).person
            let pSame2 = try mac1.db.savePerson(email: "same2@gmail.com", PersonChanges(name: "Same Two"), at: clock.now).person
            let triggeredSame = LockedFlag()
            let enteredSameConfirm = AsyncGate()
            await transport1.setSaveItemHook { outgoing in
                if outgoing.metadata.kind == ItemSyncKind.person && triggeredSame.claim() {
                    await transport1.setCurrentAccountHook {
                        enteredSameConfirm.open()
                        try await Task.sleep(for: .milliseconds(60))
                    }
                    Task { await service1.accountStatusDidChange() }
                    await enteredSameConfirm.wait()
                }
            }
            await service1.localItemsChanged()
            await service1.waitForIdle()
            await transport1.setSaveItemHook(nil)
            await transport1.setCurrentAccountHook(nil)

            let fetchesAfterInterruptedUpload = await transport1.fetchCalls.count
            XCTAssertEqual(fetchesAfterInterruptedUpload, fetchesAfterIdleNotify,
                           "(e2) Resuming an interrupted local upload after same-account confirmation must not run an extra fetch pass")
            let rawKeyA = await service1.itemNamingKey(forAccountHash: acctA)
            let keyA = try XCTUnwrap(rawKeyA)
            let uploadedNames = Set(await serverA.itemRecords().map(\.recordName))
            XCTAssertTrue(uploadedNames.contains(CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: pSame1.id.uuidString, key: keyA)))
            XCTAssertTrue(uploadedNames.contains(CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: pSame2.id.uuidString, key: keyA)))

            // Meeting upload protection: 2nd own meeting must NEVER upload to Server B during confirmation delay!
            let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir))
            let serviceM = makeService(
                db: mac1.db,
                transport: transport1,
                clock: clock,
                recordingStore: { store1 },
                expectsRecordingStore: true,
                receivedMeetingEditsEnabled: true,
                itemSyncEnabled: true
            )
            await service1.setEnabled(false)
            await serviceM.setEnabled(true, trigger: .startup)
            await serviceM.waitForIdle()

            let (_, m1ID) = try await recordTwoHalfMeeting(
                in: mac1,
                store: store1,
                title: "Meeting Delay 1",
                accountHash: acctA,
                at: clock.now
            )
            clock.advance(by: 5)
            let (_, m2ID) = try await recordTwoHalfMeeting(
                in: mac1,
                store: store1,
                title: "Meeting Delay 2",
                accountHash: acctA,
                at: clock.now
            )

            let triggeredMeeting = LockedFlag()
            let enteredMeetingConfirm = AsyncGate()
            await transport1.setSaveMeetingHook { _ in
                if triggeredMeeting.claim() {
                    await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
                    await transport1.setCurrentAccountHook {
                        enteredMeetingConfirm.open()
                        try await Task.sleep(for: .milliseconds(80))
                    }
                    Task { await serviceM.accountStatusDidChange() }
                    await enteredMeetingConfirm.wait()
                }
            }
            await serviceM.recordingBecameReady(noteID: m1ID)
            await serviceM.recordingBecameReady(noteID: m2ID)
            await serviceM.waitForIdle()
            await transport1.setSaveMeetingHook(nil)
            await transport1.setCurrentAccountHook(nil)

            let serverBMeetings = await serverB.fetch(since: 0).records.filter { $0.recordType == CloudSyncSchema.meetingRecordType }
            XCTAssertTrue(serverBMeetings.isEmpty, "(e3) Delayed confirmation during meeting upload must leave Server B with zero meetings")

            await serviceM.setEnabled(false)
        }
    }

    func testForeignMeetingBackgroundProcessingAndTranscriptNeverSubstituteHomePeopleNames() async throws {
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("bg-foreign-m1", clock: clock)
        let macB2 = try makeMac("bg-foreign-b2", clock: clock)
        let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir))
        let storeB2 = try await MeetingStore.open(in: EngineDirectory(root: macB2.dir))
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_bg-foreign-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_bg-foreign-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
        let service1 = makeService(
            db: mac1.db,
            transport: transport1,
            clock: clock,
            recordingStore: { store1 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceB2 = makeService(
            db: macB2.db,
            transport: transportB2,
            clock: clock,
            recordingStore: { storeB2 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        // Home Account A has a person card for alice@shared.example with a private Home A name.
        let sharedEmail = "alice.bg@shared.example"
        let aliceA = try mac1.db.savePerson(
            email: sharedEmail,
            PersonChanges(name: "ASECRET-Alice-Home", about: "Home secret"),
            at: clock.now
        ).person
        await service1.localItemsChanged()
        await service1.waitForIdle()

        // Mac B2 records and publishes Meeting B where the same email is named "Alice B".
        let aliceB = try macB2.db.savePerson(email: sharedEmail, PersonChanges(name: "Alice B"), at: clock.now).person
        XCTAssertEqual(aliceA.id, aliceB.id)
        let (recBID, noteBID) = try await recordTwoHalfMeeting(
            in: macB2,
            store: storeB2,
            title: "Foreign BG Meeting",
            accountHash: acctB,
            at: clock.now
        )
        let runB = try await storeB2.analysisRun(for: recBID)
        try await storeB2.assign(.new("Alice B"), to: .group(1), in: runB.key, externalID: aliceB.id.uuidString)
        let reviewB = try await storeB2.review(runB.key)
        let bNames = try await macB2.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let bTranscript = try await RecordingTranscript(review: reviewB, names: bNames, showVoiceNames: true).text()
        try await macB2.db.updateRecording(recBID, status: .ready, seconds: 1, text: bTranscript)
        await serviceB2.recordingBecameReady(noteID: noteBID)
        await serviceB2.waitForIdle()

        // Mac 1 switches to foreign Account B and imports Meeting B.
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()
        XCTAssertEqual(try mac1.db.person(aliceA.id)?.name, "ASECRET-Alice-Home")

        // Start real MeetingRecording background controller with itemSyncEnabled: true!
        let suiteName = "bg-foreign-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = RecordingPreferences(defaults: defaults)
        let recSettings = RecordingSettings(root: mac1.dir, preferences: prefs, models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let controller = MeetingRecording(
            database: mac1.db,
            settings: recSettings,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let queue = ProcessingQueue(store: store1, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let runTask = Task { await controller.run(store: store1, queue: queue) }
        defer { runTask.cancel() }

        // Wait for controller startup & initial publish pass on Meeting B.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && controller.transcriptVersions[recBID] == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(controller.transcriptVersions[recBID], "Background MeetingRecording.publish must run on imported Meeting B")

        // Verify background publish kept "Alice B" and NEVER substituted "ASECRET-Alice-Home" or degraded to "Speaker 1".
        let noteAfterPublish = try XCTUnwrap(try mac1.db.note(noteBID))
        XCTAssertTrue(noteAfterPublish.transcript.contains("Alice B"), "Background publish must render foreign meeting's own speaker name, got: \(noteAfterPublish.transcript)")
        XCTAssertFalse(noteAfterPublish.transcript.contains("ASECRET-Alice-Home"), "Background publish must never substitute home people card name into foreign meeting")
        XCTAssertFalse(noteAfterPublish.transcript.contains("Speaker 1"), "Background publish must not lose speaker name")

        // Verify live UI transcript(for:) also renders "Alice B" and NEVER "ASECRET-Alice-Home".
        let liveTranscript = try await controller.transcript(for: recBID)
        XCTAssertEqual(liveTranscript.lines.first(where: { $0.turn.channel == .remote })?.name, "Alice B",
                       "MeetingRecording.transcript(for:) must render foreign meeting's own speaker name")

        // Rename Home Account A's Alice card so `peopleChanged` fires on MeetingRecording:
        // Meeting B must STILL keep "Alice B" and NEVER substitute the renamed Home A card!
        clock.advance(by: 5)
        try mac1.db.updatePerson(aliceA.id, PersonChanges(name: "ASECRET-Alice-Home-Renamed"), at: clock.now)
        try await Task.sleep(for: .milliseconds(150))

        let noteAfterRename = try XCTUnwrap(try mac1.db.note(noteBID))
        XCTAssertTrue(noteAfterRename.transcript.contains("Alice B"))
        XCTAssertFalse(noteAfterRename.transcript.contains("ASECRET-Alice-Home"))
        let liveAfterRename = try await controller.transcript(for: recBID)
        XCTAssertEqual(liveAfterRename.lines.first(where: { $0.turn.channel == .remote })?.name, "Alice B")

        await service1.setEnabled(false)
        await serviceB2.setEnabled(false)
    }

    func testForeignMeetingExportPreservesAcceptedPeopleAndOwnForeignRecordingSpeakers() async throws {
        let clock = TestClock(baseTime)
        let mac1 = try makeMac("exp-foreign-m1", clock: clock)
        let macB2 = try makeMac("exp-foreign-b2", clock: clock)
        let macB3 = try makeMac("exp-foreign-b3", clock: clock)
        let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir))
        let storeB2 = try await MeetingStore.open(in: EngineDirectory(root: macB2.dir))
        let storeB3 = try await MeetingStore.open(in: EngineDirectory(root: macB3.dir))
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_exp-foreign-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_exp-foreign-b")
        let serverA = FakeCloudServer()
        let serverB = FakeCloudServer()

        let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
        let transportB2 = FakeCloudTransport(server: serverB, clientID: "b2", accountState: .available(accountHash: acctB))
        let transportB3 = FakeCloudTransport(server: serverB, clientID: "b3", accountState: .available(accountHash: acctB))
        let service1 = makeService(
            db: mac1.db,
            transport: transport1,
            clock: clock,
            recordingStore: { store1 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceB2 = makeService(
            db: macB2.db,
            transport: transportB2,
            clock: clock,
            recordingStore: { storeB2 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )
        let serviceB3 = makeService(
            db: macB3.db,
            transport: transportB3,
            clock: clock,
            recordingStore: { storeB3 },
            expectsRecordingStore: true,
            receivedMeetingEditsEnabled: true,
            itemSyncEnabled: true
        )

        await service1.setEnabled(true, trigger: .startup)
        await service1.waitForIdle()
        await serviceB2.setEnabled(true, trigger: .startup)
        await serviceB2.waitForIdle()

        // Home Account A on Mac 1 has a private card for alice@shared.example.
        let sharedEmail = "alice.exp@shared.example"
        _ = try mac1.db.savePerson(
            email: sharedEmail,
            PersonChanges(name: "ASECRET-Alice-Home", about: "Home A secret"),
            at: clock.now
        )
        await service1.localItemsChanged()
        await service1.waitForIdle()

        // Part A: Mac B2 publishes Meeting B with Alice B & Bob B -> Mac 1 imports, renames title, uploads rev 2.
        let aliceB = try macB2.db.savePerson(email: sharedEmail, PersonChanges(name: "Alice B"), at: clock.now).person
        let bobB = try macB2.db.savePerson(email: "bob.exp@beta.example", PersonChanges(name: "Bob B"), at: clock.now).person
        let (recBID, noteBID) = try await recordTwoHalfMeeting(
            in: macB2,
            store: storeB2,
            title: "Received Foreign Meeting",
            accountHash: acctB,
            at: clock.now
        )
        let calMeetingBID = UUID()
        let stampB = AppDatabase.timestamp(clock.now)
        try await macB2.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, 'ext-exp-b', ?, 'cal-b', 'Work B', 'Received Foreign Meeting', ?, ?, '["Alice B","Bob B"]')
                """, arguments: [calMeetingBID.uuidString, stampB, stampB, stampB])
            try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'automatic')",
                           arguments: [noteBID.uuidString, calMeetingBID.uuidString])
            try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 1)",
                           arguments: [calMeetingBID.uuidString, aliceB.id.uuidString])
            try db.execute(sql: "INSERT INTO meetingPeople(meetingID, personID, declined, organizer) VALUES (?, ?, 0, 0)",
                           arguments: [calMeetingBID.uuidString, bobB.id.uuidString])
        }
        let runB = try await storeB2.analysisRun(for: recBID)
        try await storeB2.assign(.new("Bob B"), to: .group(1), in: runB.key, externalID: bobB.id.uuidString)
        let reviewB = try await storeB2.review(runB.key)
        let bNames = try await macB2.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let bTranscript = try await RecordingTranscript(review: reviewB, names: bNames, showVoiceNames: true).text()
        try await macB2.db.updateRecording(recBID, status: .ready, seconds: 1, text: bTranscript)
        await serviceB2.recordingBecameReady(noteID: noteBID)
        await serviceB2.waitForIdle()

        // Switch Mac 1 to Account B, import Meeting B, edit title, upload rev 2!
        await transport1.setAccountState(.available(accountHash: acctB), server: serverB)
        await service1.handleAccountEvent(.switchAccounts(previousAccountHash: acctA, currentAccountHash: acctB))
        await service1.waitForIdle()

        clock.advance(by: 5)
        try mac1.db.rename(noteBID, to: "Received Foreign Meeting Edited")
        _ = try await mac1.db.markSyncMeetingDirty(noteBID, at: clock.now, includeReceived: true)
        await service1.localMeetingsChanged()
        await service1.waitForIdle()

        // Inspect rev 2 on Server B: `app["people"]` MUST preserve BOTH Alice B and Bob B (never empty, never Home A name)!
        let serverBRev2Records = await serverB.fetch(since: 0).records
        let serverBRev2 = try XCTUnwrap(serverBRev2Records.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == noteBID.uuidString
        })
        XCTAssertGreaterThanOrEqual(serverBRev2.metadata?.revision ?? 0, 2)
        let rev2Content = try SyncMeetingContent.decompress(
            try XCTUnwrap(serverBRev2.compressedContent),
            expectedSHA256: try XCTUnwrap(serverBRev2.metadata?.contentSHA256)
        )
        let rev2People = rev2Content.app["people"] ?? []
        let rev2PeopleByEmail = Dictionary(uniqueKeysWithValues: rev2People.compactMap { row -> (String, String)? in
            guard let email = row["email"]?.stringValue, let name = row["name"]?.stringValue else { return nil }
            return (email, name)
        })
        XCTAssertEqual(rev2PeopleByEmail[sharedEmail], "Alice B", "Re-exported foreign meeting must keep accepted Alice B row, never wipe or leak Home A name")
        XCTAssertEqual(rev2PeopleByEmail["bob.exp@beta.example"], "Bob B", "Re-exported foreign meeting must keep accepted Bob B row")

        // Brand-new Mac B3 fetches ONLY rev 2 from Server B and must receive both participants & their names!
        await serviceB3.setEnabled(true, trigger: .startup)
        await serviceB3.waitForIdle()
        XCTAssertEqual(try macB3.db.note(noteBID)?.title, "Received Foreign Meeting Edited")
        XCTAssertEqual(try macB3.db.person(aliceB.id)?.name, "Alice B")
        XCTAssertEqual(try macB3.db.person(bobB.id)?.name, "Bob B")

        // Part B: Own meeting recorded on Mac 1 while signed into Account B must ALSO carry its speaker names!
        clock.advance(by: 10)
        let (ownRecBID, ownNoteBID) = try await recordTwoHalfMeeting(
            in: mac1,
            store: store1,
            title: "Own Recording Under B",
            accountHash: acctB,
            at: clock.now
        )
        let ownCalBID = UUID()
        let danaExternalID = UUID()
        let ownStamp = AppDatabase.timestamp(clock.now)
        try await mac1.db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO meetings(id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees)
                VALUES (?, 'ext-own-b', ?, 'cal-b', 'Work B', 'Own Recording Under B', ?, ?, '["Dana Under B","Evan Under B"]')
                """, arguments: [ownCalBID.uuidString, ownStamp, ownStamp, ownStamp])
            try db.execute(sql: "INSERT INTO noteMeetings(noteID, meetingID, link) VALUES (?, ?, 'automatic')",
                           arguments: [ownNoteBID.uuidString, ownCalBID.uuidString])
        }
        let ownRun = try await store1.analysisRun(for: ownRecBID)
        try await store1.assign(.new("Dana Under B"), to: .group(1), in: ownRun.key, externalID: danaExternalID.uuidString)
        let ownReview = try await store1.review(ownRun.key)
        let ownCtx = try await mac1.db.writer.read { db in
            try AppDatabase.transcriptPeopleContext(for: ownNoteBID, review: ownReview, itemSyncEnabled: true, in: db)
        }
        let ownTranscript = try await RecordingTranscript(review: ownReview, names: ownCtx.names, showVoiceNames: ownCtx.showVoiceNames).text()
        try await mac1.db.updateRecording(ownRecBID, status: .ready, seconds: 1, text: ownTranscript)
        await service1.recordingBecameReady(noteID: ownNoteBID)
        await service1.waitForIdle()

        // Also edit title and upload rev 2 of the own foreign meeting to confirm zero duplicates & preserved speaker rows.
        clock.advance(by: 5)
        try mac1.db.rename(ownNoteBID, to: "Own Recording Under B Rev 2")
        await service1.localMeetingsChanged()
        await service1.waitForIdle()

        let ownServerRecords = await serverB.fetch(since: 0).records
        let ownServerRec = try XCTUnwrap(ownServerRecords.first {
            $0.recordType == CloudSyncSchema.meetingRecordType && $0.recordName == ownNoteBID.uuidString
        })
        let ownContent = try SyncMeetingContent.decompress(
            try XCTUnwrap(ownServerRec.compressedContent),
            expectedSHA256: try XCTUnwrap(ownServerRec.metadata?.contentSHA256)
        )
        let ownPeopleRows = ownContent.app["people"] ?? []
        XCTAssertEqual(ownPeopleRows.count, 1, "Own foreign recording must carry its speaker row without duplicates across revisions")
        XCTAssertEqual(ownPeopleRows.first?["name"]?.stringValue, "Dana Under B")
        let ownContentText = String(decoding: try ownContent.canonicalJSON(), as: UTF8.self)
        XCTAssertFalse(ownContentText.contains("ASECRET-Alice-Home"), "Own foreign recording must never leak home people cards")

        // Mac B2 imports Mac 1's own foreign recording and renders "Dana Under B" (never "Speaker 1")!
        await serviceB2.syncNow(trigger: .poll)
        await serviceB2.waitForIdle()
        XCTAssertEqual(try macB2.db.note(ownNoteBID)?.title, "Own Recording Under B Rev 2")
        XCTAssertTrue((try macB2.db.note(ownNoteBID)?.transcript ?? "").contains("Dana Under B"))
        let b2Run = try await storeB2.analysisRun(for: ownRecBID)
        let b2Review = try await storeB2.review(b2Run.key)
        let b2Names = try await macB2.db.writer.read { try AppDatabase.recordingPeople($0).names }
        let b2Transcript = try await RecordingTranscript(review: b2Review, names: b2Names)
        XCTAssertEqual(b2Transcript.lines.first(where: { $0.turn.channel == .remote })?.name, "Dana Under B",
                       "Peer Mac B2 must render the speaker name from an own foreign recording, not Speaker 1")

        await service1.setEnabled(false)
        await serviceB2.setEnabled(false)
        await serviceB3.setEnabled(false)
    }

    func testAccountStatusChangeErrorRecoveryResumesPollingFetchAndAudioUploadWithBackoff() async throws {
        struct UnknownAccountFailure: Error {}

        final class ScriptedAccountOutcomes: @unchecked Sendable {
            enum Outcome: Sendable {
                case throwError(any Error)
                case returnState(CloudSyncAccountState)
                case passThrough
            }
            private let lock = NSLock()
            private var queue: [Outcome]
            private var count = 0
            init(_ queue: [Outcome]) { self.queue = queue }
            func next() -> Outcome {
                lock.withLock {
                    count += 1
                    if queue.isEmpty { return .passThrough }
                    return queue.removeFirst()
                }
            }
            var invocations: Int { lock.withLock { count } }
        }

        let acctA = CloudSyncAccountIdentity.hash(recordName: "_err-recover-a")
        let serverA = FakeCloudServer()

        // Part A: Single-account Mac with ItemSync OFF (`itemSyncEnabled: false`), idle service:
        // `CKAccountChanged` hits `CKError.internalError`, unknown custom error, `CancellationError`,
        // retryable network error, and `.temporarilyUnavailable` in a row — then recovers on its own
        // and receives a new meeting published by Peer Mac A2 with bounded backoff calls!
        do {
            let mac1 = try makeMac("err-idle-m1", clock: TestClock(baseTime))
            let macA2 = try makeMac("err-idle-a2", clock: TestClock(baseTime))
            let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir))
            let storeA2 = try await MeetingStore.open(in: EngineDirectory(root: macA2.dir))
            let transport1 = FakeCloudTransport(server: serverA, clientID: "m1", accountState: .available(accountHash: acctA))
            let transportA2 = FakeCloudTransport(server: serverA, clientID: "a2", accountState: .available(accountHash: acctA))

            let service1 = CloudSyncService(
                database: mac1.db,
                recordingStore: { store1 },
                expectsRecordingStore: true,
                transportFactory: { transport1 },
                pollInterval: .milliseconds(35),
                editCoalesceSeconds: 0.05,
                retryBaseSeconds: 0.04,
                retryMaxSeconds: 0.12,
                receivedMeetingEditsEnabled: false,
                itemSyncEnabled: false,
                tempDirectory: mac1.dir.appendingPathComponent("sync-tmp", isDirectory: true),
                now: { Date() }
            )
            let serviceA2 = CloudSyncService(
                database: macA2.db,
                recordingStore: { storeA2 },
                expectsRecordingStore: true,
                transportFactory: { transportA2 },
                pollInterval: .seconds(3600),
                editCoalesceSeconds: 0.05,
                retryBaseSeconds: 0.05,
                retryMaxSeconds: 0.2,
                receivedMeetingEditsEnabled: false,
                itemSyncEnabled: false,
                tempDirectory: macA2.dir.appendingPathComponent("sync-tmp", isDirectory: true),
                now: { Date() }
            )

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()
            await serviceA2.setEnabled(true, trigger: .startup)
            await serviceA2.waitForIdle()

            // Test 1: Multiple consecutive errors including CKError.internalError, unknown error,
            // CancellationError, and networkUnavailable.
            let script = ScriptedAccountOutcomes([
                .throwError(CKError(.internalError)),
                .throwError(UnknownAccountFailure()),
                .throwError(CancellationError()),
                .throwError(CloudSyncTransportError(domain: "ck", code: CKError.networkUnavailable.rawValue, category: .networkTransient))
            ])
            await transport1.setCurrentAccountHook {
                switch script.next() {
                case .throwError(let err): throw err
                case .returnState: break
                case .passThrough: break
                }
            }

            let callsBefore = await transport1.currentAccountCalls
            await service1.accountStatusDidChange()

            // Peer Mac A2 publishes a new meeting while Mac 1 is recovering from errors.
            let (_, incomingNote1) = try await recordTwoHalfMeeting(
                in: macA2,
                store: storeA2,
                title: "Recovered Poll Meeting 1",
                accountHash: acctA,
                at: baseTime
            )
            await serviceA2.recordingBecameReady(noteID: incomingNote1)
            await serviceA2.waitForIdle()

            // Do NOT call syncNow or a second accountStatusDidChange: service1 must recover on its own!
            let deadline1 = ContinuousClock.now + .seconds(5)
            while (try mac1.db.note(incomingNote1)) == nil && ContinuousClock.now < deadline1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(try mac1.db.note(incomingNote1)?.title, "Recovered Poll Meeting 1",
                           "Service must automatically recover polling and receive new meetings after internal/unknown/cancel errors")
            let callsAfter1 = await transport1.currentAccountCalls - callsBefore
            XCTAssertGreaterThanOrEqual(callsAfter1, 5, "Must retry through all 4 errors and succeed")
            XCTAssertLessThan(callsAfter1, 30, "Retries must respect backoff pause instead of spinning in a tight loop")

            // Test 2: `.temporarilyUnavailable` and empty account hash `.available("")` also recover cleanly.
            let callsBefore2 = await transport1.currentAccountCalls
            await transport1.setCurrentAccountHook(nil)
            await transport1.setAccountState(.temporarilyUnavailable, server: serverA)
            await service1.accountStatusDidChange()
            try await Task.sleep(for: .milliseconds(30))
            await transport1.setAccountState(.available(accountHash: ""), server: serverA)
            try await Task.sleep(for: .milliseconds(60))
            await transport1.setAccountState(.available(accountHash: acctA), server: serverA)

            let (_, incomingNote2) = try await recordTwoHalfMeeting(
                in: macA2,
                store: storeA2,
                title: "Recovered Poll Meeting 2",
                accountHash: acctA,
                at: baseTime.addingTimeInterval(60)
            )
            await serviceA2.recordingBecameReady(noteID: incomingNote2)
            await serviceA2.waitForIdle()

            let deadline2 = ContinuousClock.now + .seconds(5)
            while (try mac1.db.note(incomingNote2)) == nil && ContinuousClock.now < deadline2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(try mac1.db.note(incomingNote2)?.title, "Recovered Poll Meeting 2",
                           "Service must recover automatically after temporarilyUnavailable and empty account hash")
            let callsAfter2 = await transport1.currentAccountCalls - callsBefore2
            XCTAssertLessThan(callsAfter2, 30, "TemporarilyUnavailable/empty-hash recovery must remain bounded by backoff")

            // Test 3: `setEnabled(false)` stops all polling and confirmation retries completely.
            await transport1.setCurrentAccountHook {
                throw CKError(.internalError)
            }
            await service1.accountStatusDidChange()
            await service1.setEnabled(false)
            await service1.waitForIdle()
            let callsAtDisable = await transport1.currentAccountCalls
            try await Task.sleep(for: .milliseconds(160))
            let callsAfterDisable = await transport1.currentAccountCalls
            XCTAssertEqual(callsAfterDisable, callsAtDisable, "Disabling sync must stop all polling and confirmation retries")

            await serviceA2.setEnabled(false)
        }

        // Part B: Single-account Mac with ItemSync OFF, interrupted MID-AUDIO UPLOAD (`audioPending`):
        // `CKAccountChanged` hits `CKError.internalError` + `CancellationError` + unknown error,
        // then recovers on its own and finishes uploading the `audioPending` meeting's audio tracks!
        do {
            let serverAudio = FakeCloudServer()
            let mac1 = try makeMac("err-audio-m1", clock: TestClock(baseTime))
            let store1 = try await MeetingStore.open(in: EngineDirectory(root: mac1.dir))
            let transport1 = FakeCloudTransport(server: serverAudio, clientID: "m1", accountState: .available(accountHash: acctA))
            let service1 = CloudSyncService(
                database: mac1.db,
                recordingStore: { store1 },
                expectsRecordingStore: true,
                transportFactory: { transport1 },
                pollInterval: .milliseconds(40),
                editCoalesceSeconds: 0.05,
                retryBaseSeconds: 0.04,
                retryMaxSeconds: 0.12,
                receivedMeetingEditsEnabled: false,
                itemSyncEnabled: false,
                tempDirectory: mac1.dir.appendingPathComponent("sync-tmp", isDirectory: true),
                now: { Date() }
            )

            await service1.setEnabled(true, trigger: .startup)
            await service1.waitForIdle()

            let (_, audioNoteID) = try await recordTwoHalfMeeting(
                in: mac1,
                store: store1,
                title: "Interrupted Audio Upload",
                accountHash: acctA,
                at: baseTime
            )

            let audioScript = ScriptedAccountOutcomes([
                .throwError(CKError(.internalError)),
                .throwError(CancellationError()),
                .throwError(UnknownAccountFailure())
            ])
            let interruptedOnce = LockedFlag()
            await transport1.setSaveAudioHook { _ in
                if interruptedOnce.claim() {
                    await transport1.setCurrentAccountHook {
                        switch audioScript.next() {
                        case .throwError(let err): throw err
                        case .returnState, .passThrough: break
                        }
                    }
                    Task { await service1.accountStatusDidChange() }
                    try await Task.sleep(for: .milliseconds(30))
                }
            }

            let callsBeforeAudio = await transport1.currentAccountCalls
            await service1.recordingBecameReady(noteID: audioNoteID)

            // Wait WITHOUT any manual syncNow/localMeetingsChanged: service must resume on its own
            // and finish uploading audio so the meeting leaves `audioPending` and reaches `.synced`!
            let deadlineAudio = ContinuousClock.now + .seconds(6)
            while (try mac1.db.syncMeeting(audioNoteID)?.stage) != .synced && ContinuousClock.now < deadlineAudio {
                try await Task.sleep(for: .milliseconds(25))
            }
            await transport1.setSaveAudioHook(nil)
            await transport1.setCurrentAccountHook(nil)

            XCTAssertEqual(try mac1.db.syncMeeting(audioNoteID)?.stage, .synced,
                           "Interrupted audio upload must recover automatically after confirmation errors instead of staying stuck in audioPending")
            let audioCount = await serverAudio.audioCount()
            XCTAssertGreaterThanOrEqual(audioCount, 2, "Both audio tracks must finish uploading after recovery")
            let callsDuringAudio = await transport1.currentAccountCalls - callsBeforeAudio
            XCTAssertLessThan(callsDuringAudio, 30, "Audio recovery confirmation retries must respect backoff pause")

            await service1.setEnabled(false)
        }
    }

    func testSplitForeignMeetingBackupCleanupUsesSurvivingPartAccountAndNeverLeaksHomeName() async throws {
        let clock = TestClock(baseTime)
        let acctA = CloudSyncAccountIdentity.hash(recordName: "_backup-erase-a")
        let acctB = CloudSyncAccountIdentity.hash(recordName: "_backup-erase-b")

        // Helper to run one split -> backup -> trim(part2) -> delete(part1) cycle and return the rebuilt backup transcript.
        func runBackupCleanupScenario(
            label: String,
            part2AccountMode: String
        ) async throws -> String {
            let mac = try makeMac("backup-erase-\(label)", clock: clock)
            let store = try await MeetingStore.open(in: EngineDirectory(root: mac.dir))
            try await mac.db.writer.write { db in
                _ = try AppDatabase.resolveOrPersistItemSyncHomeAccount(acctA, in: db)
            }

            // Home Account A person card has a private Home A name for the same email UUID.
            let sharedEmail = "alice.backup.\(label)@shared.example"
            let aliceA = try mac.db.savePerson(
                email: sharedEmail,
                PersonChanges(name: "ASECRET-Alice-Home", about: "Home secret"),
                at: clock.now
            ).person

            // Create a 2-second recording with remote speaker `aliceA.id` named "Alice B" in both halves
            // plus a third turn at the end so trimming part 2 leaves a live hidden piece (`needsLivePieces == true`).
            let rec1 = UUID()
            let note1 = RecordingNote.id(rec1)
            let durationUS: Int64 = 2_000_000
            let chunkFrames = 24_000
            let micChunk = (0..<chunkFrames).map { i in Int16((sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 8_000.0).rounded()) }
            let remoteChunk = (0..<chunkFrames).map { i in Int16((sin(2.0 * .pi * 660.0 * Double(i) / 24_000.0) * 7_500.0).rounded()) }
            let writer = try await store.createRecording(id: rec1)
            _ = try await writer.accept(micChunk, channel: .mic, startUS: 0)
            _ = try await writer.accept(remoteChunk, channel: .remote, startUS: 0)
            _ = try await writer.accept(micChunk, channel: .mic, startUS: 1_000_000)
            _ = try await writer.accept(remoteChunk, channel: .remote, startUS: 1_000_000)
            _ = try await writer.close(endUS: durationUS)

            let remoteWords = [
                TimedWord(text: "FirstHalf", span: Span(100_000, 350_000)!),
                TimedWord(text: "KeptSecondHalf", span: Span(900_000, 1_150_000)!),
                TimedWord(text: "TrimmedTail", span: Span(1_550_000, 1_850_000)!)
            ]
            let activities = [
                Activity(group: 1, span: Span(80_000, 400_000)!),
                Activity(group: 1, span: Span(850_000, 1_200_000)!),
                Activity(group: 1, span: Span(1_500_000, 1_900_000)!)
            ]
            let queue = ProcessingQueue(
                store: store,
                transcribe: { track, _ in (track.channel == .remote ? remoteWords : [], 0) },
                diarize: { _, _, _ in activities },
                voiceNamingEnabled: false
            )
            try await queue.process(meeting: rec1)
            let run1 = try await store.analysisRun(for: rec1)
            try await store.assign(.new("Alice B"), to: .group(1), in: run1.key, externalID: aliceA.id.uuidString)
            try await mac.db.attachRecording(rec1, recoveredStart: clock.now)
            try await mac.db.updateRecording(rec1, status: .ready, seconds: 2, text: "Alice B (0:00): FirstHalf\nAlice B (0:00): KeptSecondHalf\nAlice B (0:01): TrimmedTail")

            let initialAccount = part2AccountMode == "home" ? acctA : acctB
            let initialLastAccepted: SyncLastAccepted? = part2AccountMode == "foreign"
                ? SyncLastAccepted(
                    note: .init(plaudID: RecordingNote.source(rec1), title: "", start: AppDatabase.timestamp(clock.now), durationSeconds: 2, transcriptStatus: "ready", transcriptBodySHA256: "", transcriptSHA256: "", callApp: nil),
                    manualTitle: nil,
                    summary: nil,
                    meeting: nil,
                    noteMeeting: nil,
                    meetingPeople: [],
                    continuations: [],
                    peopleNames: [aliceA.id.uuidString: "Alice B"],
                    people: [.init(id: aliceA.id.uuidString, email: sharedEmail, name: "Alice B")],
                    seenRevisions: [:]
                )
                : nil
            try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                noteID: note1,
                accountHash: initialAccount,
                origin: part2AccountMode == "foreign" ? .received : .own,
                revision: 1,
                writer: "peer",
                baseRevision: nil,
                baseWriter: nil,
                contentSHA256: "",
                format: SyncMeetingFormat.current,
                minReader: SyncMeetingFormat.legacy,
                stage: .synced,
                deletedAt: nil,
                lastAccepted: initialLastAccepted,
                sortTime: AppDatabase.timestamp(clock.now),
                updatedAt: AppDatabase.timestamp(clock.now)
            ))

            // Create a standalone migration backup `since.sqlite.before-<UUID>` BEFORE the split.
            try await mac.db.writer.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
            let backupURL = mac.dir.appendingPathComponent("since.sqlite.before-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: mac.dbURL, to: backupURL)

            // Start real MeetingRecording controller with `itemSyncEnabled: true` so `editRecording` and `delete`
            // execute the exact production path (including `finishDeletions` passing `itemSyncEnabled`!).
            let suiteName = "backup-erase-\(label)-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let recSettings = RecordingSettings(
                root: mac.dir,
                preferences: RecordingPreferences(defaults: defaults),
                models: SpeechModels(inspect: { [] }, prepare: { _ in })
            )
            let controller = MeetingRecording(
                database: mac.db,
                settings: recSettings,
                receivedMeetingEditsEnabled: true,
                itemSyncEnabled: true
            )
            let runTask = Task { await controller.run(store: store, queue: queue) }
            defer { runTask.cancel() }
            let readyDeadline = ContinuousClock.now + .seconds(3)
            while controller.scheduler == nil && ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }

            // 1. Split rec1 at 600_000 us -> rec1 (FirstHalf) + rec2 (KeptSecondHalf + TrimmedTail).
            let rec2 = try await controller.editRecording(rec1, .split(at: 600_000), now: clock.now)
            let note2 = RecordingNote.id(rec2)

            // Configure rec2's syncMeetings row according to scenario.
            if part2AccountMode == "foreign" {
                try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: note2,
                    accountHash: acctB,
                    origin: .received,
                    revision: 1,
                    writer: "peer",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: SyncMeetingFormat.current,
                    minReader: SyncMeetingFormat.legacy,
                    stage: .synced,
                    deletedAt: nil,
                    lastAccepted: initialLastAccepted,
                    sortTime: AppDatabase.timestamp(clock.now),
                    updatedAt: AppDatabase.timestamp(clock.now)
                ))
            } else if part2AccountMode == "unknown" {
                try await mac.db.writer.write { db in
                    try db.execute(sql: "DELETE FROM syncMeetings WHERE noteID = ?", arguments: [note2.uuidString])
                }
            } else if part2AccountMode == "home" {
                try await mac.db.saveSyncMeeting(SyncMeetingRecord(
                    noteID: note2,
                    accountHash: acctA,
                    origin: .own,
                    revision: 1,
                    writer: "local",
                    baseRevision: nil,
                    baseWriter: nil,
                    contentSHA256: "",
                    format: SyncMeetingFormat.current,
                    minReader: SyncMeetingFormat.legacy,
                    stage: .synced,
                    deletedAt: nil,
                    lastAccepted: nil,
                    sortTime: AppDatabase.timestamp(clock.now),
                    updatedAt: AppDatabase.timestamp(clock.now)
                ))
            }

            // 2. Trim the end of rec2 (creating a live hidden piece not in `backupURL` so `needsLivePieces == true`!).
            _ = try await controller.editRecording(rec2, .trim(.after, at: 800_000), now: clock.now)

            // 3. Delete Part 1 (rec1) through `MeetingRecording.delete`!
            //    This deletes rec1's `syncMeetings` row (`AppDatabase.swift:791`) and triggers
            //    `finishDeletions` -> `finishRecordingErasures(..., itemSyncEnabled: true)` -> `cleanBackup`.
            try await controller.delete(rec1, at: clock.now)

            // Read the rebuilt transcript inside `since.sqlite.before-<UUID>`.
            let copy = try DatabaseQueue(path: backupURL.path)
            let transcript = try await copy.read { db in
                try String.fetchOne(db, sql: "SELECT transcript FROM notes WHERE plaudID = ?", arguments: [RecordingNote.source(rec1)]) ?? ""
            }
            try copy.close()
            return transcript
        }

        // (A) Foreign Meeting B: surviving part 2 is on acctB -> backup must keep "Alice B", NEVER "ASECRET-Alice-Home"!
        let foreignBackupTranscript = try await runBackupCleanupScenario(label: "foreign", part2AccountMode: "foreign")
        XCTAssertTrue(foreignBackupTranscript.contains("KeptSecondHalf"), "Surviving part 2 speech must stay in backup: \(foreignBackupTranscript)")
        XCTAssertFalse(foreignBackupTranscript.contains("FirstHalf"), "Deleted part 1 speech must be erased from backup")
        XCTAssertTrue(foreignBackupTranscript.contains("Alice B"), "Foreign split backup must keep foreign speaker name Alice B, got: \(foreignBackupTranscript)")
        XCTAssertFalse(foreignBackupTranscript.contains("ASECRET-Alice-Home"), "Foreign split backup must never substitute home people card name")

        // (B) Unknown-account surviving part: no syncMeetings row -> backup must NOT substitute Home A's card name!
        let unknownBackupTranscript = try await runBackupCleanupScenario(label: "unknown", part2AccountMode: "unknown")
        XCTAssertTrue(unknownBackupTranscript.contains("KeptSecondHalf"))
        XCTAssertFalse(unknownBackupTranscript.contains("FirstHalf"))
        XCTAssertTrue(unknownBackupTranscript.contains("Alice B"), "Unknown-account backup must preserve existing speaker name, got: \(unknownBackupTranscript)")
        XCTAssertFalse(unknownBackupTranscript.contains("ASECRET-Alice-Home"), "Unknown-account backup must never substitute home people card name")

        // (C) Confirmed home Meeting A: surviving part 2 is on acctA -> keeps standard home `people` name!
        let homeBackupTranscript = try await runBackupCleanupScenario(label: "home", part2AccountMode: "home")
        XCTAssertTrue(homeBackupTranscript.contains("KeptSecondHalf"))
        XCTAssertFalse(homeBackupTranscript.contains("FirstHalf"))
        XCTAssertTrue(homeBackupTranscript.contains("ASECRET-Alice-Home"), "Confirmed home-account backup keeps standard home people resolution, got: \(homeBackupTranscript)")
    }
}
