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

        // Open with AppDatabase -> runs v35-promise-event-ids migration.
        let migratedDB = try AppDatabase(url: url, syncClock: { t2 })
        XCTAssertEqual(AppDatabase.latestMigration, "v35-promise-event-ids")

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
}
