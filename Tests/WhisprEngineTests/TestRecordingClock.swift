import Foundation
import os
import Testing
import WhisprCore
@testable import WhisprMeetings

/// Runs test tasks whose synchronous hooks wait on semaphores on a dedicated queue
/// so they never occupy a thread of Swift's cooperative pool.
final class TestBlockingExecutor: TaskExecutor, @unchecked Sendable {
    private let queue: DispatchQueue

    init(_ label: String) {
        queue = DispatchQueue(label: "test.\(label)")
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        queue.async {
            unowned.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }
}

/// Only the owning test advances recording time. A deadline may already have
/// passed when its sleeping task first gets scheduled.
final class TestRecordingClock: RecordingDeadlineClock, Sendable {
    typealias Instant = SuspendingClock.Instant
    private struct State {
        // A real-clock sleep on a test deadline must not accidentally finish in four seconds.
        var now = Instant.now + .seconds(3600)
        var armed: [RecordingDeadline: Int] = [:]
        var earliestElapsedDeadline: Instant?
        var sleepers: [UUID: (Instant, AsyncStream<Void>.Continuation)] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Instant { state.withLock { $0.now } }
    var earliestElapsedDeadline: Instant? { state.withLock { $0.earliestElapsedDeadline } }

    func didArm(_ timer: RecordingDeadline, until deadline: Instant) {
        state.withLock { $0.armed[timer, default: 0] += 1 }
    }

    func waitForArm(_ timer: RecordingDeadline, count: Int = 1) async throws {
        try await waitForTestEvent("arming \(timer) (\(count))") {
            self.state.withLock { $0.armed[timer, default: 0] >= count }
        }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        let (stream, signal) = AsyncStream<Void>.makeStream()
        let pending = state.withLock { state in
            guard state.now < deadline else { return false }
            state.sleepers[id] = (deadline, signal)
            return true
        }
        if pending {
            defer { _ = state.withLock { $0.sleepers.removeValue(forKey: id) } }
            for await _ in stream {}
        }
        try Task.checkCancellation()
        // The scheduler can resume a due task after the test has advanced again.
        state.withLock { state in
            state.earliestElapsedDeadline = min(state.earliestElapsedDeadline ?? deadline, deadline)
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.0 <= state.now }
            for id in due.keys { state.sleepers.removeValue(forKey: id) }
            return due.values.map { $0.1 }
        }
        for sleeper in due { sleeper.finish() }
    }
}

@Test func defaultRecordingDeadlinesUseSuspendingTime() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        let store = try await MeetingStore.open(in: TestCatalog.directory(at: root))
        let recorder = try await store.createRecording()
        #expect(recorder.deadlineClock is SuspendingClock)
        #expect(store.disk.clock is SuspendingClock)
        #expect(RecordingDeadline.part(.mic).duration == .seconds(4))
        #expect(RecordingDeadline.checkpoint(.remote).duration == .seconds(4))
        #expect(RecordingDeadline.close.duration == .seconds(8))
        #expect(RecordingDeadline.database(.mic).duration == .seconds(3))
        #expect(RecordingDeadline.drain.duration == .seconds(4))
        #expect(RecordingDeadline.expiryRetry.duration == .seconds(30))
        #expect(RecordingDeadline.deviceFlush.duration == .milliseconds(300))
        #expect(RecordingDeadline.playbackCompletion.duration == .seconds(3))
    }
}

extension MeetingRecorder {
    func waitForClose(endUS: Int64) async throws -> StoredRecording {
        try await withTestWatchdog("meeting close at \(endUS) µs") {
            try await self.close(endUS: endUS)
        }
    }

    func waitForCheckpoint(_ channel: Channel) async throws -> Int64 {
        try await withTestWatchdog("\(channel) recording checkpoint") {
            await self.checkpoint(channel)
        }
    }

    func requireAccepted(_ samples: [Int16], channel: Channel, startUS: Int64,
                         sourceLocation: SourceLocation = #_sourceLocation) throws {
        let admission = try accept(samples, channel: channel, startUS: startUS)
        if admission != .accepted {
            let confirmed = confirmedPosition(channel)
            try #require(admission == .accepted,
                         "Expected .accepted on \(channel) at \(startUS) µs, got \(admission) (confirmed checkpoint: \(confirmed) µs)",
                         sourceLocation: sourceLocation)
        }
    }

    @discardableResult
    func requireCheckpoint(_ channel: Channel, atLeast expectedUS: Int64,
                           sourceLocation: SourceLocation = #_sourceLocation) async throws -> Int64 {
        let confirmed = try await waitForCheckpoint(channel)
        try #require(confirmed >= expectedUS,
                     "Incomplete \(channel) checkpoint: confirmed \(confirmed) µs, expected at least \(expectedUS) µs",
                     sourceLocation: sourceLocation)
        return confirmed
    }
}
