import XCTest
import GRDB
@testable import MeetKit

@MainActor final class AgentReadProjectionTests: XCTestCase {
    private let now = calendarDate("2026-11-11T12:00:00Z")

    func testUpcomingReadsOnlyReturnedCardTextAndKeepsMainActorResponsiveDuringRead() async throws {
        let db = try MeetDatabase(url: nil)
        let linked = meetingEvent("projection-linked", now.addingTimeInterval(3600))
        let calendarOnly = meetingEvent("projection-calendar", now.addingTimeInterval(7200))
        let absent = meetingEvent("projection-absent", now.addingTimeInterval(10800))
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "projection-note", name: "Recording", start: linked.start, duration: 60), transcript: "Readable"))
        try await db.link(noteID: note.id, to: linked)
        let expected = try await db.setSummary(id: note.id, markdown: "Linked summary")
        try await db.writer.write { database in
            try Self.addUnrelatedSummaries(database, count: 2000)
            let meeting = MeetMeeting(event: calendarOnly)
            try database.execute(sql: "INSERT INTO meetings(id,calendarItemExternalID,calendarID,title,start,end) VALUES (?,?,?,?,?,?)", arguments: [meeting.id.uuidString, meeting.calendarItemExternalID, meeting.calendarID, meeting.title, meeting.start, meeting.end])
            try database.execute(sql: "INSERT INTO noteSummaries VALUES (?, 'Calendar summary', '2026-11-11T10:00:00Z')", arguments: [meeting.id.uuidString])
        }
        let entered = expectation(description: "upcoming snapshot read entered")
        let probe = AgentReadProjectionProbe(entered: entered)
        defer { probe.release() }
        try await db.writer.write { database in
            database.trace { if case .statement(let statement) = $0 { probe.record(statement.sql, expanded: statement.expandedSQL) } }
        }
        let source = MeetingTestSource([linked, calendarOnly, absent])
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let service = AgentMeetingService(database: db, calendars: calendars)
        let pending = Task { try await service.respond(["operation": "upcoming"]) }
        await fulfillment(of: [entered], timeout: 10)
        XCTAssertTrue(Thread.isMainThread)
        let heartbeat = probe.heartbeat
        XCTAssertTrue(heartbeat.pending, "The MainActor resumed only after the database read finished")
        XCTAssertFalse(heartbeat.readOnMainThread)
        XCTAssertLessThan(heartbeat.latency, 1)
        probe.release()
        let response = try await pending.value
        let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
        let returnedIDs = [note.id, calendarOnly.meetingID, absent.meetingID]
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, returnedIDs.map(\.uuidString))
        XCTAssertEqual(rows[0]["summary"] as? String, expected.body)
        XCTAssertEqual(rows[0]["writtenAt"] as? String, expected.writtenAt)
        XCTAssertEqual(rows[0]["hasTranscript"] as? Bool, true)
        XCTAssertEqual(rows[1]["summary"] as? String, "Calendar summary")
        XCTAssertEqual(rows[1]["writtenAt"] as? String, "2026-11-11T10:00:00Z")
        XCTAssertNil(rows[2]["summary"])
        XCTAssertEqual(rows[2]["hasTranscript"] as? Bool, false)
        let lookups = probe.lookups
        XCTAssertEqual(lookups.count, 2, "One scoped Summary and one availability lookup must serve this response")
        for lookup in lookups {
            XCTAssertTrue(lookup.sql.contains("WHERE id IN ("), lookup.sql)
            XCTAssertEqual(lookup.sql.filter { $0 == "?" }.count, returnedIDs.count)
            for id in returnedIDs { XCTAssertTrue(lookup.expanded.contains("'\(id.uuidString)'"), lookup.expanded) }
        }
    }

    func testHelperListSummaryFlagsReadOnlyPageIDsWithoutLoadingBodies() async throws {
        let db = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(db.save(recording: PlaudRecording(id: "visible-first", name: "Visible first", start: now.addingTimeInterval(-3600), duration: 60), transcript: "First"))
        let second = try XCTUnwrap(db.save(recording: PlaudRecording(id: "visible-second", name: "Visible second", start: now.addingTimeInterval(-7200), duration: 60), transcript: "Second"))
        _ = try await db.setSummary(id: first.id, markdown: "Body must not be loaded by list")
        try await db.writer.write { try Self.addUnrelatedSummaries($0, count: 2000) }
        let probe = AgentReadProjectionProbe()
        try await db.writer.write { database in
            database.trace { if case .statement(let statement) = $0 { probe.record(statement.sql, expanded: statement.expandedSQL) } }
        }
        let server = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        let response = try server.call("list_meetings", ["query": "visible", "limit": 2])
        let rows = try XCTUnwrap(response["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [first.id.uuidString, second.id.uuidString])
        XCTAssertEqual(rows.map { $0["hasSummary"] as? Bool }, [true, false])
        let summaryReads = probe.lookups.filter { $0.sql.contains("FROM noteSummaries") }
        // Search separately needs Summary ids to include calendar-only candidates;
        // the list's flags must add a page-only projection, never read body text.
        XCTAssertFalse(summaryReads.isEmpty)
        XCTAssertTrue(summaryReads.allSatisfy { !$0.sql.contains("body") && !$0.sql.contains("writtenAt") })
        let flags = try XCTUnwrap(summaryReads.first { $0.sql.contains("WHERE id IN (") })
        XCTAssertEqual(flags.sql.filter { $0 == "?" }.count, 2)
        for id in [first.id, second.id] { XCTAssertTrue(flags.expanded.contains("'\(id.uuidString)'")) }
    }

    func testLargeCardProjectionsChunkBindingsPreserveDuplicatesAndSkipEmptyRequests() async throws {
        let db = try MeetDatabase(url: nil)
        let ids = (0..<1201).map { MeetDatabase.noteID(for: "projection-batch-\($0)") }
        try await db.writer.write { database in
            let note = try database.makeStatement(sql: "INSERT INTO notes(id,plaudID,transcript) VALUES (?,?,?)")
            let summary = try database.makeStatement(sql: "INSERT INTO noteSummaries VALUES (?, ?, '2026-11-11T10:00:00Z')")
            for (index, id) in ids.enumerated() {
                try note.execute(arguments: [id.uuidString, "batch-\(index)", index.isMultiple(of: 2) ? "Text" : ""])
                if index.isMultiple(of: 2) { try summary.execute(arguments: [id.uuidString, "Summary \(index)"]) }
            }
        }
        let probe = AgentReadProjectionProbe()
        try await db.writer.write { database in
            database.trace { if case .statement(let statement) = $0 { probe.record(statement.sql, expanded: statement.expandedSQL) } }
        }
        let requested = ids + [ids[0], ids[1200], UUID()]
        let (summaries, times, availability) = try await db.writer.read { database in
            (try MeetDatabase.summaries(for: requested, in: database),
             try MeetDatabase.summaryWrittenTimes(for: requested, in: database),
             try MeetDatabase.transcriptAvailability(for: requested, in: database))
        }
        let flags = try db.summaryIDs(for: requested)
        let summaryIDs = Set(ids.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element))
        XCTAssertEqual(Set(summaries.keys), summaryIDs)
        XCTAssertEqual(flags, summaryIDs)
        XCTAssertEqual(Set(times.keys), summaryIDs)
        XCTAssertTrue(times.values.allSatisfy { $0 == "2026-11-11T10:00:00Z" })
        XCTAssertEqual(Set(availability.keys), Set(ids))
        for (index, id) in ids.enumerated() {
            XCTAssertEqual(availability[id], index.isMultiple(of: 2))
            if index.isMultiple(of: 2) { XCTAssertEqual(summaries[id]?.body, "Summary \(index)") }
        }
        XCTAssertEqual(probe.lookups.count, 12)
        XCTAssertTrue(probe.lookups.allSatisfy { (1...500).contains($0.sql.filter { $0 == "?" }.count) && $0.sql.contains("WHERE id IN (") })
        probe.reset()
        let empty = try await db.writer.read { database in
            (try MeetDatabase.summaries(for: [], in: database),
             try MeetDatabase.summaryWrittenTimes(for: [], in: database),
             try MeetDatabase.transcriptAvailability(for: [], in: database))
        }
        let emptyFlags = try db.summaryIDs(for: [])
        XCTAssertTrue(empty.0.isEmpty); XCTAssertTrue(empty.1.isEmpty); XCTAssertTrue(empty.2.isEmpty); XCTAssertTrue(emptyFlags.isEmpty)
        XCTAssertTrue(probe.lookups.isEmpty)
    }

    func testHelperListReadsPageAndFlagsFromSingleSnapshot() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "meet.sqlite")
        let writerDB = try MeetDatabase(url: file)
        let note = try XCTUnwrap(writerDB.save(recording: PlaudRecording(id: "snapshot-note", name: "Original Review",
                                                                         start: now.addingTimeInterval(-3600), duration: 60),
                                               transcript: "Agenda"))
        let readerDB = try MeetDatabase(readOnlyAt: file)
        let interceptor = SQLWriteInterceptor(matching: { $0.contains("FROM documentMeetings") }) {
            try writerDB.writer.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO noteTitles(id, title) VALUES (?, ?)",
                               arguments: [note.id.uuidString, "Renamed Review"])
                try db.execute(sql: "INSERT OR REPLACE INTO noteSummaries(id, body, writtenAt) VALUES (?, ?, ?)",
                               arguments: [note.id.uuidString, "Fresh summary", "2026-11-11T11:30:00Z"])
                try db.execute(sql: "INSERT OR REPLACE INTO noteBodies(id, body, updatedAt) VALUES (?, ?, ?)",
                               arguments: [note.id.uuidString, "Fresh notes", "2026-11-11T11:30:00Z"])
            }
        }
        try await readerDB.writer.read { db in
            db.trace { if case .statement(let statement) = $0 { interceptor.onSQL(statement.sql) } }
        }
        let server = MeetMCPServer(database: readerDB, now: { self.now }, timeZone: .gmt)
        let first = try server.call("list_meetings", ["limit": 10])
        XCTAssertTrue(interceptor.didFire, "Expected concurrent write to trigger during list_meetings")
        XCTAssertNil(interceptor.error)
        let rows = try XCTUnwrap(first["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["title"] as? String, "Original Review")
        XCTAssertEqual(rows[0]["hasSummary"] as? Bool, false)
        XCTAssertEqual(rows[0]["hasNotes"] as? Bool, false)

        // Next call reads a new snapshot and sees the committed changes together.
        let second = try server.call("list_meetings", ["limit": 10])
        let updatedRows = try XCTUnwrap(second["meetings"] as? [[String: Any]])
        XCTAssertEqual(updatedRows.count, 1)
        XCTAssertEqual(updatedRows[0]["title"] as? String, "Renamed Review")
        XCTAssertEqual(updatedRows[0]["hasSummary"] as? Bool, true)
        XCTAssertEqual(updatedRows[0]["hasNotes"] as? Bool, true)
        try readerDB.writer.close()
        try writerDB.writer.close()
    }

    func testHelperListReadsCompanyFilterAndParticipantsFromSingleSnapshot() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "meet.sqlite")
        let writerDB = try MeetDatabase(url: file)
        let northwind = try writerDB.createCompany(name: "Northwind", domains: ["northwind.example"])
        let southwind = try writerDB.createCompany(name: "Southwind", domains: ["southwind.example"])
        let alex = try writerDB.savePerson(email: "alex@northwind.example", PersonChanges(name: "Alex")).person
        let blair = try writerDB.savePerson(email: "blair@southwind.example", PersonChanges(name: "Blair")).person
        let meetingA = peopleEvent("northwind-sync", now.addingTimeInterval(-3600), title: "Northwind Sync",
                                   participants: [person("alex@northwind.example", "Alex")])
        let meetingB = peopleEvent("southwind-sync", now.addingTimeInterval(-7200), title: "Southwind Sync",
                                   participants: [person("blair@southwind.example", "Blair")])
        _ = try await MeetingReconciler(source: MeetingTestSource([meetingA, meetingB]), database: writerDB).reconcile(
            .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86_400), lastReconcile: nil, startup: false, disabledIDs: [])
        )
        let readerDB = try MeetDatabase(readOnlyAt: file)
        let interceptor = SQLWriteInterceptor(matching: { $0.contains("FROM people WHERE companyID") }) {
            try writerDB.writer.write { db in
                try db.execute(sql: "UPDATE people SET companyID = ?, companyManual = 1 WHERE id = ?",
                               arguments: [southwind.id.uuidString, alex.id.uuidString])
                try db.execute(sql: "UPDATE people SET companyID = ?, companyManual = 1 WHERE id = ?",
                               arguments: [northwind.id.uuidString, blair.id.uuidString])
            }
        }
        try await readerDB.writer.read { db in
            db.trace { if case .statement(let statement) = $0 { interceptor.onSQL(statement.sql) } }
        }
        let server = MeetMCPServer(database: readerDB, now: { self.now }, timeZone: .gmt)
        let first = try server.call("list_meetings", ["company": "Northwind"])
        XCTAssertTrue(interceptor.didFire, "Expected company membership change to trigger during list_meetings")
        XCTAssertNil(interceptor.error)
        let rows = try XCTUnwrap(first["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["title"] as? String }, ["Northwind Sync"])
        let participants = try XCTUnwrap(rows[0]["participants"] as? [[String: Any]])
        XCTAssertEqual(participants.compactMap { $0["email"] as? String }, ["alex@northwind.example"])
        XCTAssertEqual(participants.first?["companyId"] as? String, northwind.id.uuidString)
        let companies = try XCTUnwrap(rows[0]["companies"] as? [[String: Any]])
        XCTAssertEqual(companies.compactMap { $0["id"] as? String }, [northwind.id.uuidString])

        // Next call reads a new snapshot where Blair is in Northwind and Alex is in Southwind.
        let second = try server.call("list_meetings", ["company": "Northwind"])
        let updatedRows = try XCTUnwrap(second["meetings"] as? [[String: Any]])
        XCTAssertEqual(updatedRows.compactMap { $0["title"] as? String }, ["Southwind Sync"])
        let updatedParticipants = try XCTUnwrap(updatedRows[0]["participants"] as? [[String: Any]])
        XCTAssertEqual(updatedParticipants.compactMap { $0["email"] as? String }, ["blair@southwind.example"])
        XCTAssertEqual(updatedParticipants.first?["companyId"] as? String, northwind.id.uuidString)
        try readerDB.writer.close()
        try writerDB.writer.close()
    }

    nonisolated private static func addUnrelatedSummaries(_ db: Database, count: Int) throws {
        let note = try db.makeStatement(sql: "INSERT INTO notes(id,plaudID,title,start,transcript) VALUES (?,?,'Unrelated','2026-10-01T12:00:00Z','unrelated text')")
        let summary = try db.makeStatement(sql: "INSERT INTO noteSummaries VALUES (?, ?, '2026-10-01T12:00:00Z')")
        for index in 0..<count {
            let id = MeetDatabase.noteID(for: "unrelated-summary-\(index)").uuidString
            try note.execute(arguments: [id, "unrelated-summary-\(index)"])
            try summary.execute(arguments: [id, String(repeating: "unrelated body ", count: 20)])
        }
    }
}

