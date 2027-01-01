import Foundation
import GRDB
import XCTest
@testable import SinceKit

/// End-to-end two- and three-database sync tests for promises, links, comments,
/// append-only history events, quote sources, and promise statuses, using fictional data only.
final class PromiseItemSyncTests: XCTestCase {

    // MARK: - In-Memory Server Relay Harness

    private final class MemoryItemServer {
        var records: [ItemSyncKey: ItemRecord] = [:]
        var uploadCount = 0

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

        @discardableResult
        func pushItem(from store: ItemSyncStore, kind: String, id: String) throws -> Int {
            guard let outgoing = try store.prepareUpload(kind: kind, id: id) else { return 0 }
            let key = ItemSyncKey(kind: outgoing.kind, id: outgoing.id)
            let currentRev = records[key]?.version?.revision ?? 0
            let nextRev = outgoing.version?.revision ?? 0
            guard nextRev > currentRev else { return 0 }
            records[key] = outgoing
            uploadCount += 1
            try store.confirmUpload(outgoing)
            return 1
        }

        @discardableResult
        func pull(into store: ItemSyncStore, reverseOrder: Bool = false) throws -> Int {
            let keys = reverseOrder ? Array(records.keys.sorted().reversed()) : Array(records.keys.sorted())
            var applied = 0
            for key in keys {
                guard let record = records[key] else { continue }
                let result = try store.applyRemote(record)
                if result.applied { applied += 1 }
            }
            return applied
        }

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

    private func seedMeetingCard(in db: AppDatabase, id: UUID, title: String, at date: Date) throws {
        let stamp = AppDatabase.timestamp(date)
        try db.writer.write { raw in
            try raw.execute(
                sql: "INSERT OR IGNORE INTO meetings(id, title, start, end) VALUES (?, ?, ?, ?)",
                arguments: [id.uuidString, title, stamp, stamp]
            )
        }
    }

    /// Compares event histories across Macs ignoring local AUTOINCREMENT `id`.
    private func normalizedHistory(_ events: [PromiseEvent]) -> [[String]] {
        events.map { e in
            [
                e.eventID,
                e.kind.rawValue,
                e.agent,
                e.field,
                e.oldValue,
                e.newValue,
                e.cardID?.uuidString ?? "",
                e.quote,
                e.quoteAt.map(String.init) ?? "",
                e.quoteSpeaker,
                e.url,
                e.note,
                e.createdAt
            ]
        }
    }

    // MARK: - AC1: Due date change on one DB and status change on another preserve both

    func testAC1DueDateAndStatusConcurrentEditsPreserveBothAndSameFieldUsesLWW() throws {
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

                let seeded = try dbA.createPromise(
                    PromiseDraft(
                        title: "Send draft roadmap",
                        description: "Outline Q1 milestones",
                        status: .todo,
                        direction: .owe,
                        personName: "Maya Sato"
                    ),
                    at: t0
                ).promise
                try server.converge([storeA, storeB])

                XCTAssertEqual(try dbB.promise(seeded.id)?.promise.title, "Send draft roadmap")
                XCTAssertTrue(try storeA.dirtyItemKeys().isEmpty)
                XCTAssertTrue(try storeB.dirtyItemKeys().isEmpty)

                // Offline concurrent edits:
                // Mac A changes dueDate + dueText at t1; Mac B changes status to Done (setting closedAt) at t2.
                _ = try dbA.updatePromise(
                    seeded.id,
                    PromiseChanges(dueDate: "2026-12-05", dueText: "by Saturday"),
                    at: t1
                )
                _ = try dbB.setPromiseStatus(seeded.id, .done, at: t2)

                let first = aUploadsFirst ? storeA : storeB
                let second = aUploadsFirst ? storeB : storeA
                try server.push(from: first, loseResponse: loseFirstResponse)
                try server.pull(into: second)
                try server.converge([storeA, storeB])

                let detailA = try XCTUnwrap(dbA.promise(seeded.id))
                let detailB = try XCTUnwrap(dbB.promise(seeded.id))
                XCTAssertEqual(detailA.promise, detailB.promise, "aFirst=\(aUploadsFirst) lost=\(loseFirstResponse)")
                XCTAssertEqual(detailA.promise.dueDate, "2026-12-05")
                XCTAssertEqual(detailA.promise.dueText, "by Saturday")
                XCTAssertEqual(detailA.promise.status, .done)
                XCTAssertEqual(detailA.promise.closedAt, AppDatabase.timestamp(t2))
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)

                // Per-field timestamps: A edits dueDate at t3 then edits title at t5;
                // B edits dueDate at t4 (t3 < t4 < t5). B's dueDate must win while A's title survives.
                _ = try dbA.updatePromise(seeded.id, PromiseChanges(dueDate: "2026-12-10"), at: t3)
                _ = try dbA.updatePromise(seeded.id, PromiseChanges(title: "Send finalized roadmap"), at: t5)
                _ = try dbB.updatePromise(seeded.id, PromiseChanges(dueDate: "2026-12-15"), at: t4)

                try server.converge([storeA, storeB])

                let mergedA = try XCTUnwrap(dbA.promise(seeded.id)?.promise)
                let mergedB = try XCTUnwrap(dbB.promise(seeded.id)?.promise)
                XCTAssertEqual(mergedA, mergedB)
                XCTAssertEqual(mergedA.dueDate, "2026-12-15")
                XCTAssertEqual(mergedA.title, "Send finalized roadmap")

