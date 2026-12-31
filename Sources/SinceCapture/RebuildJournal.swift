import Foundation
import OSLog
import os

/// The session owns the event history until Stop, even if the Mac consumer exits early.
package final class RebuildJournal: Sendable {
    private let latest = OSAllocatedUnfairLock(initialState: [RebuildEvent]())
    private let queue = DispatchQueue(label: "io.darkdepot.whispr.rebuild-journal", qos: .utility)
    private let signal: any DispatchSourceUserDataAdd
    private let persist: @Sendable ([RebuildEvent], Int) throws -> Void
    // Only the serial disk queue accesses the committed prefix.
    private let committed = OSAllocatedUnfairLock(initialState: 0)

    convenience init(directory: URL) {
        let url = directory.appending(path: "mac-rebuilds.jsonl")
        self.init { events, count in
            var data = Data()
            for event in events.dropFirst(count) {
                try data.append(JSONEncoder().encode(event))
                data.append(10)
            }
            if count == 0 { try data.write(to: url, options: .atomic) }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            if count > 0 {
                try file.seekToEnd()
                try file.write(contentsOf: data)
            }
            try file.synchronize()
        }
    }

    init(persist: @escaping @Sendable ([RebuildEvent], Int) throws -> Void) {
        self.persist = persist
        signal = DispatchSource.makeUserDataAddSource(queue: queue)
        signal.setEventHandler { [weak self] in self?.writePending() }
        signal.activate()
    }

    deinit { signal.cancel() }

    func submit(_ events: [RebuildEvent]) {
        latest.withLock { $0 = events }
        // Rebuilds during a stalled write coalesce into one notification.
        signal.add(data: 1)
    }

    private func writePending() {
        let events = latest.withLock { $0 }
        let count = committed.withLock { $0 }
        guard events.count > count, let last = events.last else { return }
        do {
            try persist(events, count)
            committed.withLock { $0 = events.count }
        } catch {
            // Replay the full history atomically after any partial append.
            committed.withLock { $0 = 0 }
            Logger(subsystem: "io.darkdepot.whispr", category: "capture").error(
                "Mac capture rebuild at \(last.positionUS) us: \(last.reason.rawValue, privacy: .public); meeting journal unavailable"
            )
        }
    }

    func finish() async {
        guard !latest.withLock({ $0.isEmpty }) else { return }
        let (stream, completion) = AsyncStream<Void>.makeStream()
        queue.async { [self] in
            writePending()
            completion.finish()
        }
        // A hung optional write may finish later. It never holds the recording lock.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { completion.finish() }
        for await _ in stream {}
    }
}