private final class AgentReadProjectionProbe: @unchecked Sendable {
    struct Lookup { let sql: String; let expanded: String }
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let entered: XCTestExpectation?
    private var statements: [Lookup] = []
    private var started: UInt64 = 0
    private var pending = false
    private var readOnMainThread = false
    init(entered: XCTestExpectation? = nil) { self.entered = entered }
    func record(_ sql: String, expanded: String) {
        lock.lock()
        statements.append(Lookup(sql: sql, expanded: expanded))
        let hold = entered != nil && started == 0 && sql.hasPrefix("SELECT") && sql.contains("FROM meetings")
        if hold { started = DispatchTime.now().uptimeNanoseconds; pending = true; readOnMainThread = Thread.isMainThread }
        lock.unlock()
        if hold {
            entered?.fulfill()
            _ = semaphore.wait(timeout: .now() + 3)
            lock.lock(); pending = false; lock.unlock()
        }
    }
    func release() { semaphore.signal() }
    func reset() { lock.lock(); defer { lock.unlock() }; statements = [] }
    var lookups: [Lookup] {
        lock.lock(); defer { lock.unlock() }
        return statements.filter { $0.sql.hasPrefix("SELECT") && ($0.sql.contains("FROM noteSummaries") || $0.sql.contains("AS available FROM notes")) }
    }
    var heartbeat: (pending: Bool, latency: Double, readOnMainThread: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (pending, started == 0 ? .infinity : Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000, readOnMainThread)
    }
}

private final class SQLWriteInterceptor: @unchecked Sendable {
    private let lock = NSLock()
    private let predicate: (String) -> Bool
    private let action: () throws -> Void
    private var fired = false
    private var capturedError: Error?

    init(matching predicate: @escaping (String) -> Bool, action: @escaping () throws -> Void) {
        self.predicate = predicate
        self.action = action
    }

    var didFire: Bool { lock.withLock { fired } }
    var error: Error? { lock.withLock { capturedError } }

    func onSQL(_ sql: String) {
        let shouldFire: Bool = lock.withLock {
            guard !fired, predicate(sql) else { return false }
            fired = true
            return true
        }
        guard shouldFire else { return }
        do {
            try action()
        } catch {
            lock.withLock { capturedError = error }
        }
    }
}
