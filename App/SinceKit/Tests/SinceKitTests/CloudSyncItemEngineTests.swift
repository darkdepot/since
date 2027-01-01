import CloudKit
import Foundation
import GRDB
import XCTest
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
        itemSyncEnabled: Bool = true,
        supportedItemFormat: Int = SyncItemFormat.current,
        itemTypingPauseSeconds: Double = 10.0,
        quotaRetrySeconds: Double = 3600.0,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        logs: LockedLogs? = nil
    ) -> CloudSyncService {
        CloudSyncService(
            database: db,
            recordingStore: { nil },
            expectsRecordingStore: false,
            transportFactory: { transport },
            pollInterval: .seconds(3600),
            editCoalesceSeconds: 0,
            retryBaseSeconds: 0.02,
            retryMaxSeconds: 0.1,
            quotaRetrySeconds: quotaRetrySeconds,
            supportedItemFormat: supportedItemFormat,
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

        // Create a person on Mac A (using a free email domain so only the person item is created)
        // and simulate a LOST response on its first upload (rev 1):
        // the server commits rev 1, but transportA throws serverResponseLost before returning .saved.
        let maya = try macA.db.savePerson(
            email: "maya.sato@gmail.com",
            PersonChanges(name: "Maya Sato", role: "Staff Designer"),
            at: clock.now
        ).person
        await transportA.loseNextItemSaveResponse(count: 1)

        await serviceA.localItemsChanged()
        await serviceA.waitForIdle()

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

        // Verify server holds exactly two Item records: `item-key` + Maya's single person record.
        let serverItems = await server.itemRecords()
        XCTAssertEqual(serverItems.count, 2, "Server must hold only the naming key and one person record")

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

        // Server 2 must contain NO data items from Account 1 or pre-switch offline edits (at most its own naming key).
        let server2DataItems = await server2.itemRecords().filter { $0.item?.metadata.kind != ItemSyncKind.namingKey }
        XCTAssertTrue(server2DataItems.isEmpty, "Account 1 data and pre-switch edits must never leak into Account 2")

        // Creating a NEW person AFTER switching to Account 2 DOES upload to Account 2 under Account 2's own key.
        clock.advance(by: 5)
        let p2 = try mac.db.savePerson(
            email: "claire.wu@contoso.test",
            PersonChanges(name: "Claire Wu", role: "PM"),
            at: clock.now
        ).person
        await service.localItemsChanged()
        await service.waitForIdle()

        let key1 = await service.itemNamingKey(forAccountHash: acct1)
        let key2 = await service.itemNamingKey(forAccountHash: acct2)
        XCTAssertNotNil(key1)
        XCTAssertNotNil(key2)
        XCTAssertNotEqual(key1, key2, "Each account must maintain its own independent naming key")

        let server2PersonItems = await server2.itemRecords().filter { $0.item?.metadata.kind == ItemSyncKind.person }
        XCTAssertEqual(server2PersonItems.count, 1)
        XCTAssertEqual(
            server2PersonItems.first?.recordName,
            CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: p2.id.uuidString, key: try XCTUnwrap(key2))
        )

        // Switching BACK to Account 1 preserves Account 1's key and uploads the offline draft bound to Account 1.
        await transport.setAccountState(.available(accountHash: acct1), server: server1)
        await service.handleAccountEvent(.switchAccounts(previousAccountHash: acct2, currentAccountHash: acct1))
        await service.waitForIdle()

        let server1RecordNames = Set(await server1.itemRecords().map(\.recordName))
        let expectedOfflineRecordName = CloudSyncSchema.itemRecordName(
            kind: ItemSyncKind.person,
            id: offlineBeforeSwitch.id.uuidString,
            key: try XCTUnwrap(key1)
        )
        XCTAssertTrue(server1RecordNames.contains(expectedOfflineRecordName),
                      "Returning to Account 1 must resume syncing Account 1 items with Account 1's key")
        XCTAssertFalse(
            server1RecordNames.contains(CloudSyncSchema.itemRecordName(kind: ItemSyncKind.person, id: p2.id.uuidString, key: try XCTUnwrap(key1))),
            "Account 2 items must never leak back into Account 1"
        )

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
        let serviceB = makeService(db: macB.db, transport: transportB, clock: clock, logs: logsB)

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

        // Corrupt asset bytes on the server before Mac B's first fetch.
        let originalAsset = try XCTUnwrap(storedOnServer.item?.assetPayload)
        await server.corruptItemAssetBytes(recordName: personRecordName) { data in
            var copy = data
            copy[0] ^= 0xFF
            return copy
        }

        await serviceB.setEnabled(true, trigger: .startup)
        await serviceB.waitForIdle()

        // Checksum mismatch: record must NOT be applied and fetch state must have rolled back!
        XCTAssertNil(try macB.db.person(person.id), "Corrupted CKAsset must never be applied")
        XCTAssertTrue(logsB.all.contains(where: { $0.kind == .itemChecksumMismatch }))
        let rollbacks = await transportB.rollbackCalls
        XCTAssertGreaterThanOrEqual(rollbacks, 1)

        // Restore intact bytes on server and re-fetch: Mac B downloads again and applies cleanly!
        await server.corruptItemAssetBytes(recordName: personRecordName) { _ in originalAsset }
        clock.advance(by: 1.0)
        await serviceB.syncNow(trigger: .manual)
        await serviceB.waitForIdle()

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
}
