import CoreAudio
import Darwin
import Foundation
import os
import SinceCore
import SinceMeetings

package struct ProbeDeviceMetrics {
    var bufferFrames: Int64 = -1
    var rate: Int64 = -1
    var transport: Int64 = -1
    var fingerprint: Int64 = -1
}

/// One numeric journal per isolated window recording. All instrumentation runs off the IOProc.
package final class StabilityJournal: Sendable {
    private struct Packets: Sendable {
        var count: Int64 = 0
        var last: Int64 = -1
        var lag: Int64 = -1
    }
    private struct State: Sendable {
        var mic = Packets()
        var mac = Packets()
        var worstWrite: Int64 = -1
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let file: FileHandle

    private init(_ fd: Int32) { file = FileHandle(fileDescriptor: fd, closeOnDealloc: true) }

    package static func directory(for storeRoot: URL, allowedRoot: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL? {
        guard environment["SINCE_STABILITY_PROBE"] == "1" else { return nil }
        func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }
        guard let allowedRoot else { throw CocoaError(.fileWriteNoPermission) }
        let root = canonical(allowedRoot)
        let parent = root.deletingLastPathComponent()
        guard root.path == canonical(storeRoot).path,
              root.lastPathComponent == EngineDirectory.rootName,
              parent.lastPathComponent.hasPrefix("Since-Stability-"),
              parent.deletingLastPathComponent().path == canonical(FileManager.default.temporaryDirectory).path,
              !root.pathComponents.starts(with: canonical(EngineDirectory.standardRoot).pathComponents)
        else { throw CocoaError(.fileWriteNoPermission) }
        return parent
    }

    static func open(in directory: URL, meeting: UUID) throws -> StabilityJournal {
        let path = directory.appending(path: meeting.uuidString + ".jsonl")
        let fd = Darwin.open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return StabilityJournal(fd)
    }

    func packet(_ channel: Channel, hostUS: Int64) {
        let lag = max(0, recordingHostUS() - hostUS)
        @Sendable func observe(_ packets: inout Packets) {
            packets.count += 1
            packets.last = hostUS
            packets.lag = max(packets.lag, lag)
        }
        state.withLock {
            if channel == .mic { observe(&$0.mic) } else { observe(&$0.mac) }
        }
    }

    func partWrite(_ durationUS: Int64) {
        state.withLock { $0.worstWrite = max($0.worstWrite, durationUS) }
    }

    func sample(origin: Int64, mic: (any RecordingSource)?, mac: any RecordingSource) {
        let input = mic?.probeDevice() ?? .init()
        let output = mac.probeDevice()
        let time = RecordingTime.system.sample()
        let host = recordingHostUS()
        let wake = RecordingTime.system.wakeUS()
        let stats = state.withLock { state in
            defer { state.mic.lag = -1; state.mac.lag = -1 }
            return state
        }
        append(["originUS": origin, "hostUS": host, "absoluteUS": time.absoluteUS, "continuousUS": time.continuousUS,
                "wakeUS": wake ?? -1, "micPackets": stats.mic.count, "macPackets": stats.mac.count,
                "micPacketUS": stats.mic.last, "macPacketUS": stats.mac.last,
                "micBufferFrames": input.bufferFrames, "macBufferFrames": output.bufferFrames,
                "worstWriteUS": stats.worstWrite, "micReadLagUS": stats.mic.lag, "macReadLagUS": stats.mac.lag,
                "micRate": input.rate, "micTransport": input.transport, "micFingerprint": input.fingerprint])
    }

    func finish(endUS: Int64) {
        append(["stopUS": endUS, "worstWriteUS": state.withLock { $0.worstWrite }])
        try? file.close()
    }

    private func append(_ numbers: [String: Int64]) {
        if var data = try? JSONEncoder().encode(numbers) {
            data.append(0x0a)
            try? file.write(contentsOf: data)
        }
    }
}