                // Equal timestamp tie-breaker: larger writer ("mac-b" > "mac-a") wins deterministically.
                let tTie = t5.addingTimeInterval(600)
                _ = try dbA.updatePromise(seeded.id, PromiseChanges(dueText: "from A"), at: tTie)
                _ = try dbB.updatePromise(seeded.id, PromiseChanges(dueText: "from B"), at: tTie)
                try server.converge([storeA, storeB])
                XCTAssertEqual(try dbA.promise(seeded.id)?.promise.dueText, "from B")
                XCTAssertEqual(try dbB.promise(seeded.id)?.promise.dueText, "from B")
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)
            }
        }
    }

    // MARK: - AC2: History contains events from both databases without duplicates and in identical order

    func testAC2HistoryMergesAppendOnlyWithoutDuplicatesInIdenticalOrderAcrossTwoAndThreeDBs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let t4 = calendarDate("2026-11-18T14:04:00Z")
        let t5 = calendarDate("2026-11-18T14:05:00Z")
        let meetingA = UUID()
        let meetingB = UUID()

        for aUploadsFirst in [true, false] {
            for loseFirstResponse in [false, true] {
                let dbA = try makeDB(clock: t0)
                let dbB = try makeDB(clock: t0)
                let dbC = try makeDB(clock: t0)
                for db in [dbA, dbB, dbC] {
                    try seedMeetingCard(in: db, id: meetingA, title: "Planning", at: t0)
                    try seedMeetingCard(in: db, id: meetingB, title: "Follow-up", at: t0)
                }
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
                let server = MemoryItemServer()

                let promise = try dbA.createPromise(
                    PromiseDraft(
                        title: "Share benchmark notes",
                        status: .todo,
                        direction: .owe,
                        personName: "Owen Park",
                        cardID: meetingA
                    ),
                    at: t0
                ).promise
                try server.converge([storeA, storeB, storeC])

                // Offline independent history events across all 3 Macs, including identical timestamps at t4.
                _ = try dbA.updatePromise(promise.id, PromiseChanges(dueDate: "2026-12-01"), at: t1)
                _ = try dbB.setPromiseStatus(promise.id, .inProgress, at: t2)
                _ = try dbC.mentionPromise(promise.id, cardID: meetingB, quote: "Still sending benchmark notes", at: 15, by: .agent("Dot"), at: t3)
                _ = try dbA.updatePromise(promise.id, PromiseChanges(description: "Added latency numbers"), at: t4)
                _ = try dbB.updatePromise(promise.id, PromiseChanges(dueText: "next Tuesday"), at: t4)
                _ = try dbB.setPromiseStatus(
                    promise.id,
                    .done,
                    proof: PromiseProof(url: "https://docs.example/benchmarks"),
                    by: .agent("Dot"),
                    at: t5
                )

                let first = aUploadsFirst ? storeA : storeB
                let second = aUploadsFirst ? storeB : storeA
                try server.push(from: first, loseResponse: loseFirstResponse)
                try server.pull(into: second)
                try server.converge([storeA, storeB, storeC])

                let detailA = try XCTUnwrap(dbA.promise(promise.id))
                let detailB = try XCTUnwrap(dbB.promise(promise.id))
                let detailC = try XCTUnwrap(dbC.promise(promise.id))

                let histA = normalizedHistory(detailA.events)
                let histB = normalizedHistory(detailB.events)
                let histC = normalizedHistory(detailC.events)

                // Expected events: created(1) + dueDate(1) + status in_progress(1) + mention(1)
                //                  + description(1) + dueText(1) + status done(1) + proof(1) + link(1) = 9
                XCTAssertEqual(detailA.events.count, 9, "aFirst=\(aUploadsFirst) lost=\(loseFirstResponse)")
                XCTAssertEqual(Set(detailA.events.map(\.eventID)).count, 9, "every event has a unique non-empty eventID")
                XCTAssertTrue(detailA.events.allSatisfy { UUID(uuidString: $0.eventID) != nil })
                XCTAssertEqual(histA, histB, "Mac A and Mac B must show history in identical order")
                XCTAssertEqual(histB, histC, "Mac B and Mac C must show history in identical order")

                // Closure block (status + proof) and reopen work identically on every Mac.
                XCTAssertEqual(detailA.closure, detailB.closure)
                XCTAssertEqual(detailB.closure, detailC.closure)
                XCTAssertEqual(detailA.closure?.proofURL, "https://docs.example/benchmarks")
                XCTAssertEqual(detailA.closure?.agent, "Dot")

                // Reopen on Mac A must restore `in_progress` (the status before Mac B's closure).
                let reopened = try dbA.reopenPromise(promise.id, at: t5.addingTimeInterval(60))
                XCTAssertEqual(reopened.status, .inProgress)
                try server.converge([storeA, storeB, storeC])
                XCTAssertEqual(try dbB.promise(promise.id)?.promise.status, .inProgress)
                XCTAssertEqual(try dbC.promise(promise.id)?.promise.status, .inProgress)
                XCTAssertEqual(
                    normalizedHistory(try XCTUnwrap(dbA.promise(promise.id)).events),
                    normalizedHistory(try XCTUnwrap(dbB.promise(promise.id)).events)
                )
                XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)
            }
        }
    }

    // MARK: - AC3: Identical link added twice converges into one

    func testAC3DuplicateLinkAddedIndependentlyMergesIntoOneLink() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")

        for aUploadsFirst in [true, false] {
            for loseFirstResponse in [false, true] {
                let dbA = try makeDB(clock: t0)
                let dbB = try makeDB(clock: t0)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                let server = MemoryItemServer()

                let promise = try dbA.createPromise(
                    PromiseDraft(title: "Review design doc", status: .todo, direction: .owe, personName: "Liam Brooks"),
                    at: t0
                ).promise
                try server.converge([storeA, storeB])

                // Both Macs add the same logical URL independently offline (with different case/scheme/trailing slash).
                let linkA = try dbA.addPromiseLink(
                    promise.id,
                    url: "https://linear.example/team/issue/42",
                    title: "Design spec",
                    at: t1
                ).link
                let linkB = try dbB.addPromiseLink(
                    promise.id,
                    url: "LINEAR.EXAMPLE/team/issue/42/",
                    title: "",
                    at: t2
                ).link
                XCTAssertNotEqual(linkA.id, linkB.id)
                XCTAssertEqual(linkA.urlKey, linkB.urlKey)

                let first = aUploadsFirst ? storeA : storeB
                let second = aUploadsFirst ? storeB : storeA
                try server.push(from: first, loseResponse: loseFirstResponse)
                try server.pull(into: second)
                try server.converge([storeA, storeB])

                let detailA = try XCTUnwrap(dbA.promise(promise.id))
                let detailB = try XCTUnwrap(dbB.promise(promise.id))
                XCTAssertEqual(detailA.links.count, 1, "duplicate link must collapse into one")
                XCTAssertEqual(detailA.links, detailB.links)
                XCTAssertEqual(detailA.links.first?.urlKey, "https://linear.example/team/issue/42")
                XCTAssertEqual(detailA.links.first?.title, "Design spec", "empty title must not overwrite filled title")
                XCTAssertEqual(detailA.events.filter { $0.kind == .link }.count, 2)
                XCTAssertEqual(normalizedHistory(detailA.events), normalizedHistory(detailB.events))
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)

                // Removing the deduplicated link propagates cleanly to the peer.
                let mergedLinkID = try XCTUnwrap(detailA.links.first?.id)
                try dbB.removePromiseLink(mergedLinkID, at: t3)
                try server.converge([storeA, storeB])
                XCTAssertTrue(try XCTUnwrap(dbA.promise(promise.id)).links.isEmpty)
                XCTAssertTrue(try XCTUnwrap(dbB.promise(promise.id)).links.isEmpty)
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)
            }
        }
    }

    // MARK: - AC4: Migration from v34 preserves legacy events, backfills eventIDs, and syncs

    func testAC4MigrationFromV34PreservesLegacyEventsBackfillsIDsAndSyncs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promise-sync-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-10T10:00:00Z")
        let t1 = calendarDate("2026-11-10T10:05:00Z")
        let t2 = calendarDate("2026-11-18T14:00:00Z")
        let stamp0 = AppDatabase.timestamp(t0)
        let stamp1 = AppDatabase.timestamp(t1)

        let customStatusID = UUID().uuidString
        let mayaID = AppDatabase.personID(for: "maya@trellis.example")
        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let promiseID = UUID()
        let linkID = UUID()
        let rootCommentID = UUID()
        let replyCommentID = UUID()
        let mentionLocalEventID: Int64

        // Build a genuine v34-sync-items database (before `promiseEvents.eventID` existed).
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v34-sync-items")
            mentionLocalEventID = try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO people(id, email, name, role, createdAt, updatedAt) VALUES (?, 'maya@trellis.example', 'Maya Sato', 'Designer', ?, ?)",
                    arguments: [mayaID.uuidString, stamp0, stamp0]
                )
                try db.execute(
                    sql: "INSERT INTO promiseStatuses(id, name, stage, color, description, position, isDefault) VALUES (?, 'Waiting', 'started', '#5e6ad2', 'Waiting on partner', 1, 0)",
                    arguments: [customStatusID]
                )
                try db.execute(sql: """
                    INSERT INTO promises(
                        id, title, description, status, direction, personID, personName,
                        dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt
                    ) VALUES (?, 'Send contract', 'Updated terms', ?, 'owe', ?, 'Maya Sato',
                              '2026-11-25', 'by Wednesday', ?, 'I will send the contract', 42, 'Nora Lin', NULL, ?, ?)
                    """, arguments: [promiseID.uuidString, customStatusID, mayaID.uuidString, cardID.uuidString, stamp0, stamp1])
                try db.execute(sql: """
                    INSERT INTO promiseLinks(id, promiseID, url, urlKey, title, createdAt)
                    VALUES (?, ?, 'https://docs.example/contract', 'https://docs.example/contract', 'Contract PDF', ?)
                    """, arguments: [linkID.uuidString, promiseID.uuidString, stamp0])
                try db.execute(sql: """
                    INSERT INTO promiseComments(id, promiseID, parentID, author, agentName, body, createdAt, updatedAt)
                    VALUES (?, ?, NULL, 'owner', '', 'Double check clause 3', ?, ?)
                    """, arguments: [rootCommentID.uuidString, promiseID.uuidString, stamp0, stamp0])
                try db.execute(sql: """
                    INSERT INTO promiseComments(id, promiseID, parentID, author, agentName, body, createdAt, updatedAt)
                    VALUES (?, ?, ?, 'agent', 'Dot', 'Clause 3 reviewed', ?, ?)
                    """, arguments: [replyCommentID.uuidString, promiseID.uuidString, rootCommentID.uuidString, stamp1, stamp1])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'created', '', '', '', 'todo', ?, 'I will send the contract', 42, 'Nora Lin', '', '', ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp0])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'status', '', 'status', 'todo', ?, NULL, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, customStatusID, stamp1])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'mention', 'Dot', '', '', '', ?, 'Contract is almost ready', 120, 'Nora Lin', '', '', ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp1])
                let mentionID = db.lastInsertedRowID
                try db.execute(sql: """
                    INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                    VALUES ('promise', ?, ?, 'mic', 42000000, 5, 0, 1)
                    """, arguments: [promiseID.uuidString, recordingID.uuidString])
                try db.execute(sql: """
                    INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                    VALUES ('event', ?, ?, 'mic', 120000000, 4, 0, 0)
                    """, arguments: [String(mentionID), recordingID.uuidString])
                return mentionID
            }
        }

        // Open with AppDatabase -> runs v35-promise-event-ids and v36-promise-event-order migrations.
        let migratedDB = try AppDatabase(url: url, syncClock: { t2 })
        XCTAssertEqual(AppDatabase.latestMigration, "v36-promise-event-order")

        // Verify zero data loss and unique UUID backfill for every legacy event.
        let migratedDetail = try XCTUnwrap(migratedDB.promise(promiseID))
        XCTAssertEqual(migratedDetail.promise.title, "Send contract")
        XCTAssertEqual(migratedDetail.promise.status.id, customStatusID)
        XCTAssertEqual(migratedDetail.promise.status.name, "Waiting")
        XCTAssertEqual(migratedDetail.promise.personID, mayaID)
        XCTAssertEqual(migratedDetail.links.map(\.id), [linkID])
        XCTAssertEqual(migratedDetail.events.count, 3)
        let eventIDs = migratedDetail.events.map(\.eventID)
        XCTAssertEqual(Set(eventIDs).count, 3)
        XCTAssertTrue(eventIDs.allSatisfy { UUID(uuidString: $0) != nil })
        let mentionEvent = try XCTUnwrap(migratedDetail.events.first { $0.id == mentionLocalEventID })
        XCTAssertEqual(mentionEvent.quote, "Contract is almost ready")
        XCTAssertEqual(try migratedDB.promiseComments(promiseID).map(\.id), [rootCommentID, replyCommentID])

        // Edit the migrated promise and converge with a fresh peer database.
        let peerDB = try makeDB(clock: t2)
        let storeMigrated = ItemSyncStore(database: migratedDB, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storePeer = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        _ = try migratedDB.updatePromise(promiseID, PromiseChanges(dueDate: "2026-11-30"), at: t2)
        try server.converge([storeMigrated, storePeer])

        let peerDetail = try XCTUnwrap(peerDB.promise(promiseID))
        XCTAssertEqual(peerDetail.promise.title, "Send contract")
        XCTAssertEqual(peerDetail.promise.dueDate, "2026-11-30")
        XCTAssertEqual(peerDetail.promise.status.id, customStatusID)
        XCTAssertEqual(peerDetail.promise.status.name, "Waiting")
        XCTAssertEqual(peerDetail.promise.personID, mayaID)
        XCTAssertEqual(peerDetail.item.person?.name, "Maya Sato")
        XCTAssertEqual(peerDetail.links, migratedDetail.links)
        XCTAssertEqual(try peerDB.promiseComments(promiseID), try migratedDB.promiseComments(promiseID))
        XCTAssertEqual(
            normalizedHistory(peerDetail.events),
            normalizedHistory(try XCTUnwrap(migratedDB.promise(promiseID)).events)
        )

        // Verify both promise-level and event-level quote sources transferred and mapped to peer's local event ID.
        try peerDB.writer.read { db in
            let pSource = try XCTUnwrap(Row.fetchOne(
                db,
                sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind = 'promise' AND ownerID = ?",
                arguments: [promiseID.uuidString]
            ))
            XCTAssertEqual(pSource["recordingID"] as String?, recordingID.uuidString)
            XCTAssertEqual(pSource["startUS"] as Int64?, 42_000_000)
            XCTAssertEqual(pSource["wordCount"] as Int?, 5)
            XCTAssertEqual(pSource["atWord"] as Bool?, true)

            let peerMentionLocalID = try XCTUnwrap(Int64.fetchOne(
                db,
                sql: "SELECT id FROM promiseEvents WHERE eventID = ?",
                arguments: [mentionEvent.eventID]
            ))
            let eSource = try XCTUnwrap(Row.fetchOne(
                db,
                sql: "SELECT * FROM promiseQuoteSources WHERE ownerKind = 'event' AND ownerID = ?",
                arguments: [String(peerMentionLocalID)]
            ))
            XCTAssertEqual(eSource["recordingID"] as String?, recordingID.uuidString)
            XCTAssertEqual(eSource["startUS"] as Int64?, 120_000_000)
            XCTAssertEqual(eSource["wordCount"] as Int?, 4)
            XCTAssertEqual(eSource["atWord"] as Bool?, false)
        }
        XCTAssertEqual(try server.converge([storeMigrated, storePeer]), 0)
    }

    // MARK: - Comments, Replies, Quote Sources, and Custom Promise Statuses

    func testCommentsRepliesQuoteSourcesAndCustomStatusesConvergeAcrossDeliveryOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")
        let t4 = calendarDate("2026-11-18T14:04:00Z")

        for reversePull in [false, true] {
            let dbA = try makeDB(clock: t0)
            let dbB = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            // Create a custom status on Mac A and a promise using it.
            let waiting = try dbA.addPromiseStatus(stage: .started, name: "Waiting", at: t0)
            let promise = try dbA.createPromise(
                PromiseDraft(title: "Finalize vendor quote", status: waiting, direction: .owed, personName: "Owen Park"),
                at: t0
            ).promise
            let rootComment = try dbA.addPromiseComment(promise.id, body: "Initial note", at: t0)

            // Converge (with reversePull=true, the promise arrives BEFORE its custom status).
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let peerStatus = try XCTUnwrap(dbB.promiseStatuses().first { $0.id == waiting.id })
            XCTAssertEqual(peerStatus.name, "Waiting")
            XCTAssertEqual(peerStatus.stage, .started)
            XCTAssertEqual(try dbB.promise(promise.id)?.promise.status, peerStatus)
            XCTAssertEqual(try dbB.promiseComments(promise.id).map(\.body), ["Initial note"])

            // Concurrent edits on the custom status (different fields: name on A, color + description on B).
            _ = try dbA.updatePromiseStatus(waiting.id, name: "Waiting on vendor", at: t1)
            _ = try dbB.updatePromiseStatus(waiting.id, color: "#4ea7fc", description: "Blocked externally", at: t2)

            // Concurrent comment operations:
            // - A edits rootComment body at t1
            // - B deletes rootComment (edit must beat delete!), and adds a new agent comment + reply
            _ = try dbA.editPromiseComment(rootComment.id, body: "Initial note (updated)", at: t1)
            try dbB.deletePromiseComment(rootComment.id)
            let agentComment = try dbB.addPromiseComment(promise.id, body: "Quote received", by: .agent("Dot"), at: t2)
            let ownerReply = try dbB.addPromiseComment(promise.id, body: "Checking numbers", replyTo: agentComment.id, at: t3)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            // Custom status preserves both edits on both Macs.
            let statusA = try XCTUnwrap(dbA.promiseStatuses().first { $0.id == waiting.id })
            let statusB = try XCTUnwrap(dbB.promiseStatuses().first { $0.id == waiting.id })
            XCTAssertEqual(statusA, statusB)
            XCTAssertEqual(statusA.name, "Waiting on vendor")
            XCTAssertEqual(statusA.hex, "#4ea7fc")
            XCTAssertEqual(statusA.description, "Blocked externally")

            // Comments converge identically: edited rootComment survives delete, agentComment + reply present.
            let commentsA = try dbA.promiseComments(promise.id)
            let commentsB = try dbB.promiseComments(promise.id)
            XCTAssertEqual(commentsA, commentsB)
            XCTAssertEqual(commentsA.count, 3)
            let syncedRoot = try XCTUnwrap(commentsA.first { $0.id == rootComment.id })
            XCTAssertEqual(syncedRoot.body, "Initial note (updated)")
            XCTAssertTrue(syncedRoot.isEdited)
            let syncedReply = try XCTUnwrap(commentsA.first { $0.id == ownerReply.id })
            XCTAssertEqual(syncedReply.parentID, agentComment.id)

            // Soft-deleting custom status on A moves promises to `in_progress` and propagates `deletedAt`.
            try dbA.deletePromiseStatus(waiting.id, movingTo: "in_progress", at: t4)
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertTrue(try XCTUnwrap(dbB.promiseStatuses().first { $0.id == waiting.id }).isDeleted)
            XCTAssertEqual(try dbB.promise(promise.id)?.promise.status.id, "in_progress")
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)

            // Default status switch and stage reorder propagate cleanly without dirtying unrelated statuses.
            let planned = try dbA.addPromiseStatus(stage: .unstarted, name: "Planned", at: t4.addingTimeInterval(60))
            try dbA.movePromiseStatus(planned.id, to: 0, at: t4.addingTimeInterval(120))
            try dbA.setDefaultPromiseStatus(planned.id, at: t4.addingTimeInterval(180))
            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            XCTAssertEqual(try dbB.promiseStatuses().defaultStatus?.id, planned.id)
            XCTAssertEqual(
                try dbB.promiseStatuses().ordered.filter { $0.stage == .unstarted }.map(\.id),
                [planned.id, "todo"]
            )
            XCTAssertEqual(try server.converge([storeA, storeB], reversePullOrder: reversePull), 0)
        }
    }

    // MARK: - Promise with not-yet-arrived person shows personName and resolves later

    func testPromiseWithNotYetArrivedPersonShowsNameAndLinksWhenPersonArrives() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")

        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let owen = try dbA.savePerson(
            email: "owen@studio.example",
            PersonChanges(name: "Owen Park", role: "Engineer"),
            at: t0
        ).person
        let promise = try dbA.createPromise(
            PromiseDraft(
                title: "Publish release checklist",
                status: .todo,
                direction: .owed,
                personID: owen.id
            ),
            at: t0
        ).promise
        XCTAssertEqual(promise.personName, "Owen Park")

        try server.push(from: storeA)

        // Deliver ONLY the promise record to Mac B (simulate person item not arrived yet).
        let promiseKey = ItemSyncKey(kind: ItemSyncKind.promise, id: promise.id.uuidString)
        let promiseRecord = try XCTUnwrap(server.records[promiseKey])
        let applyResult = try storeB.applyRemote(promiseRecord)
        XCTAssertTrue(applyResult.applied)
        XCTAssertFalse(applyResult.needsUpload)

        // Mac B has no `people` row for Owen yet, but the promise keeps personID and shows "Owen Park".
        XCTAssertNil(try dbB.person(owen.id))
        let detailBeforePerson = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(detailBeforePerson.promise.personID, owen.id)
        XCTAssertEqual(detailBeforePerson.promise.personName, "Owen Park")
        XCTAssertNil(detailBeforePerson.item.person)
        let listBeforePerson = try dbB.promises()
        XCTAssertEqual(listBeforePerson.map(\.promise.personName), ["Owen Park"])

        // Mac B can still edit unrelated fields while the person has not arrived yet.
        _ = try dbB.updatePromise(promise.id, PromiseChanges(dueDate: "2026-12-20"), at: t1)

        // Once the person arrives, the promise links to Owen Park automatically and converges cleanly.
        try server.converge([storeA, storeB])
        let detailAfterPerson = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(detailAfterPerson.promise.personID, owen.id)
        XCTAssertEqual(detailAfterPerson.promise.personName, "Owen Park")
        XCTAssertEqual(detailAfterPerson.item.person?.id, owen.id)
        XCTAssertEqual(detailAfterPerson.item.person?.name, "Owen Park")
        XCTAssertEqual(try dbA.promise(promise.id)?.promise.dueDate, "2026-12-20")
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - Kill-Switch (U15), Unknown Fields (U1), and Account Isolation (U13)

    func testKillSwitchUnknownFieldsAndAccountIsolationForPromises() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")

        // 1. Default disabled mode (ItemSync.enabled == false) writes zero triggers and zero syncItems rows.
        XCTAssertFalse(ItemSync.enabled)
        let disabledDB = try makeDB(clock: t0)
        let disabledStore = ItemSyncStore(database: disabledDB, writer: "mac-a", accountHash: "acct-1")
        let status = try disabledDB.addPromiseStatus(stage: .started, name: "Reviewing", at: t0)
        let p = try disabledDB.createPromise(
            PromiseDraft(title: "Disabled check", status: status, direction: .owe, personName: "Nora Lin"),
            at: t0
        ).promise
        _ = try disabledDB.addPromiseLink(p.id, url: "https://example.test/1", title: "One", at: t0)
        _ = try disabledDB.addPromiseComment(p.id, body: "Local comment", at: t0)
        try disabledDB.writer.read { db in
            let triggers = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'syncItems_%'")
            XCTAssertTrue(triggers.isEmpty)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM syncItems"), 0)
        }
        XCTAssertTrue(try disabledStore.dirtyItemKeys().isEmpty)
        XCTAssertTrue(try disabledStore.preparePendingUploads().isEmpty)

        // 2. Unknown fields/children on promise and promiseStatus survive local edits verbatim (U1).
        let dbA = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()

        let futureStatusID = UUID().uuidString
        var futureStatus = ItemRecord(
            kind: ItemSyncKind.promiseStatus,
            id: futureStatusID,
            version: ItemSyncVersion(revision: 1, writer: "mac-future")
        )
        futureStatus.setField("name", value: .string("Blocked"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futureStatus.setField("stage", value: .string("started"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futureStatus.setField("position", value: .int(2), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futureStatus.setField("futureBadge", value: .string("amber"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        XCTAssertTrue(try storeA.applyRemote(futureStatus).applied)

        _ = try dbA.updatePromiseStatus(futureStatusID, color: "#f0bf00", at: t1)
        let uploadedStatus = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.promiseStatus, id: futureStatusID))
        XCTAssertEqual(uploadedStatus.content.fields["color"]?.value, .string("#f0bf00"))
        XCTAssertEqual(uploadedStatus.content.fields["futureBadge"]?.value, .string("amber"))

        let futurePromiseID = UUID()
        var futurePromise = ItemRecord(
            kind: ItemSyncKind.promise,
            id: futurePromiseID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-future")
        )
        futurePromise.setField("title", value: .string("Future promise"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futurePromise.setField("status", value: .string(futureStatusID), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futurePromise.setField("direction", value: .string("owe"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futurePromise.setField("personName", value: .string("Maya Sato"), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futurePromise.setField("createdAt", value: .string(AppDatabase.timestamp(t0)), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        futurePromise.setField("priorityRank", value: .int(1), at: AppDatabase.syncMicroseconds(t0), writer: "mac-future")
        XCTAssertTrue(try storeA.applyRemote(futurePromise).applied)

        _ = try dbA.updatePromise(futurePromiseID, PromiseChanges(dueDate: "2026-12-31"), at: t1)
        let uploadedPromise = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.promise, id: futurePromiseID.uuidString))
        XCTAssertEqual(uploadedPromise.content.fields["dueDate"]?.value, .string("2026-12-31"))
        XCTAssertEqual(uploadedPromise.content.fields["priorityRank"]?.value, .int(1))
        try storeA.confirmUpload(uploadedPromise)

        // 3. Account switch: untouched acct-1 promises do not leak into acct-2 (U13).
        let storeAcct2 = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-2", enabled: true)
        try storeAcct2.activateAccount()
        XCTAssertTrue(try storeAcct2.dirtyItemKeys().isEmpty)
        XCTAssertNil(try storeAcct2.prepareUpload(kind: ItemSyncKind.promise, id: futurePromiseID.uuidString))

        // Editing after switch rebinds cleanly to acct-2 at rev 1.
        _ = try dbA.updatePromise(futurePromiseID, PromiseChanges(dueText: "end of year"), at: t2)
        let uploadAcct2 = try XCTUnwrap(storeAcct2.prepareUpload(kind: ItemSyncKind.promise, id: futurePromiseID.uuidString))
        XCTAssertEqual(uploadAcct2.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
        XCTAssertEqual(uploadAcct2.content.fields["dueText"]?.value, .string("end of year"))
    }

    // MARK: - Review Round 1 Regression Tests

    func testMigrationFromV34SucceedsWithActiveRecordingEditLock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promise-v35-lock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let stamp0 = AppDatabase.timestamp(t0)
        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let promiseID = UUID()
        let lockOpID = UUID()

        // Create a v34 DB with an active recording edit lock on `cardID` (simulating a crash mid-edit)
        // and a promise event referencing that locked card.
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v34-sync-items")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO promises(
                        id, title, description, status, direction, personID, personName,
                        dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt
                    ) VALUES (?, 'Locked card promise', '', 'todo', 'owe', NULL, 'Maya Sato',
                              '', '', ?, '', NULL, '', NULL, ?, ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp0, stamp0])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'created', '', '', '', 'todo', ?, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp0])
                try db.execute(
                    sql: "INSERT INTO recordingEditLocks(cardID, operation, startUS) VALUES (?, ?, 0)",
                    arguments: [cardID.uuidString, lockOpID.uuidString]
                )
            }
        }

        // Opening on v35 must succeed despite the active recording edit lock, backfill `eventID`,
        // and leave `lock_promiseEvents_UPDATE` intact afterwards.
        let migratedDB = try AppDatabase(url: url, syncClock: { t0 })
        let events = try XCTUnwrap(migratedDB.promise(promiseID)?.events)
        XCTAssertEqual(events.count, 1)
        XCTAssertNotNil(UUID(uuidString: events[0].eventID))

        try migratedDB.writer.write { db in
            let hasLock = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'lock_promiseEvents_UPDATE')"
            ) ?? false
            XCTAssertTrue(hasLock, "lock_promiseEvents_UPDATE trigger must be restored after migration")
            XCTAssertThrowsError(
                try db.execute(sql: "UPDATE promiseEvents SET note = 'blocked' WHERE promiseID = ?", arguments: [promiseID.uuidString]),
                "lock_promiseEvents_UPDATE must continue blocking edits while recordingEditLocks holds the card"
            )
        }
    }

    func testEraseCutQuotesScrubsErasedQuoteTextFromSyncItemsSnapshotsAndPendingUpload() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let secretPromiseQuote = "Confidential roadmap figure forty-two"
        let secretMentionQuote = "Private follow-up mention ninety-nine"

        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let pieceID = UUID()

        let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        try seedMeetingCard(in: db, id: cardID, title: "Quarterly Review", at: t0)
        let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
        try store.activateAccount()

        let promise = try db.createPromise(
            PromiseDraft(
                title: "Share summary",
                status: .todo,
                direction: .owe,
                personName: "Owen Park",
                cardID: cardID,
                quote: secretPromiseQuote,
                quoteAt: 10
            ),
            at: t0
        ).promise
        _ = try db.mentionPromise(promise.id, cardID: cardID, quote: secretMentionQuote, at: 20, at: t0)

        let mentionEvent = try XCTUnwrap(db.promise(promise.id)?.events.first { $0.kind == .mention })

        // Attach quote sources for both the promise and mention event.
        try db.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('promise', ?, ?, 'mic', 10000000, 5, 0, 1)
                """, arguments: [promise.id.uuidString, recordingID.uuidString])
            try raw.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('event', ?, ?, 'mic', 20000000, 4, 0, 1)
                """, arguments: [String(mentionEvent.id), recordingID.uuidString])
        }

        // 1. Confirm rev 1 (populates `acceptedSnapshot` and `lastLiveContent` with both quotes),
        //    then edit title and call `prepareUpload` WITHOUT confirming (populates `pendingUpload` with both quotes).
        let rev1 = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        try store.confirmUpload(rev1)
        _ = try db.updatePromise(promise.id, PromiseChanges(title: "Share updated summary"), at: t1)
        let pendingBeforeCut = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        XCTAssertEqual(pendingBeforeCut.content.fields["quote"]?.value, .string(secretPromiseQuote))

        // 2. Cut both quotes into `pieceID` and then permanently erase the piece.
        try db.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO recordingCutQuotes(
                    ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                    quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                ) VALUES ('promise', ?, ?, ?, ?, 'mic', 10000000, ?, 10, 1, '', 'Quarterly Review', 'cut', ?, NULL)
                """, arguments: [promise.id.uuidString, promise.id.uuidString, pieceID.uuidString, recordingID.uuidString, secretPromiseQuote, t2.timeIntervalSince1970])
            try raw.execute(sql: """
                INSERT INTO recordingCutQuotes(
                    ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                    quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                ) VALUES ('event', ?, ?, ?, ?, 'mic', 20000000, ?, 20, 1, '', 'Quarterly Review', 'cut', ?, NULL)
                """, arguments: [String(mentionEvent.id), promise.id.uuidString, pieceID.uuidString, recordingID.uuidString, secretMentionQuote, t2.timeIntervalSince1970])
            try raw.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?", arguments: [promise.id.uuidString])
            try raw.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ?", arguments: [promise.id.uuidString])
            try AppDatabase.eraseCutQuotes(recordingID.uuidString, piece: pieceID.uuidString, at: t2, in: raw)
        }

        // 3. Assert ZERO erased quote text remains in `syncItems` (`acceptedSnapshot`, `lastLiveContent`, `pendingUpload`).
        try db.writer.read { raw in
            let row = try XCTUnwrap(Row.fetchOne(
                raw,
                sql: "SELECT acceptedSnapshot, lastLiveContent, pendingUpload FROM syncItems WHERE kind = ? AND id = ?",
                arguments: [ItemSyncKind.promise, promise.id.uuidString]
            ))
            let combined = [
                row["acceptedSnapshot"] as String? ?? "",
                row["lastLiveContent"] as String? ?? "",
                row["pendingUpload"] as String? ?? ""
            ].joined(separator: "\n")
            XCTAssertFalse(combined.contains(secretPromiseQuote), "erased promise quote must be scrubbed from syncItems")
            XCTAssertFalse(combined.contains(secretMentionQuote), "erased mention quote must be scrubbed from syncItems")
        }

        // 4. Subsequent `prepareUpload` must produce a clean record with empty quotes and deleted cut state.
        let cleanUpload = try XCTUnwrap(store.prepareUpload(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        XCTAssertEqual(cleanUpload.content.fields["quote"]?.value, .string(""))
        let encoded = try AppDatabase.encodeSyncJSON(cleanUpload)
        XCTAssertFalse(encoded.contains(secretPromiseQuote))
        XCTAssertFalse(encoded.contains(secretMentionQuote))
    }

    func testConcurrentParentCommentDeleteAndReplyPromotesReplyWithoutOrphaning() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")

        for aUploadsFirst in [true, false] {
            for loseFirstResponse in [false, true] {
                let dbA = try makeDB(clock: t0)
                let dbB = try makeDB(clock: t0)
                let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
                let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
                let server = MemoryItemServer()

                let promise = try dbA.createPromise(
                    PromiseDraft(title: "Discuss launch plan", status: .todo, direction: .owe, personName: "Liam Brooks"),
                    at: t0
                ).promise
                let parent = try dbA.addPromiseComment(promise.id, body: "Original question", at: t0)
                try server.converge([storeA, storeB])

                // Offline: Mac A deletes the parent comment; Mac B adds a reply to it.
                try dbA.deletePromiseComment(parent.id)
                let reply = try dbB.addPromiseComment(promise.id, body: "Important follow-up answer", replyTo: parent.id, at: t1)

                let first = aUploadsFirst ? storeA : storeB
                let second = aUploadsFirst ? storeB : storeA
                try server.push(from: first, loseResponse: loseFirstResponse)
                try server.pull(into: second)
                try server.converge([storeA, storeB])

                let commentsA = try dbA.promiseComments(promise.id)
                let commentsB = try dbB.promiseComments(promise.id)
                XCTAssertEqual(commentsA, commentsB, "aFirst=\(aUploadsFirst) lost=\(loseFirstResponse)")
                XCTAssertEqual(commentsA.map(\.id), [reply.id])
                XCTAssertNil(commentsA.first?.parentID, "orphaned reply must be promoted to top-level")

                let threadsA = PromiseCommentThread.threads(commentsA)
                let threadsB = PromiseCommentThread.threads(commentsB)
                XCTAssertEqual(threadsA.map(\.comment.body), ["Important follow-up answer"])
                XCTAssertEqual(threadsB.map(\.comment.body), ["Important follow-up answer"])

                // Promoted reply can accept new replies cleanly.
                let nested = try dbA.addPromiseComment(promise.id, body: "Thanks!", replyTo: reply.id, at: t2)
                try server.converge([storeA, storeB])
                XCTAssertEqual(PromiseCommentThread.threads(try dbB.promiseComments(promise.id)).first?.replies.map(\.id), [nested.id])
                XCTAssertEqual(try server.converge([storeA, storeB]), 0)
            }
        }
    }

    func testMigratedPromiseTransfersHistoricalCustomStatusSoReopenMatches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promise-hist-status-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("since.sqlite")

        let t0 = calendarDate("2026-11-10T10:00:00Z")
        let t1 = calendarDate("2026-11-10T11:00:00Z")
        let t2 = calendarDate("2026-11-18T14:00:00Z")
        let t3 = calendarDate("2026-11-18T15:00:00Z")
        let stamp0 = AppDatabase.timestamp(t0)
        let stamp1 = AppDatabase.timestamp(t1)

        let waitingID = UUID().uuidString
        let promiseID = UUID()

        // Pre-migration v34 DB: promise was created in custom `Waiting`, then moved to `Done`.
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v34-sync-items")
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO promiseStatuses(id, name, stage, color, description, position, isDefault) VALUES (?, 'Waiting', 'started', '#5e6ad2', '', 1, 0)",
                    arguments: [waitingID]
                )
                try db.execute(sql: """
                    INSERT INTO promises(
                        id, title, description, status, direction, personID, personName,
                        dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt
                    ) VALUES (?, 'Deliver spec', '', 'done', 'owe', NULL, 'Maya Sato',
                              '', '', NULL, '', NULL, '', ?, ?, ?)
                    """, arguments: [promiseID.uuidString, stamp1, stamp0, stamp1])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'created', '', '', '', ?, NULL, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, waitingID, stamp0])
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'status', '', 'status', ?, 'done', NULL, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, waitingID, stamp1])
            }
        }

        let migratedDB = try AppDatabase(url: url, syncClock: { t2 })
        let peerDB = try makeDB(clock: t2)
        let storeMigrated = ItemSyncStore(database: migratedDB, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storePeer = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        // Edit an unrelated field (`dueDate`) on the migrated DB and sync to peerDB.
        _ = try migratedDB.updatePromise(promiseID, PromiseChanges(dueDate: "2026-12-01"), at: t2)
        try server.converge([storeMigrated, storePeer])

        // Historical custom status `Waiting` must arrive on peerDB, and Reopen must restore `Waiting` (not Todo).
        let peerWaiting = try XCTUnwrap(peerDB.promiseStatuses().first { $0.id == waitingID })
        XCTAssertEqual(peerWaiting.name, "Waiting")
        let reopened = try peerDB.reopenPromise(promiseID, at: t3)
        XCTAssertEqual(reopened.status.id, waitingID)
        XCTAssertEqual(reopened.status.name, "Waiting")
    }

    func testCutQuoteStateSyncsWithoutLeakingTextAndDoesNotBlockPeerRecordingEdit() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let hiddenCutQuote = "Trimmed secret snippet never exported"

        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let pieceID = UUID()

        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        try seedMeetingCard(in: dbA, id: cardID, title: "Design Sync", at: t0)
        try seedMeetingCard(in: dbB, id: cardID, title: "Design Sync", at: t0)

        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let promise = try dbA.createPromise(
            PromiseDraft(title: "Update icons", status: .todo, direction: .owe, personName: "Maya Sato", cardID: cardID),
            at: t0
        ).promise

        // Simulate a cut quote on Mac A (`promises.quote == ""`, `recordingCutQuotes` holds hidden text with `state = 'cut'`).
        let restoreUntil = t1.addingTimeInterval(30 * 86_400)
        try dbA.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('promise', ?, ?, 'mic', NULL, 5, 0, 1)
                """, arguments: [promise.id.uuidString, recordingID.uuidString])
            try raw.execute(sql: """
                INSERT INTO recordingCutQuotes(
                    ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                    quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                ) VALUES ('promise', ?, ?, ?, ?, 'mic', 5000000, ?, 5, 1, 'Nora Lin', 'Design Sync', 'cut', ?, NULL)
                """, arguments: [promise.id.uuidString, promise.id.uuidString, pieceID.uuidString, recordingID.uuidString, hiddenCutQuote, restoreUntil.timeIntervalSince1970])
        }

        try server.converge([storeA, storeB])

        // 1. Wire record and Mac B must carry `.cut` state without leaking hidden cut text.
        let wireRecord = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promise, id: promise.id.uuidString)])
        let wireJSON = try AppDatabase.encodeSyncJSON(wireRecord)
        XCTAssertFalse(wireJSON.contains(hiddenCutQuote), "hidden cut quote text must never be exported")

        let peerDetail = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(peerDetail.promise.quote, "")
        XCTAssertEqual(peerDetail.promise.quoteState.rawState, "cut")
        XCTAssertEqual(peerDetail.promise.quoteState.sourceMeetingTitle, "Design Sync")
        XCTAssertEqual(peerDetail.promise.quoteState.pieceID, pieceID)

        try dbB.writer.read { raw in
            let startUS = try Int64.fetchOne(
                raw,
                sql: "SELECT startUS FROM promiseQuoteSources WHERE ownerKind = 'promise' AND ownerID = ?",
                arguments: [promise.id.uuidString]
            )
            XCTAssertNil(startUS, "cut quote source on peer must not have an active startUS")
            let peerCutText = try String.fetchOne(
                raw,
                sql: "SELECT quote FROM recordingCutQuotes WHERE ownerKind = 'promise' AND ownerID = ?",
                arguments: [promise.id.uuidString]
            )
            XCTAssertEqual(peerCutText, "")
        }

        // 2. Unrelated peer edit (`dueDate`) preserves Mac A's local hidden cut text for future restore.
        _ = try dbB.updatePromise(promise.id, PromiseChanges(dueDate: "2026-12-12"), at: t1)
        try server.converge([storeA, storeB])
        try dbA.writer.read { raw in
            let localCutText = try String.fetchOne(
                raw,
                sql: "SELECT quote FROM recordingCutQuotes WHERE ownerKind = 'promise' AND ownerID = ?",
                arguments: [promise.id.uuidString]
            )
            XCTAssertEqual(localCutText, hiddenCutQuote, "origin Mac keeps local hidden cut text until restore or erasure")
        }

        // 3. Erasing the piece on Mac A propagates `.deleted` state to Mac B with zero echo uploads.
        try dbA.writer.write { raw in
            try AppDatabase.eraseCutQuotes(recordingID.uuidString, piece: pieceID.uuidString, at: t2, in: raw)
        }
        try server.converge([storeA, storeB])
        let deletedPeer = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(deletedPeer.promise.quoteState.rawState, "deleted")
        XCTAssertEqual(deletedPeer.promise.quoteState.sourceMeetingTitle, "Design Sync")
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - Review Round 2 Regression Tests

    func testPullingPeerEditAfterQuoteErasureDoesNotReintroduceErasedQuoteIntoSyncItems() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let secretQuote = "Erased quote must never return to syncItems"

        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let pieceID = UUID()

        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        try seedMeetingCard(in: dbA, id: cardID, title: "Planning Sync", at: t0)
        try seedMeetingCard(in: dbB, id: cardID, title: "Planning Sync", at: t0)

        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let promise = try dbA.createPromise(
            PromiseDraft(
                title: "Send audit notes",
                status: .todo,
                direction: .owe,
                personName: "Owen Park",
                cardID: cardID,
                quote: secretQuote,
                quoteAt: 12
            ),
            at: t0
        ).promise
        try dbA.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('promise', ?, ?, 'mic', 12000000, 7, 0, 1)
                """, arguments: [promise.id.uuidString, recordingID.uuidString])
        }
        try server.converge([storeA, storeB])

        // Offline on Mac A: cut and permanently erase the quote fragment.
        try dbA.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO recordingCutQuotes(
                    ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                    quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                ) VALUES ('promise', ?, ?, ?, ?, 'mic', 12000000, ?, 12, 1, '', 'Planning Sync', 'cut', ?, NULL)
                """, arguments: [promise.id.uuidString, promise.id.uuidString, pieceID.uuidString, recordingID.uuidString, secretQuote, t2.timeIntervalSince1970])
            try raw.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?", arguments: [promise.id.uuidString])
            try raw.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'", arguments: [promise.id.uuidString])
            try AppDatabase.recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promise.id.uuidString, fields: ["quote", "quoteAt", "quoteSpeaker"], at: t1, in: raw)
            try AppDatabase.eraseCutQuotes(recordingID.uuidString, piece: pieceID.uuidString, at: t2, in: raw)
        }

        // Offline on Mac B: edit dueDate and push rev 2 (which still carries `secretQuote`).
        _ = try dbB.updatePromise(promise.id, PromiseChanges(dueDate: "2026-12-18"), at: t1)
        try server.push(from: storeB)

        // Mac A pulls Mac B's rev 2 BEFORE Mac A pushes its erasure.
        let pullApplied = try server.pull(into: storeA)
        XCTAssertGreaterThan(pullApplied, 0)

        // `syncItems` on Mac A must NOT contain `secretQuote` in `acceptedSnapshot`, `lastLiveContent`, or `pendingUpload`.
        try dbA.writer.read { raw in
            let row = try XCTUnwrap(Row.fetchOne(
                raw,
                sql: "SELECT acceptedSnapshot, lastLiveContent, pendingUpload FROM syncItems WHERE kind = ? AND id = ?",
                arguments: [ItemSyncKind.promise, promise.id.uuidString]
            ))
            let combined = [
                row["acceptedSnapshot"] as String? ?? "",
                row["lastLiveContent"] as String? ?? "",
                row["pendingUpload"] as String? ?? ""
            ].joined(separator: "\n")
            XCTAssertFalse(combined.contains(secretQuote), "pulling a peer edit must never reintroduce erased quote text into syncItems")
        }

        // Mac A preserves Mac B's dueDate AND its own erased quote state, then converges cleanly to Mac B.
        let detailA = try XCTUnwrap(dbA.promise(promise.id))
        XCTAssertEqual(detailA.promise.dueDate, "2026-12-18")
        XCTAssertEqual(detailA.promise.quote, "")
        XCTAssertEqual(detailA.promise.quoteState.rawState, "deleted")

        try server.converge([storeA, storeB])
        let detailB = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(detailB.promise.dueDate, "2026-12-18")
        XCTAssertEqual(detailB.promise.quote, "")
        XCTAssertEqual(detailB.promise.quoteState.rawState, "deleted")
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testLostConfirmationBeforeQuoteCutPreservesCutAndSubsequentComment() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let t2 = calendarDate("2026-11-18T14:10:00Z")
        let secretQuote = "Lost-response cut snippet"

        let recordingID = UUID()
        let cardID = RecordingNote.id(recordingID)
        let pieceID = UUID()

        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        try seedMeetingCard(in: dbA, id: cardID, title: "Product Review", at: t0)
        try seedMeetingCard(in: dbB, id: cardID, title: "Product Review", at: t0)

        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        let promise = try dbA.createPromise(
            PromiseDraft(
                title: "Share launch checklist",
                status: .todo,
                direction: .owe,
                personName: "Maya Sato",
                cardID: cardID,
                quote: secretQuote,
                quoteAt: 8
            ),
            at: t0
        ).promise
        try dbA.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                VALUES ('promise', ?, ?, 'mic', 8000000, 4, 0, 1)
                """, arguments: [promise.id.uuidString, recordingID.uuidString])
        }

        // 1. Server accepts Mac A's rev 1 (with visible quote), but confirmation is lost.
        try server.push(from: storeA, loseResponse: true)

        // 2. Mac B receives rev 1, updates dueDate, and pushes rev 2 (incorporating Mac A's rev 1).
        try server.pull(into: storeB)
        _ = try dbB.updatePromise(promise.id, PromiseChanges(dueDate: "2026-12-22"), at: t1)
        try server.push(from: storeB)

        // 3. Offline on Mac A: cut the quote, add a new comment, and prepare an upload BEFORE pulling rev 2.
        let restoreUntil = t2.addingTimeInterval(30 * 86_400)
        try dbA.writer.write { raw in
            try raw.execute(sql: """
                INSERT INTO recordingCutQuotes(
                    ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                    quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                ) VALUES ('promise', ?, ?, ?, ?, 'mic', 8000000, ?, 8, 1, '', 'Product Review', 'cut', ?, NULL)
                """, arguments: [promise.id.uuidString, promise.id.uuidString, pieceID.uuidString, recordingID.uuidString, secretQuote, restoreUntil.timeIntervalSince1970])
            try raw.execute(sql: "UPDATE promiseQuoteSources SET startUS = NULL WHERE ownerKind = 'promise' AND ownerID = ?", arguments: [promise.id.uuidString])
            try raw.execute(sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE id = ?", arguments: [promise.id.uuidString])
            try raw.execute(sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'", arguments: [promise.id.uuidString])
            try AppDatabase.recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promise.id.uuidString, fields: ["quote", "quoteAt", "quoteSpeaker"], at: t2, in: raw)
            let qKey = ItemSyncStore.quoteSourceRowKey(ownerKind: "promise", stableOwnerID: promise.id.uuidString)
            try AppDatabase.recordSyncItemFieldStamps(
                kind: ItemSyncKind.promise,
                id: promise.id.uuidString,
                fields: ["startUS", "cutState", "cutPiece", "cutRecordingID", "cutOriginStartUS", "cutSourceTitle", "cutRestoreUntil"]
                    .map { ItemSyncStore.childStampKey("quoteSources", rowID: qKey, field: $0) },
                at: t2,
                in: raw
            )
            try ItemSyncStore.scrubPendingUploadForCutQuote(
                promiseID: promise.id.uuidString,
                ownerKind: "promise",
                ownerID: promise.id.uuidString,
                in: raw
            )
        }
        let addedComment = try dbA.addPromiseComment(promise.id, body: "Keep after lost ack", at: t2)

        // Preparing an upload before pulling rev 2 must keep `(1, mac-a)` identity and never leak hidden cut text.
        let retryUpload = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.promise, id: promise.id.uuidString))
        XCTAssertEqual(retryUpload.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
        XCTAssertFalse(try AppDatabase.encodeSyncJSON(retryUpload).contains(secretQuote))

        // 4. Mac A pulls rev 2 and converges with Mac B.
        try server.pull(into: storeA)
        try server.converge([storeA, storeB])

        // Both Macs must retain Mac B's dueDate, Mac A's cut state, AND Mac A's new comment.
        let detailA = try XCTUnwrap(dbA.promise(promise.id))
        let detailB = try XCTUnwrap(dbB.promise(promise.id))
        XCTAssertEqual(detailA.promise.dueDate, "2026-12-22")
        XCTAssertEqual(detailB.promise.dueDate, "2026-12-22")
        XCTAssertEqual(detailA.promise.quote, "")
        XCTAssertEqual(detailB.promise.quote, "")
        XCTAssertEqual(detailA.promise.quoteState.rawState, "cut")
        XCTAssertEqual(detailB.promise.quoteState.rawState, "cut")
        XCTAssertEqual(try dbA.promiseComments(promise.id).map(\.id), [addedComment.id])
        XCTAssertEqual(try dbB.promiseComments(promise.id).map(\.id), [addedComment.id])

        // Mac A still retains its local hidden cut text for future restore.
        try dbA.writer.read { raw in
            let localHidden = try String.fetchOne(
                raw,
                sql: "SELECT quote FROM recordingCutQuotes WHERE ownerKind = 'promise' AND ownerID = ?",
                arguments: [promise.id.uuidString]
            )
            XCTAssertEqual(localHidden, secretQuote)
        }
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - Deterministic Legacy Event ID Migration Regression Tests

    func testCopiedV34DatabasesMigrateToIdenticalLegacyEventIDsAndConvergeWithoutDuplicates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promise-sync-v34-copies-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseURL = dir.appendingPathComponent("base.sqlite")
        let urlA = dir.appendingPathComponent("mac-a.sqlite")
        let urlB = dir.appendingPathComponent("mac-b.sqlite")
        let urlC = dir.appendingPathComponent("mac-c.sqlite")

        let t0 = calendarDate("2026-11-01T10:00:00Z")
        let t1 = calendarDate("2026-11-01T10:05:00Z")
        let t2 = calendarDate("2026-11-01T10:10:00Z")
        let t3 = calendarDate("2026-11-01T10:15:00Z")
        let t4 = calendarDate("2026-11-18T14:00:00Z")
        let t5 = calendarDate("2026-11-18T14:05:00Z")
        let t6 = calendarDate("2026-11-18T14:10:00Z")
        let stamp0 = AppDatabase.timestamp(t0)
        let stamp1 = AppDatabase.timestamp(t1)
        let stamp2 = AppDatabase.timestamp(t2)
        let stamp3 = AppDatabase.timestamp(t3)

        let promiseID = UUID()
        let customOpenStatusID = UUID().uuidString
        let cardID = RecordingNote.id(UUID())

        // Build a single v34 database containing 6 legacy events including two identical events
        // (same promiseID, kind, agent, field, oldValue, newValue, createdAt; distinct local id)
        // and a closure event so reopen can be verified after migration and sync.
        do {
            let queue = try DatabaseQueue(path: baseURL.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v34-sync-items")
            try queue.write { db in
                try db.execute(
                    sql: "INSERT INTO promiseStatuses(id, name, stage, color, description, position, isDefault) VALUES (?, 'Waiting', 'started', '#5e6ad2', 'Waiting on review', 1, 0)",
                    arguments: [customOpenStatusID]
                )
                try db.execute(sql: """
                    INSERT INTO promises(
                        id, title, description, status, direction, personID, personName,
                        dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt
                    ) VALUES (?, 'Deliver architecture memo', 'Initial draft', 'done', 'owe', NULL, 'Nora Lin',
                              '2026-11-20', 'by Friday', ?, 'Will send the memo', 30, 'Alex Kim', ?, ?, ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp3, stamp0, stamp3])
                // Event 1: created
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'created', '', '', '', 'todo', ?, 'Will send the memo', 30, 'Alex Kim', '', '', ?)
                    """, arguments: [promiseID.uuidString, cardID.uuidString, stamp0])
                // Event 2: status todo -> Waiting
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'status', '', 'status', 'todo', ?, NULL, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, customOpenStatusID, stamp1])
                // Events 3 & 4: two identical legacy events on the same promise (must remain 2 distinct events via local id)
                for _ in 0..<2 {
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'mention', 'Dot', '', '', '', ?, 'Mentioned in standup', 60, 'Nora Lin', '', '', ?)
                        """, arguments: [promiseID.uuidString, cardID.uuidString, stamp2])
                }
                // Event 5: proof
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'proof', '', '', '', '', NULL, '', NULL, '', 'https://docs.example/memo', '', ?)
                    """, arguments: [promiseID.uuidString, stamp3])
                // Event 6: status Waiting -> done
                try db.execute(sql: """
                    INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                    VALUES (?, 'status', '', 'status', ?, 'done', NULL, '', NULL, '', '', '', ?)
                    """, arguments: [promiseID.uuidString, customOpenStatusID, stamp3])
            }
        }

        // Copy the exact v34 SQLite file to three Macs and migrate each independently to v35.
        for dst in [urlA, urlB, urlC] {
            try FileManager.default.copyItem(at: baseURL, to: dst)
        }
        let dbA = try AppDatabase(url: urlA, syncClock: { t4 })
        let dbB = try AppDatabase(url: urlB, syncClock: { t4 })
        let dbC = try AppDatabase(url: urlC, syncClock: { t4 })

        let eventsA0 = try XCTUnwrap(dbA.promise(promiseID)).events
        let eventsB0 = try XCTUnwrap(dbB.promise(promiseID)).events
        let eventsC0 = try XCTUnwrap(dbC.promise(promiseID)).events

        XCTAssertEqual(eventsA0.count, 6)
        XCTAssertEqual(Set(eventsA0.map(\.eventID)).count, 6, "two identical legacy events must keep two distinct eventIDs via local id")
        XCTAssertTrue(eventsA0.allSatisfy { UUID(uuidString: $0.eventID) != nil })
        XCTAssertEqual(eventsA0.map(\.eventID), eventsB0.map(\.eventID), "copied v34 databases must derive identical legacy eventIDs")
        XCTAssertEqual(eventsA0.map(\.eventID), eventsC0.map(\.eventID), "three copied v34 databases must derive identical legacy eventIDs")

        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        let storeC = ItemSyncStore(database: dbC, writer: "mac-c", accountHash: "acct-1", enabled: true)
        let server = MemoryItemServer()

        // 1. Edit on ONE copy (Mac A) and sync two copies (A <-> B): 6 legacy + 1 new = 7 events, no duplicates.
        _ = try dbA.updatePromise(promiseID, PromiseChanges(dueDate: "2026-12-01"), at: t4)
        try server.converge([storeA, storeB])

        let eventsA1 = try XCTUnwrap(dbA.promise(promiseID)).events
        let eventsB1 = try XCTUnwrap(dbB.promise(promiseID)).events
        XCTAssertEqual(eventsA1.count, 7)
        XCTAssertEqual(eventsA1.map(\.eventID), eventsB1.map(\.eventID))
        XCTAssertEqual(Set(eventsA1.map(\.eventID)).count, 7)
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)

        // 2. Concurrent edits on BOTH copies (A & B) plus third copy C (including reopen on B):
        //    reopen must restore customOpenStatusID ('Waiting') and converge across all 3 Macs without duplicates.
        _ = try dbA.updatePromise(promiseID, PromiseChanges(title: "Deliver final architecture memo"), at: t5)
        let reopenedB = try dbB.reopenPromise(promiseID, at: t5)
        XCTAssertEqual(reopenedB.status.id, customOpenStatusID)
        _ = try dbC.updatePromise(promiseID, PromiseChanges(description: "Added rollout section"), at: t6)

        try server.converge([storeA, storeB, storeC])

        let detailA = try XCTUnwrap(dbA.promise(promiseID))
        let detailB = try XCTUnwrap(dbB.promise(promiseID))
        let detailC = try XCTUnwrap(dbC.promise(promiseID))

        // 6 legacy + 1 dueDate (A) + 1 title (A) + 1 reopen status (B) + 1 description (C) = 10 events.
        XCTAssertEqual(detailA.events.count, 10)
        XCTAssertEqual(detailA.events.map(\.eventID), detailB.events.map(\.eventID))
        XCTAssertEqual(detailA.events.map(\.eventID), detailC.events.map(\.eventID))
        XCTAssertEqual(Set(detailA.events.map(\.eventID)).count, 10)
        XCTAssertEqual(detailA.promise.title, "Deliver final architecture memo")
        XCTAssertEqual(detailB.promise.title, "Deliver final architecture memo")
        XCTAssertEqual(detailC.promise.title, "Deliver final architecture memo")
        XCTAssertEqual(detailA.promise.description, "Added rollout section")
        XCTAssertEqual(detailB.promise.description, "Added rollout section")
        XCTAssertEqual(detailC.promise.description, "Added rollout section")
        XCTAssertEqual(detailA.promise.status.id, customOpenStatusID)
        XCTAssertEqual(detailB.promise.status.id, customOpenStatusID)
        XCTAssertEqual(detailC.promise.status.id, customOpenStatusID)

        // New post-v35 events still get random UUIDs (different from legacy deterministic UUIDs) and converge cleanly.
        let postMigrationIDs = Set(detailA.events.map(\.eventID)).subtracting(eventsA0.map(\.eventID))
        XCTAssertEqual(postMigrationIDs.count, 4)
        XCTAssertTrue(postMigrationIDs.allSatisfy { UUID(uuidString: $0) != nil })
        XCTAssertEqual(try server.converge([storeA, storeB, storeC]), 0)
    }

    func testCopiedV34DatabasesDivergingBeforeMigrationKeepDistinctNewEventsAndNeverResurrectErasedQuote() throws {
        for pushOrder in ["A-first", "B-first"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("promise-sync-v34-diverge-\(pushOrder)-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let baseURL = dir.appendingPathComponent("base.sqlite")
            let urlA = dir.appendingPathComponent("mac-a.sqlite")
            let urlB = dir.appendingPathComponent("mac-b.sqlite")

            let t0 = calendarDate("2026-11-01T09:00:00Z")
            let t1 = calendarDate("2026-11-01T09:05:00Z")
            let t2 = calendarDate("2026-11-01T09:10:00Z")
            let t3 = calendarDate("2026-11-02T10:00:00Z")
            let t4 = calendarDate("2026-11-02T10:05:00Z")
            let t5 = calendarDate("2026-11-18T15:00:00Z")
            let stamp0 = AppDatabase.timestamp(t0)
            let stamp1 = AppDatabase.timestamp(t1)
            let stamp2 = AppDatabase.timestamp(t2)
            let stamp3 = AppDatabase.timestamp(t3)
            let stamp4 = AppDatabase.timestamp(t4)

            let promiseID = UUID()
            let recordingID = UUID()
            let card1 = RecordingNote.id(recordingID)
            let card2 = RecordingNote.id(UUID())
            let card3 = RecordingNote.id(UUID())
            let pieceID = UUID()
            let erasedMentionQuote = "Pre-migration erased mention quote"
            let mentionLocalID: Int64

            // Build common v34 base with 3 legacy events: created (id 1), mention (id 2), status (id 3).
            do {
                let queue = try DatabaseQueue(path: baseURL.path)
                try AppDatabase.migrator.migrate(queue, upTo: "v34-sync-items")
                mentionLocalID = try queue.write { db in
                    try db.execute(sql: """
                        INSERT INTO promises(
                            id, title, description, status, direction, personID, personName,
                            dueDate, dueText, cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt
                        ) VALUES (?, 'Review vendor addendum', '', 'todo', 'owe', NULL, 'Sam Patel',
                                  '', '', ?, 'Initial promise quote', 10, 'Sam Patel', NULL, ?, ?)
                        """, arguments: [promiseID.uuidString, card1.uuidString, stamp0, stamp2])
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'created', '', '', '', 'todo', ?, 'Initial promise quote', 10, 'Sam Patel', '', 'base-note', ?)
                        """, arguments: [promiseID.uuidString, card1.uuidString, stamp0])
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'mention', 'Dot', '', '', '', ?, ?, 42, 'Sam Patel', 'https://base.example/ref', 'mention-base', ?)
                        """, arguments: [promiseID.uuidString, card1.uuidString, erasedMentionQuote, stamp1])
                    let mID = db.lastInsertedRowID
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'status', '', 'status', 'todo', 'in_progress', NULL, '', NULL, '', '', '', ?)
                        """, arguments: [promiseID.uuidString, stamp2])
                    try db.execute(sql: """
                        INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord)
                        VALUES ('event', ?, ?, 'mic', 42000000, 4, 0, 1)
                        """, arguments: [String(mID), recordingID.uuidString])
                    return mID
                }
            }

            try FileManager.default.copyItem(at: baseURL, to: urlA)
            try FileManager.default.copyItem(at: baseURL, to: urlB)

            // Diverge Copy A while still on v34:
            // - Erase the mention event's quote permanently
            // - Mutate created event's cardID & note
            // - Append a new v34 event (takes next AUTOINCREMENT local id = 4)
            let localNewEventIDA: Int64
            do {
                let queueA = try DatabaseQueue(path: urlA.path)
                localNewEventIDA = try queueA.write { db in
                    try db.execute(sql: """
                        UPDATE promiseEvents SET cardID = ?, note = 'copy-a-note' WHERE promiseID = ? AND kind = 'created'
                        """, arguments: [card2.uuidString, promiseID.uuidString])
                    try db.execute(sql: """
                        UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '', url = 'https://a.example/ref' WHERE id = ?
                        """, arguments: [mentionLocalID])
                    try db.execute(sql: """
                        INSERT INTO recordingCutQuotes(
                            ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                            quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                        ) VALUES ('event', ?, ?, ?, ?, '', 42000000, '', NULL, 1, '', 'Vendor Sync', 'deleted', NULL, ?)
                        """, arguments: [String(mentionLocalID), promiseID.uuidString, pieceID.uuidString, recordingID.uuidString, stamp3])
                    try db.execute(sql: """
                        UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0
                        WHERE ownerKind = 'event' AND ownerID = ?
                        """, arguments: [String(mentionLocalID)])
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'field', '', 'dueDate', '', '2026-12-10', NULL, '', NULL, '', '', '', ?)
                        """, arguments: [promiseID.uuidString, stamp3])
                    let newID = db.lastInsertedRowID
                    try db.execute(sql: "UPDATE promises SET dueDate = '2026-12-10', updatedAt = ? WHERE id = ?", arguments: [stamp3, promiseID.uuidString])
                    return newID
                }
            }

            // Diverge Copy B while still on v34:
            // - Keep mention event's quote intact, shift quoteAt & url
            // - Mutate created event's cardID & note differently
            // - Append a DIFFERENT new v34 event occupying the EXACT SAME local id = 4!
            let localNewEventIDB: Int64
            do {
                let queueB = try DatabaseQueue(path: urlB.path)
                localNewEventIDB = try queueB.write { db in
                    try db.execute(sql: """
                        UPDATE promiseEvents SET cardID = ?, note = 'copy-b-note' WHERE promiseID = ? AND kind = 'created'
                        """, arguments: [card3.uuidString, promiseID.uuidString])
                    try db.execute(sql: """
                        UPDATE promiseEvents SET quoteAt = 55, url = 'https://b.example/ref' WHERE id = ?
                        """, arguments: [mentionLocalID])
                    try db.execute(sql: """
                        INSERT INTO promiseEvents(promiseID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
                        VALUES (?, 'field', '', 'dueText', '', 'by next Monday', NULL, '', NULL, '', '', '', ?)
                        """, arguments: [promiseID.uuidString, stamp4])
                    let newID = db.lastInsertedRowID
                    try db.execute(sql: "UPDATE promises SET dueText = 'by next Monday', updatedAt = ? WHERE id = ?", arguments: [stamp4, promiseID.uuidString])
                    return newID
                }
            }
            XCTAssertEqual(localNewEventIDA, localNewEventIDB, "both v34 copies must have assigned the same local autoincrement id to their divergent new events")

            // Migrate both copies independently to v35.
            let dbA = try AppDatabase(url: urlA, syncClock: { t5 })
            let dbB = try AppDatabase(url: urlB, syncClock: { t5 })

            let migratedA = try XCTUnwrap(dbA.promise(promiseID)).events
            let migratedB = try XCTUnwrap(dbB.promise(promiseID)).events
            XCTAssertEqual(migratedA.count, 4)
            XCTAssertEqual(migratedB.count, 4)

            // The 3 shared pre-copy events must share identical eventIDs despite diverged mutable fields.
            let sharedA = migratedA.filter { $0.id != localNewEventIDA }.map(\.eventID)
            let sharedB = migratedB.filter { $0.id != localNewEventIDB }.map(\.eventID)
            XCTAssertEqual(sharedA, sharedB, "mutable field divergence before migration must not change legacy eventIDs (\(pushOrder))")

            // The 2 new v34 events that reused the same local id must have distinct eventIDs.
            let newEventA = try XCTUnwrap(migratedA.first { $0.id == localNewEventIDA })
            let newEventB = try XCTUnwrap(migratedB.first { $0.id == localNewEventIDB })
            XCTAssertNotEqual(newEventA.eventID, newEventB.eventID, "divergent v34 events sharing a local id must get distinct eventIDs (\(pushOrder))")

            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            let server = MemoryItemServer()

            // Push pre-migration promise from the first Mac (first-sync bootstrap without requiring
            // post-migration edits), pull into the peer, then converge in both orders.
            if pushOrder == "A-first" {
                try server.pushItem(from: storeA, kind: ItemSyncKind.promise, id: promiseID.uuidString)
                try server.pull(into: storeB)
                try server.converge([storeA, storeB])
            } else {
                try server.pushItem(from: storeB, kind: ItemSyncKind.promise, id: promiseID.uuidString)
                try server.pull(into: storeA)
                try server.converge([storeA, storeB])
            }

            let finalA = try XCTUnwrap(dbA.promise(promiseID))
            let finalB = try XCTUnwrap(dbB.promise(promiseID))

            // 3 shared legacy events + 2 distinct pre-migration new events = 5 events in identical order.
            XCTAssertEqual(finalA.events.count, 5, "(\(pushOrder))")
            XCTAssertEqual(finalB.events.count, 5, "(\(pushOrder))")
            XCTAssertEqual(finalA.events.map(\.eventID), finalB.events.map(\.eventID), "(\(pushOrder))")
            XCTAssertTrue(finalA.events.contains { $0.eventID == newEventA.eventID }, "(\(pushOrder))")
            XCTAssertTrue(finalA.events.contains { $0.eventID == newEventB.eventID }, "(\(pushOrder))")

            // Diverged mutable fields on common events must converge to identical values on both Macs.
            let createdA = try XCTUnwrap(finalA.events.first { $0.kind == .created })
            let createdB = try XCTUnwrap(finalB.events.first { $0.kind == .created })
            XCTAssertEqual(createdA.cardID, createdB.cardID, "(\(pushOrder))")
            XCTAssertEqual(createdA.note, createdB.note, "(\(pushOrder))")

            let mentionA = try XCTUnwrap(finalA.events.first { $0.kind == .mention })
            let mentionB = try XCTUnwrap(finalB.events.first { $0.kind == .mention })
            XCTAssertEqual(mentionA.url, mentionB.url, "(\(pushOrder))")
            // Permanently erased quote on the mention event must NEVER be resurrected on either Mac!
            XCTAssertEqual(mentionA.quote, "", "(\(pushOrder))")
            XCTAssertEqual(mentionB.quote, "", "(\(pushOrder))")
            XCTAssertNil(mentionA.quoteAt, "(\(pushOrder))")
            XCTAssertNil(mentionB.quoteAt, "(\(pushOrder))")
            XCTAssertEqual(mentionA.quoteSpeaker, "", "(\(pushOrder))")
            XCTAssertEqual(mentionB.quoteSpeaker, "", "(\(pushOrder))")
            XCTAssertEqual(mentionA.quoteState.rawState, "deleted", "(\(pushOrder))")
            XCTAssertEqual(mentionB.quoteState.rawState, "deleted", "(\(pushOrder))")

            // Neither Mac's `syncItems` snapshots may retain the permanently erased quote text.
            for (label, db) in [("A", dbA), ("B", dbB)] {
                try db.writer.read { raw in
                    let row = try XCTUnwrap(Row.fetchOne(
                        raw,
                        sql: "SELECT acceptedSnapshot, lastLiveContent, pendingUpload FROM syncItems WHERE kind = ? AND id = ?",
                        arguments: [ItemSyncKind.promise, promiseID.uuidString]
                    ))
                    let combined = [
                        row["acceptedSnapshot"] as String? ?? "",
                        row["lastLiveContent"] as String? ?? "",
                        row["pendingUpload"] as String? ?? ""
                    ].joined(separator: "\n")
                    XCTAssertFalse(combined.contains(erasedMentionQuote), "erased quote leaked into syncItems on \(label) (\(pushOrder))")
                }
            }

            XCTAssertEqual(try server.converge([storeA, storeB]), 0, "(\(pushOrder))")
        }
    }

    // MARK: - AC8: Same-timestamp promise events preserve recording order (sync OFF and across Macs)

    func testAC8SameTimestampPromiseEventsPreserveRecordingOrderLocallyAndAcrossMacs() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")

        // 1. With item sync DISABLED (default), repeat 20 times so random UUID ordering could never pass by luck.
        XCTAssertFalse(ItemSync.enabled)
        for iteration in 0..<20 {
            let db = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: false)
            let created = try db.createPromise(
                PromiseDraft(title: "Initial \(iteration)", status: .todo, direction: .owe, personName: "Owen Park"),
                at: t0
            ).promise
            _ = try db.addPromiseLink(created.id, url: "https://docs.example/spec", title: "Spec", at: t0)
            _ = try db.updatePromise(created.id, PromiseChanges(dueDate: "2026-12-01"), at: t0)
            _ = try db.updatePromise(created.id, PromiseChanges(title: "Step 1"), at: t0)
            _ = try db.setPromiseStatus(created.id, .inProgress, at: t0)
            _ = try db.setPromiseStatus(created.id, .done, at: t0)
            _ = try db.reopenPromise(created.id, at: t0)
            _ = try db.setPromiseStatus(created.id, .canceled, reason: "Superseded", at: t0)
            _ = try db.updatePromise(created.id, PromiseChanges(title: "Final"), at: t0)

            let detail = try XCTUnwrap(db.promise(created.id))
            let signature = detail.events.map { "\($0.kind.rawValue):\($0.field):\($0.newValue):\($0.note)" }
            XCTAssertEqual(signature, [
                "created::todo:",
                "link::https://docs.example/spec:Spec",
                "field:dueDate:2026-12-01:",
                "field:title:Step 1:",
                "status:status:in_progress:",
                "status:status:done:",
                "status:status:in_progress:reopen",
                "status:status:canceled:Superseded",
                "field:title:Final:"
            ], "iteration=\(iteration): same-timestamp events must stay in exact recording order with sync disabled")
        }

        // 2. With item sync ENABLED across two Macs (forward and reversed delivery order):
        //    recording order is preserved identically on both Macs, including concurrent same-timestamp events.
        for reversePull in [false, true] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let created = try dbA.createPromise(
                PromiseDraft(title: "Ship report", status: .todo, direction: .owe, personName: "Maya Sato"),
                at: t0
            ).promise
            try server.converge([storeA, storeB])

            // Mac A writes 4 same-timestamp events in deliberate non-canonical kind order.
            _ = try dbA.addPromiseLink(created.id, url: "https://docs.example/a", title: "A", at: t0)
            _ = try dbA.setPromiseStatus(created.id, .inProgress, at: t0)
            _ = try dbA.setPromiseStatus(created.id, .done, at: t0)
            _ = try dbA.updatePromise(created.id, PromiseChanges(dueText: "Friday"), at: t0)

            // Mac B concurrently writes 2 same-timestamp events on the same promise.
            _ = try dbB.updatePromise(created.id, PromiseChanges(description: "First B"), at: t0)
            _ = try dbB.addPromiseLink(created.id, url: "https://docs.example/b", title: "B", at: t0)

            try server.converge([storeA, storeB], reversePullOrder: reversePull)

            let eventsA = try XCTUnwrap(dbA.promise(created.id)).events
            let eventsB = try XCTUnwrap(dbB.promise(created.id)).events
            XCTAssertEqual(eventsA.map(\.eventID), eventsB.map(\.eventID), "reverse=\(reversePull): Macs must match")

            // Mac A's relative order must be strictly preserved on both Macs.
            let aSigs = eventsB.compactMap { ev -> String? in
                if ev.kind == .link && ev.newValue == "https://docs.example/a" { return "a-link" }
                if ev.kind == .status && ev.newValue == "in_progress" { return "a-inprog" }
                if ev.kind == .status && ev.newValue == "done" { return "a-done" }
                if ev.kind == .field && ev.field == "dueText" { return "a-dueText" }
                return nil
            }
            XCTAssertEqual(aSigs, ["a-link", "a-inprog", "a-done", "a-dueText"], "reverse=\(reversePull)")

            // Mac B's relative order must be strictly preserved on both Macs.
            let bSigs = eventsA.compactMap { ev -> String? in
                if ev.kind == .field && ev.field == "description" { return "b-desc" }
                if ev.kind == .link && ev.newValue == "https://docs.example/b" { return "b-link" }
                return nil
            }
            XCTAssertEqual(bSigs, ["b-desc", "b-link"], "reverse=\(reversePull)")
        }
    }

    // MARK: - AC9: Concurrent promise status edits always leave exactly one live open default

    func testAC9ConcurrentPromiseStatusEditsAlwaysLeaveExactlyOneLiveOpenDefault() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")

        // 1. Concurrent switch to DIFFERENT default statuses (both t2 > t1 and equal t1 == t1, both upload orders).
        for (timeB, aFirst) in [(t2, true), (t2, false), (t1, true), (t1, false)] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let p = try dbA.createPromise(PromiseDraft(title: "Keep safe", status: .todo, direction: .owe, personName: "Owen"), at: t0).promise
            try server.converge([storeA, storeB])

            try dbA.setDefaultPromiseStatus(PromiseStatus.backlog.id, at: t1)
            try dbB.setDefaultPromiseStatus(PromiseStatus.inProgress.id, at: timeB)

            if aFirst {
                try server.push(from: storeA)
                try server.pull(into: storeB)
            } else {
                try server.push(from: storeB)
                try server.pull(into: storeA)
            }
            try server.converge([storeA, storeB])

            let defaultsA = try dbA.promiseStatuses().filter { $0.isDefault && !$0.isDeleted }
            let defaultsB = try dbB.promiseStatuses().filter { $0.isDefault && !$0.isDeleted }
            XCTAssertEqual(defaultsA.count, 1, "timeB=\(timeB) aFirst=\(aFirst): must have exactly 1 default on A")
            XCTAssertEqual(defaultsB.count, 1, "timeB=\(timeB) aFirst=\(aFirst): must have exactly 1 default on B")
            XCTAssertEqual(defaultsA.first?.id, PromiseStatus.inProgress.id)
            XCTAssertEqual(defaultsB.first?.id, PromiseStatus.inProgress.id)
            XCTAssertEqual(try dbA.promiseStatuses(), try dbB.promiseStatuses())
            XCTAssertEqual(try dbA.promise(p.id)?.promise.title, "Keep safe")
            XCTAssertEqual(try dbB.promise(p.id)?.promise.title, "Keep safe")
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 2. Delete vs make-default conflict on a custom status (both delete-earlier and delete-later, both orders).
        for (deleteAt, defaultAt, aFirst) in [(t1, t2, true), (t1, t2, false), (t2, t1, true), (t2, t1, false)] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let custom = try dbA.addPromiseStatus(stage: .unstarted, name: "Queued", at: t0)
            let promise = try dbA.createPromise(
                PromiseDraft(title: "Survive status delete", status: custom, direction: .owe, personName: "Liam"),
                at: t0
            ).promise
            try server.converge([storeA, storeB])

            // Mac A deletes `custom` (moving its promise to `todo`); Mac B makes `custom` the default.
            try dbA.deletePromiseStatus(custom.id, movingTo: PromiseStatus.todo.id, at: deleteAt)
            try dbB.setDefaultPromiseStatus(custom.id, at: defaultAt)

            if aFirst {
                try server.push(from: storeA)
                try server.pull(into: storeB)
            } else {
                try server.push(from: storeB)
                try server.pull(into: storeA)
            }
            try server.converge([storeA, storeB])

            let allA = try dbA.promiseStatuses()
            let allB = try dbB.promiseStatuses()
            let defaultsA = allA.filter { $0.isDefault && !$0.isDeleted }
            let defaultsB = allB.filter { $0.isDefault && !$0.isDeleted }
            XCTAssertEqual(defaultsA.count, 1, "delete=\(deleteAt) default=\(defaultAt) aFirst=\(aFirst)")
            XCTAssertEqual(defaultsB.count, 1, "delete=\(deleteAt) default=\(defaultAt) aFirst=\(aFirst)")
            XCTAssertEqual(defaultsA.first?.id, defaultsB.first?.id)
            XCTAssertEqual(defaultsA.first?.id, PromiseStatus.todo.id)
            XCTAssertTrue(allA.first { $0.id == custom.id }?.isDeleted == true)
            XCTAssertFalse(allA.first { $0.id == custom.id }?.isDefault == true)
            XCTAssertEqual(allA, allB)

            // Promise stays intact and readable on both Macs.
            XCTAssertEqual(try dbA.promise(promise.id)?.promise.title, "Survive status delete")
            XCTAssertEqual(try dbB.promise(promise.id)?.promise.title, "Survive status delete")
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }

        // 3. Out-of-order delivery (`todo` with isDefault=false arrives BEFORE new default `in_progress`,
        //    followed by a rename of `todo` on the peer): settles cleanly to `in_progress` without echo.
        do {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()

            try dbA.setDefaultPromiseStatus(PromiseStatus.inProgress.id, at: t1)
            let uploads = try storeA.preparePendingUploads()
            for u in uploads { try storeA.confirmUpload(u) }
            let todoRec = try XCTUnwrap(uploads.first { $0.id == PromiseStatus.todo.id })
            let inProgRec = try XCTUnwrap(uploads.first { $0.id == PromiseStatus.inProgress.id })

            // Deliver `todo` (isDefault=false) first: fallback keeps 1 default while in_progress is in transit.
            _ = try storeB.applyRemote(todoRec)
            XCTAssertEqual(try dbB.promiseStatuses().filter { $0.isDefault && !$0.isDeleted }.count, 1)

            // Rename `todo` on A and deliver rev 2 BEFORE `in_progress` arrives: must not re-promote `todo`!
            _ = try dbA.updatePromiseStatus(PromiseStatus.todo.id, name: "Next Up", at: t3)
            let todoRev2 = try XCTUnwrap(storeA.prepareUpload(kind: ItemSyncKind.promiseStatus, id: PromiseStatus.todo.id))
            try storeA.confirmUpload(todoRev2)
            let renameApply = try storeB.applyRemote(todoRev2)
            XCTAssertFalse(renameApply.needsUpload)

            // Now deliver `in_progress` (isDefault=true): `in_progress` becomes the sole default.
            _ = try storeB.applyRemote(inProgRec)
            let defaultsB = try dbB.promiseStatuses().filter { $0.isDefault && !$0.isDeleted }
            XCTAssertEqual(defaultsB.map(\.id), [PromiseStatus.inProgress.id])
            XCTAssertTrue(try storeB.preparePendingUploads().isEmpty)
        }
    }

    // MARK: - AC10: Comment with unknown author kind survives local promise edits unchanged

    func testAC10UnknownCommentAuthorSurvivesPromiseEditsUnchanged() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let promiseID = UUID()
        let knownCommentID = UUID()
        let futureCommentID = UUID()
        let futureCommentRow = ItemChildRow(
            id: futureCommentID.uuidString,
            fields: [
                "author": ItemField(value: .string("system"), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                "body": ItemField(value: .string("Automated audit trail"), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                "createdAt": ItemField(value: .string(AppDatabase.timestamp(t0)), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                "updatedAt": ItemField(value: .string(AppDatabase.timestamp(t0)), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                "futureTag": ItemField(value: .string("v9"), stamp: .edited(updatedAt: 500, writer: "mac-future"))
            ],
            texts: ["futureExtra": "keep-verbatim"]
        )

        var remotePromise = ItemRecord(
            kind: ItemSyncKind.promise,
            id: promiseID.uuidString,
            version: ItemSyncVersion(revision: 1, writer: "mac-future")
        )
        remotePromise.setField("title", value: .string("Review contract"), at: 500, writer: "mac-future")
        remotePromise.setField("status", value: .string("todo"), at: 500, writer: "mac-future")
        remotePromise.setField("direction", value: .string("owe"), at: 500, writer: "mac-future")
        remotePromise.setField("personName", value: .string("Maya Sato"), at: 500, writer: "mac-future")
        remotePromise.upsertChild(
            "comments",
            strategy: .byID,
            row: ItemChildRow(
                id: knownCommentID.uuidString,
                fields: [
                    "author": ItemField(value: .string("owner"), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                    "body": ItemField(value: .string("Owner note"), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                    "createdAt": ItemField(value: .string(AppDatabase.timestamp(t0)), stamp: .edited(updatedAt: 500, writer: "mac-future")),
                    "updatedAt": ItemField(value: .string(AppDatabase.timestamp(t0)), stamp: .edited(updatedAt: 500, writer: "mac-future"))
                ]
            )
        )
        remotePromise.upsertChild("comments", strategy: .byID, row: futureCommentRow)
        server.records[ItemSyncKey(kind: ItemSyncKind.promise, id: promiseID.uuidString)] = remotePromise

        // First and duplicate delivery on Mac A: no echo upload, known comment stored locally, future comment skipped locally.
        let apply1 = try storeA.applyRemote(remotePromise)
        XCTAssertTrue(apply1.applied)
        XCTAssertFalse(apply1.needsUpload)
        let apply2 = try storeA.applyRemote(remotePromise)
        XCTAssertFalse(apply2.needsUpload)
        XCTAssertEqual(try dbA.promiseComments(promiseID).map(\.id), [knownCommentID])

        // Edit the promise locally on Mac A (change title, delete the known comment, add a new owner comment).
        _ = try dbA.updatePromise(promiseID, PromiseChanges(title: "Review final contract"), at: t1)
        try dbA.deletePromiseComment(knownCommentID)
        let added = try dbA.addPromiseComment(promiseID, body: "Follow-up from older app", at: t1)

        try server.converge([storeA, storeB])

        // The server record (and Mac B's accepted baseline) MUST still hold the unknown-author comment verbatim!
        let finalOnServer = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promise, id: promiseID.uuidString)])
        let serverComments = try XCTUnwrap(finalOnServer.content.children["comments"]?.rows)
        XCTAssertEqual(serverComments[futureCommentID.uuidString], futureCommentRow)
        XCTAssertNil(serverComments[knownCommentID.uuidString], "deleted known comment should still be removed")
        XCTAssertEqual(serverComments[added.id.uuidString]?.fields["body"]?.value, .string("Follow-up from older app"))
        XCTAssertEqual(try dbB.promise(promiseID)?.promise.title, "Review final contract")
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    // MARK: - AC11: Erased quote wins on merge & promise is visible before its custom status arrives

    func testAC11ErasedQuoteAlwaysWinsOnMergeEvenAgainstLaterPeerEdit() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:05:00Z")
        let secretQuote = "Confidential quote phrase that must never return"

        for aUploadsFirst in [true, false] {
            let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            let recID = UUID()
            let cardID = RecordingNote.id(recID)
            for db in [dbA, dbB] {
                try db.writer.write { raw in
                    try raw.execute(
                        sql: "INSERT INTO notes(id, plaudID, title, start, durationSeconds, transcriptStatus, transcript) VALUES (?, ?, 'Call', ?, 300, 'ready', ?)",
                        arguments: [cardID.uuidString, RecordingNote.source(recID), AppDatabase.timestamp(t0), "[00:00:10] Owen: \(secretQuote)"]
                    )
                }
            }

            let created = try dbA.createPromise(
                PromiseDraft(
                    title: "Send audit",
                    status: .todo,
                    direction: .owe,
                    personName: "Owen Park",
                    cardID: cardID,
                    quote: secretQuote,
                    quoteAt: 10
                ),
                at: t0
            ).promise
            try dbA.writer.write { raw in
                try raw.execute(
                    sql: "INSERT INTO promiseQuoteSources(ownerKind, ownerID, recordingID, channel, startUS, wordCount, ambiguous, atWord) VALUES ('promise', ?, ?, 'mic', 10000000, 8, 0, 1)",
                    arguments: [created.id.uuidString, recID.uuidString]
                )
            }
            try server.converge([storeA, storeB])

            // Mac A cuts and permanently erases the quote at EARLIER time t1.
            try dbA.writer.write { raw in
                try raw.execute(
                    sql: """
                        INSERT INTO recordingCutQuotes(
                            ownerKind, ownerID, promiseID, piece, recordingID, channel, originStartUS,
                            quote, quoteAt, atWord, quoteSpeaker, sourceTitle, state, restoreUntil, deletedAt
                        ) VALUES ('promise', ?, ?, 'piece-1', ?, 'mic', 10000000, '', NULL, 1, '', 'Call', 'deleted', NULL, ?)
                        """,
                    arguments: [created.id.uuidString, created.id.uuidString, recID.uuidString, AppDatabase.timestamp(t1)]
                )
                try raw.execute(
                    sql: "UPDATE promises SET quote = '', quoteAt = NULL, quoteSpeaker = '', updatedAt = ? WHERE id = ?",
                    arguments: [AppDatabase.timestamp(t1), created.id.uuidString]
                )
                try raw.execute(
                    sql: "UPDATE promiseEvents SET quote = '', quoteAt = NULL, quoteSpeaker = '' WHERE promiseID = ? AND kind = 'created'",
                    arguments: [created.id.uuidString]
                )
                try raw.execute(
                    sql: "UPDATE promiseQuoteSources SET recordingID = NULL, channel = '', startUS = NULL, wordCount = 0, ambiguous = 0 WHERE ownerKind = 'promise' AND ownerID = ?",
                    arguments: [created.id.uuidString]
                )
                let qKey = ItemSyncStore.quoteSourceRowKey(ownerKind: "promise", stableOwnerID: created.id.uuidString)
                try AppDatabase.recordSyncItemFieldStamps(
                    kind: ItemSyncKind.promise,
                    id: created.id.uuidString,
                    fields: [
                        "quote", "quoteAt", "quoteSpeaker",
                        ItemSyncStore.childStampKey("quoteSources", rowID: qKey, field: "cutState"),
                        ItemSyncStore.childStampKey("quoteSources", rowID: qKey, field: "cutDeletedAt")
                    ],
                    at: t1,
                    in: raw
                )
                try ItemSyncStore.scrubErasedPromiseQuotes(
                    affectedPromises: [created.id.uuidString],
                    scrubPromiseQuoteFor: [created.id.uuidString],
                    scrubEventsByPromise: [:],
                    in: raw
                )
            }

            // Mac B concurrently edits the promise AND re-stamps the live quote at a LATER time t2 > t1!
            _ = try dbB.updatePromise(created.id, PromiseChanges(title: "Send final audit"), at: t2)
            try dbB.writer.write { raw in
                let qKey = ItemSyncStore.quoteSourceRowKey(ownerKind: "promise", stableOwnerID: created.id.uuidString)
                try AppDatabase.recordSyncItemFieldStamps(
                    kind: ItemSyncKind.promise,
                    id: created.id.uuidString,
                    fields: [
                        "quote", "quoteAt", "quoteSpeaker",
                        ItemSyncStore.childStampKey("quoteSources", rowID: qKey, field: "cutState"),
                        ItemSyncStore.childStampKey("quoteSources", rowID: qKey, field: "startUS")
                    ],
                    at: t2,
                    in: raw
                )
            }

            if aUploadsFirst {
                try server.push(from: storeA)
                try server.pull(into: storeB)
            } else {
                try server.push(from: storeB)
                try server.pull(into: storeA)
            }
            try server.converge([storeA, storeB])

            for (label, db) in [("A", dbA), ("B", dbB)] {
                let detail = try XCTUnwrap(db.promise(created.id))
                XCTAssertEqual(detail.promise.title, "Send final audit", "\(label) aFirst=\(aUploadsFirst)")
                XCTAssertEqual(detail.promise.quoteState.rawState, "deleted", "\(label) aFirst=\(aUploadsFirst): erased quote must win")
                XCTAssertEqual(detail.promise.quote, "", "\(label) aFirst=\(aUploadsFirst)")
                XCTAssertNil(detail.promise.quoteAt, "\(label) aFirst=\(aUploadsFirst)")
                XCTAssertEqual(detail.promise.quoteSpeaker, "", "\(label) aFirst=\(aUploadsFirst)")
                XCTAssertTrue(detail.events.allSatisfy { !$0.quote.contains(secretQuote) }, "\(label) aFirst=\(aUploadsFirst)")
                try db.writer.read { raw in
                    let row = try XCTUnwrap(Row.fetchOne(
                        raw,
                        sql: "SELECT acceptedSnapshot, lastLiveContent, pendingUpload FROM syncItems WHERE kind = ? AND id = ?",
                        arguments: [ItemSyncKind.promise, created.id.uuidString]
                    ))
                    let combined = [
                        row["acceptedSnapshot"] as String? ?? "",
                        row["lastLiveContent"] as String? ?? "",
                        row["pendingUpload"] as String? ?? ""
                    ].joined(separator: "\n")
                    XCTAssertFalse(combined.contains(secretQuote), "\(label) aFirst=\(aUploadsFirst): syncItems leaked erased quote")
                }
            }
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testAC11PromiseIsVisibleBeforeItsCustomStatusArrives() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let dbA = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let dbB = try AppDatabase(url: nil, syncClock: { t0 }, itemSyncEnabled: true)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()

        let openStatus = try dbA.addPromiseStatus(stage: .started, name: "Waiting on Vendor", at: t0)
        let closedStatus = try dbA.addPromiseStatus(stage: .completed, name: "Shipped", at: t0)

        let openPromise = try dbA.createPromise(
            PromiseDraft(title: "Follow up on contract", status: openStatus, direction: .owed, personName: "Liam Brooks"),
            at: t0
        ).promise
        let closedPromise = try dbA.createPromise(
            PromiseDraft(title: "Publish guide", status: closedStatus, direction: .owe, personName: "Maya Sato"),
            at: t0
        ).promise

        let uploads = try storeA.preparePendingUploads()
        for u in uploads { try storeA.confirmUpload(u) }
        let promiseRecords = uploads.filter { $0.kind == ItemSyncKind.promise }
        let statusRecords = uploads.filter { $0.kind == ItemSyncKind.promiseStatus }
        XCTAssertEqual(promiseRecords.count, 2)
        XCTAssertEqual(statusRecords.count, 2)

        // Deliver ONLY the promises to Mac B — custom statuses have NOT arrived yet!
        for record in promiseRecords {
            _ = try storeB.applyRemote(record)
        }

        // Both promises must be immediately visible in detail and list queries on Mac B.
        let openBefore = try XCTUnwrap(dbB.promise(openPromise.id), "open promise must be visible before its custom status arrives")
        XCTAssertEqual(openBefore.promise.title, "Follow up on contract")
        XCTAssertEqual(openBefore.promise.status.id, openStatus.id)
        XCTAssertFalse(openBefore.promise.status.isClosed)

        let closedBefore = try XCTUnwrap(dbB.promise(closedPromise.id), "closed promise must be visible before its custom status arrives")
        XCTAssertEqual(closedBefore.promise.title, "Publish guide")
        XCTAssertEqual(closedBefore.promise.status.id, closedStatus.id)
        XCTAssertTrue(closedBefore.promise.status.isClosed)

        let allVisible = try dbB.promises()
        XCTAssertEqual(Set(allVisible.map(\.id)), [openPromise.id, closedPromise.id])
        XCTAssertTrue(try dbB.promises(.tab(.all)).contains { $0.id == openPromise.id })
        XCTAssertTrue(try dbB.promises(.tab(.done, closedSince: nil)).contains { $0.id == closedPromise.id })

        // Deliver the custom statuses now: real names and stages take effect cleanly.
        for record in statusRecords {
            _ = try storeB.applyRemote(record)
        }
        let openAfter = try XCTUnwrap(dbB.promise(openPromise.id))
        XCTAssertEqual(openAfter.promise.status.name, "Waiting on Vendor")
        XCTAssertEqual(openAfter.promise.status.stage, .started)
        let closedAfter = try XCTUnwrap(dbB.promise(closedPromise.id))
        XCTAssertEqual(closedAfter.promise.status.name, "Shipped")
        XCTAssertEqual(closedAfter.promise.status.stage, .completed)
        XCTAssertTrue(try storeB.preparePendingUploads().isEmpty)
    }

    func testV35DatabaseWithReverseUUIDClosureProofPreservesClosureAfterV36Migration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v35-closure-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("v35.sqlite")

        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:05:00Z")
        let promiseID = UUID()
        let stamp0 = AppDatabase.timestamp(t0)
        let stamp1 = AppDatabase.timestamp(t1)

        // Build an already-v35 database where an agent closed a promise with a proof at the same
        // `createdAt`, and the random UUID of `proof` sorts lexicographically BEFORE `status`.
        do {
            let queue = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(queue, upTo: "v35-promise-event-ids")
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO promises(id, title, description, status, direction, personName, closedAt, createdAt, updatedAt)
                        VALUES (?, 'Close with proof', '', 'done', 'owe', 'Maya Sato', ?, ?, ?)
                        """,
                    arguments: [promiseID.uuidString, stamp1, stamp0, stamp1]
                )
                try db.execute(
                    sql: """
                        INSERT INTO promiseEvents(promiseID, eventID, kind, agent, field, oldValue, newValue, createdAt)
                        VALUES (?, '11111111-1111-4111-8111-111111111111', 'created', 'Dot', '', '', '', ?)
                        """,
                    arguments: [promiseID.uuidString, stamp0]
                )
                // status written FIRST (lower local id) with lexicographically LARGER random UUID:
                try db.execute(
                    sql: """
                        INSERT INTO promiseEvents(promiseID, eventID, kind, agent, field, oldValue, newValue, note, createdAt)
                        VALUES (?, 'ffffffff-ffff-4fff-8fff-ffffffffffff', 'status', 'Dot', 'status', 'todo', 'done', 'Confirmed on call', ?)
                        """,
                    arguments: [promiseID.uuidString, stamp1]
                )
                // proof written SECOND (higher local id) with lexicographically SMALLER random UUID:
                try db.execute(
                    sql: """
                        INSERT INTO promiseEvents(promiseID, eventID, kind, agent, quote, url, createdAt)
                        VALUES (?, '00000000-0000-4000-8000-000000000000', 'proof', 'Dot', 'We shipped it today', 'https://proof.example/1', ?)
                        """,
                    arguments: [promiseID.uuidString, stamp1]
                )
            }
        }

        // Open with sync DISABLED: v36-promise-event-order backfills `seq` from local `id` order,
        // preserving status -> proof order and keeping closure proof visible.
        let migratedDB = try AppDatabase(url: url, syncClock: { t1 }, itemSyncEnabled: false)
        let detail = try XCTUnwrap(migratedDB.promise(promiseID))
        XCTAssertEqual(detail.events.map(\.kind), [.created, .status, .proof])
        let closure = try XCTUnwrap(detail.closure, "closure must be preserved after v35 -> v36 upgrade")
        XCTAssertEqual(closure.reason, "Confirmed on call")
        XCTAssertEqual(closure.proofQuote, "We shipped it today")
        XCTAssertEqual(closure.proofURL, "https://proof.example/1")

        // Sync the migrated promise to a peer Mac: peer must also see status -> proof and closure proof!
        let peerDB = try makeDB(clock: t1)
        let storeA = ItemSyncStore(database: migratedDB, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: peerDB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        try migratedDB.writer.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO syncItems(kind, id, accountHash, dirty, dirtyAt, updatedAt) VALUES (?, ?, 'acct-1', 1, ?, ?)",
                arguments: [ItemSyncKind.promise, promiseID.uuidString, stamp1, stamp1]
            )
        }
        let server = MemoryItemServer()
        try server.converge([storeA, storeB])

        let peerDetail = try XCTUnwrap(peerDB.promise(promiseID))
        XCTAssertEqual(peerDetail.events.map(\.kind), [.created, .status, .proof])
        XCTAssertEqual(peerDetail.closure?.proofQuote, "We shipped it today")
        XCTAssertEqual(peerDetail.closure?.proofURL, "https://proof.example/1")
    }

    func testDeletingWinningDefaultStatusConvergesToRemainingDefaultInAllDeliveryOrders() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")

        for deliverXBeforeDeleteY in [true, false] {
            let dbA = try makeDB(clock: t0)
            let dbB = try makeDB(clock: t0)
            let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
            let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
            try storeA.activateAccount()
            try storeB.activateAccount()
            let server = MemoryItemServer()

            // Both Macs start with custom open statuses X (backlog) and Y (started), and todo default.
            let statusX = try dbA.addPromiseStatus(stage: .backlog, name: "Next Up", at: t0)
            let statusY = try dbA.addPromiseStatus(stage: .started, name: "Active Focus", at: t0)
            try server.converge([storeA, storeB])

            // A picks X at t1; B picks Y at t2 > t1 and confirms its upload to server.
            try dbA.setDefaultPromiseStatus(statusX.id, at: t1)
            try dbB.setDefaultPromiseStatus(statusY.id, at: t2)
            try server.push(from: storeB)

            // A (not yet having pulled B's t2 edit on Y) deletes Y at t3 > t2.
            try dbA.deletePromiseStatus(statusY.id, movingTo: PromiseStatus.inProgress.id, at: t3)

            // A pushes/pulls with server so server now has X (isDefault=true @ t1), todo (false), and Y (deleted @ t3).
            try server.pull(into: storeA)
            try server.push(from: storeA)

            let recX = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promiseStatus, id: statusX.id)])
            let recY = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promiseStatus, id: statusY.id)])
            let recTodo = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promiseStatus, id: PromiseStatus.todo.id)])

            // Deliver to B in the specified order:
            _ = try storeB.applyRemote(recTodo)
            if deliverXBeforeDeleteY {
                _ = try storeB.applyRemote(recX)
                _ = try storeB.applyRemote(recY)
            } else {
                _ = try storeB.applyRemote(recY)
                _ = try storeB.applyRemote(recX)
            }
            try server.converge([storeA, storeB])

            let defaultA = try dbA.promiseStatuses().filter { !$0.isDeleted && $0.isDefault }
            let defaultB = try dbB.promiseStatuses().filter { !$0.isDeleted && $0.isDefault }
            XCTAssertEqual(defaultA.map(\.id), [statusX.id], "deliverXFirst=\(deliverXBeforeDeleteY)")
            XCTAssertEqual(defaultB.map(\.id), [statusX.id], "deliverXFirst=\(deliverXBeforeDeleteY): B must converge to X, not todo")
            XCTAssertEqual(try server.converge([storeA, storeB]), 0)
        }
    }

    func testUnconfirmedStatusUploadDoesNotEraseLaterLocalDefaultChoice() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let t2 = calendarDate("2026-11-18T14:02:00Z")
        let t3 = calendarDate("2026-11-18T14:03:00Z")

        let dbA = try makeDB(clock: t0)
        let dbB = try makeDB(clock: t0)
        let storeA = ItemSyncStore(database: dbA, writer: "mac-a", accountHash: "acct-1", enabled: true)
        let storeB = ItemSyncStore(database: dbB, writer: "mac-b", accountHash: "acct-1", enabled: true)
        try storeA.activateAccount()
        try storeB.activateAccount()
        let server = MemoryItemServer()

        let statusX = try dbA.addPromiseStatus(stage: .backlog, name: "Status X", at: t0)
        let statusY = try dbA.addPromiseStatus(stage: .started, name: "Status Y", at: t0)
        try server.converge([storeA, storeB])

        // Mac A edits Status X's name at t1 and uploads with lost response (pendingUpload has isDefault=false).
        _ = try dbA.updatePromiseStatus(statusX.id, name: "Status X Renamed", at: t1)
        try server.push(from: storeA, loseResponse: true)

        // Before confirmation, Mac A sets Status X as the default at t3 (LATER than Mac B's t2!).
        try dbA.setDefaultPromiseStatus(statusX.id, at: t3)

        // Mac B sets Status Y as the default at earlier t2 and pushes Y to server.
        try dbB.setDefaultPromiseStatus(statusY.id, at: t2)
        try server.push(from: storeB)

        // Mac A pulls Status Y while Status X still has an unconfirmed pendingUpload:
        // Mac A's later local choice (X @ t3) must NOT be erased by Y @ t2!
        let recY = try XCTUnwrap(server.records[ItemSyncKey(kind: ItemSyncKind.promiseStatus, id: statusY.id)])
        _ = try storeA.applyRemote(recY)
        let defaultAAfterPull = try dbA.promiseStatuses().filter { !$0.isDeleted && $0.isDefault }
        XCTAssertEqual(defaultAAfterPull.map(\.id), [statusX.id], "later local default choice must survive while upload is unconfirmed")

        try server.converge([storeA, storeB])
        let finalDefaultA = try dbA.promiseStatuses().filter { !$0.isDeleted && $0.isDefault }
        let finalDefaultB = try dbB.promiseStatuses().filter { !$0.isDeleted && $0.isDefault }
        XCTAssertEqual(finalDefaultA.map(\.id), [statusX.id])
        XCTAssertEqual(finalDefaultB.map(\.id), [statusX.id])
        XCTAssertEqual(try server.converge([storeA, storeB]), 0)
    }

    func testEditedFactoryPromiseStatusDoesNotReuploadAfterConfirm() throws {
        let t0 = calendarDate("2026-11-18T14:00:00Z")
        let t1 = calendarDate("2026-11-18T14:01:00Z")
        let db = try makeDB(clock: t0)
        let store = ItemSyncStore(database: db, writer: "mac-a", accountHash: "acct-1", enabled: true)
        try store.activateAccount()

        // Edit one field of a factory promise status; untouched factory fields must not trigger a second upload.
        _ = try db.updatePromiseStatus(PromiseStatus.todo.id, name: "Next Up", at: t1)
        let firstUpload = try XCTUnwrap(try store.prepareUpload(kind: ItemSyncKind.promiseStatus, id: PromiseStatus.todo.id))
        try store.confirmUpload(firstUpload)

        XCTAssertTrue(try store.preparePendingUploads().isEmpty, "factory promise status must not re-upload after confirmUpload")
        XCTAssertNil(try store.prepareUpload(kind: ItemSyncKind.promiseStatus, id: PromiseStatus.todo.id))
    }
}
