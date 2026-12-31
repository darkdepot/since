import XCTest
import GRDB
@testable import SinceKit

@MainActor final class CardWriteConcurrencyTests: XCTestCase {
    func testMainActorRemainsResponsiveWhileLargeReconcileTransactionIsPending() async throws {
        let db = try AppDatabase(url: nil)
        let now = calendarDate("2026-11-11T12:00:00Z")
        let events = (0..<3000).map { meetingEvent("large-\($0)", now.addingTimeInterval(-3600), title: "Meeting \($0)") }
        let entered = expectation(description: "reconcile transaction entered")
        let gate = CardWriteGate(entered: entered)
        defer { gate.release() }
        try await db.writer.write { database in
            let insert = try database.makeStatement(sql: "INSERT INTO meetings(id,calendarItemExternalID,calendarID,title,start,end) VALUES (?,?,?,?,?,?)")
            for event in events {
                let meeting = CalendarMeeting(event: event)
                try insert.execute(arguments: [meeting.id.uuidString, event.calendarItemExternalID, event.calendarID, event.title, meeting.start, meeting.end])
            }
            database.add(function: DatabaseFunction("hold_reconcile", argumentCount: 0) { _ in gate.hold(); return 0 })
            try database.execute(sql: "CREATE TRIGGER hold_reconcile_write BEFORE UPDATE OF title ON meetings BEGIN SELECT hold_reconcile(); END")
        }
        var updated = events
        updated[0] = meetingEvent("large-0", now.addingTimeInterval(-3600), title: "Changed during reconciliation")
        let input = ReconcileInput(events: updated, lookups: [:], availableIDs: ["a"], enabledIDs: ["a"], interval: DateInterval(start: now.addingTimeInterval(-86400), duration: 2 * 86400), now: now, firstDay: now.addingTimeInterval(-86400))
        let reconcile = Task { try await db.reconcile(input) }
        await fulfillment(of: [entered], timeout: 10)
        // This test continuation itself is a MainActor heartbeat. It must run
        // while SQLite is deliberately still waiting, rather than after fsync/IO.
        XCTAssertTrue(Thread.isMainThread)
        let heartbeat = gate.state
        XCTAssertTrue(heartbeat.pending, "MainActor did not resume until the writer finished")
        XCTAssertFalse(heartbeat.writerOnMainThread)
        XCTAssertLessThan(heartbeat.latency, 1, "MainActor heartbeat waited for the database transaction")
        gate.release()
        try await reconcile.value
        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.meetings.count, 3000)
        XCTAssertEqual(snapshot.meetings.first { $0.id == events[0].meetingID }?.title, "Changed during reconciliation")
    }

    func testQueuedCardChangesNotifyOnMainActorAfterCommitInOrderAndCancellationReleasesQueue() async throws {
        let db = try AppDatabase(url: nil)
        let now = calendarDate("2026-11-11T12:00:00Z")
        let a = try XCTUnwrap(db.save(recording: PlaudRecording(id: "ordered-a", name: "a", start: now, duration: 60), transcript: "a"))
        let b = try XCTUnwrap(db.save(recording: PlaudRecording(id: "ordered-b", name: "b", start: now, duration: 60), transcript: "b"))
        let c = try XCTUnwrap(db.save(recording: PlaudRecording(id: "ordered-c", name: "c", start: now, duration: 60), transcript: "c"))
        let eventA = meetingEvent("ordered-a", now), eventB = meetingEvent("ordered-b", now), eventC = meetingEvent("ordered-c", now)
        let entered = expectation(description: "first link transaction entered")
        let gate = CardWriteGate(entered: entered)
        defer { gate.release() }
        try await db.writer.write { database in
            database.add(function: DatabaseFunction("hold_first_link", argumentCount: 0) { _ in gate.hold(); return 0 })
            try database.execute(sql: "CREATE TRIGGER hold_first_link BEFORE INSERT ON noteMeetings WHEN new.noteID = '\(a.id.uuidString)' BEGIN SELECT hold_first_link(); END")
        }
        var callbacks: [UUID] = [], visibleLinkCounts: [Int] = []
        db.notesModel.onCardIDChange { change in
            XCTAssertTrue(Thread.isMainThread)
            callbacks.append(change.to)
            visibleLinkCounts.append((try? db.meetingSnapshot().links.count) ?? -1)
        }
        let first = Task { try await db.link(noteID: a.id, to: eventA) }
        await fulfillment(of: [entered], timeout: 5)
        let second = Task { try await db.link(noteID: b.id, to: eventB) }
        await Task.yield()
        let cancelled = Task { try await db.link(noteID: c.id, to: eventC) }
        await Task.yield()
        cancelled.cancel()
        XCTAssertTrue(callbacks.isEmpty, "Subscriber ran before commit")
        gate.release()
        try await first.value
        try await second.value
        do { try await cancelled.value; XCTFail("Cancelled queued change wrote data") } catch is CancellationError {}
        XCTAssertEqual(callbacks, [a.id, b.id])
        XCTAssertEqual(visibleLinkCounts, [1, 2], "A later write overtook an earlier post-commit callback")
        XCTAssertEqual(Set(try db.meetingSnapshot().links.map(\.noteID)), [a.id, b.id])
        try await db.link(noteID: c.id, to: eventC)
        XCTAssertEqual(callbacks, [a.id, b.id, c.id])
        XCTAssertEqual(visibleLinkCounts, [1, 2, 3])
    }
}

private final class CardWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let entered: XCTestExpectation
    private var pending = false
    private var started: UInt64 = 0
    private var writerOnMainThread = false
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() {
        lock.lock()
        pending = true; started = DispatchTime.now().uptimeNanoseconds; writerOnMainThread = Thread.isMainThread
        lock.unlock()
        entered.fulfill()
        _ = semaphore.wait(timeout: .now() + 3)
        lock.lock(); pending = false; lock.unlock()
    }
    func release() { semaphore.signal() }
    var state: (pending: Bool, latency: Double, writerOnMainThread: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (pending, started == 0 ? .infinity : Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000, writerOnMainThread)
    }
}
