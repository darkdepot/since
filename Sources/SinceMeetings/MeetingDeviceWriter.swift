import Foundation
import GRDB
import os
import OSLog

package enum DeviceConnection: String, Encodable, Sendable {
    case builtIn, usb, bluetooth, monitor, other
}

package struct MeetingDevice: Sendable {
    package let name: String
    package let connection: DeviceConnection
    package let latencyUS: Int64

    package init(name: String, connection: DeviceConnection, latencyUS: Int64) {
        self.name = name
        self.connection = connection
        self.latencyUS = latencyUS
    }
}

/// Optional metadata has its own connection: waiting for a SQLite lock here must
/// never hold the recording database's serial queue or suspend the ring consumers.
package final class MeetingDeviceWriter: Sendable {
    package enum Role: String, Sendable { case microphone, output }
    private struct Entry: Sendable {
        let role: Role
        let startUS: Int64
        let device: MeetingDevice
    }
    private struct State: Sendable {
        var input: AsyncStream<Entry>.Continuation?
        var started = false
        var ended = false
    }
    private let disk: MeetingDatabase
    private let meeting: UUID
    private let deadlineClock: any RecordingDeadlineClock
    private let beforeWrite: (@Sendable () -> Void)?
    private let drained: AsyncStream<Void>
    private let completion: AsyncStream<Void>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let logger = Logger(subsystem: "io.darkdepot.whispr", category: "capture")

    init(disk: MeetingDatabase, meeting: UUID, deadlineClock: (any RecordingDeadlineClock)? = nil,
         beforeWrite: (@Sendable () -> Void)? = nil) {
        self.disk = disk
        self.meeting = meeting
        self.deadlineClock = deadlineClock ?? disk.clock
        self.beforeWrite = beforeWrite
        let (drained, completion) = AsyncStream<Void>.makeStream()
        self.drained = drained
        self.completion = completion
    }

    static func openCatalog(in root: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.busyMode = .timeout(0.25)
        config.prepareDatabase { db in
            try MeetingDatabase.configureDurability(db)
            try db.execute(sql: "PRAGMA checkpoint_fullfsync=ON")
        }
        return try DatabaseQueue(path: root.appending(path: EngineDirectory.databaseFileName).path, configuration: config)
    }

    package func append(_ device: MeetingDevice, role: Role, at startUS: Int64) {
        let entry = Entry(role: role, startUS: startUS, device: device)
        let dropped: Bool = state.withLock { state in
            guard !state.ended else { return false }
            let input: AsyncStream<Entry>.Continuation
            if let existing = state.input {
                input = existing
            } else {
                let (stream, continuation) = AsyncStream<Entry>.makeStream(bufferingPolicy: .bufferingOldest(64))
                state.input = continuation
                state.started = true
                // Duplicate meetings.lock only once an optional device row is actually queued.
                // The duplicated descriptor holds the flock until the writer connection closes.
                // EchoCatalog.copy() stays busy through the last write even if flushed() ends Stop's wait early.
                // See aTimedOutDeviceFlushKeepsTheCatalogLockedUntilTheLastWrite.
                let lease = disk.duplicateLease()
                let root = disk.root
                let meeting = self.meeting
                let completion = self.completion
                let beforeWrite = self.beforeWrite
                Task.detached(priority: .utility) {
                    var catalog: DatabaseQueue?
                    defer {
                        try? catalog?.close()
                        catalog = nil
                        try? lease?.close()
                        completion.finish()
                    }
                    for await item in stream {
                        do {
                            guard lease != nil else { throw MeetingAudioError.unavailable }
                            beforeWrite?()
                            if catalog == nil {
                                catalog = try Self.openCatalog(in: root)
                            }
                            try await catalog?.write { db in
                                try db.execute(sql: """
                                    INSERT INTO meetingDevices(meeting,role,startUS,name,connection,latencyUS)
                                    VALUES (?,?,?,?,?,?)
                                    """, arguments: [meeting.uuidString, item.role.rawValue, item.startUS,
                                                     item.device.name, item.device.connection.rawValue, item.device.latencyUS])
                            }
                        } catch {
                            Self.logger.error("Could not save meeting device: \(item.device.connection.rawValue, privacy: .public)")
                        }
                    }
                }
                input = continuation
            }
            if case .dropped = input.yield(entry) { return true }
            return false
        }
        if dropped {
            Self.logger.error("Meeting device queue full: \(device.connection.rawValue, privacy: .public)")
        }
    }

    func endRecording() {
        let input = state.withLock { state -> AsyncStream<Entry>.Continuation? in
            state.ended = true
            return state.input
        }
        input?.finish()
    }

    /// Audio is already durable here. An optional write that stalls must not fail Stop.
    func flushed() async {
        guard state.withLock({ $0.started }) else { return }
        let deadlineClock = self.deadlineClock
        let completion = self.completion
        let timeout = Task {
            let deadline = deadlineClock.deadline(for: .deviceFlush)
            try await deadlineClock.sleep(until: deadline, tolerance: nil)
            completion.finish()
        }
        defer { timeout.cancel() }
        for await _ in drained {}
    }

    deinit {
        let input = state.withLock { state -> AsyncStream<Entry>.Continuation? in
            state.ended = true
            return state.input
        }
        input?.finish()
    }
}
