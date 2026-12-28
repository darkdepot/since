import Foundation
import WhisprCore

/// Probe WAVs are mono PCM16. Both writers use the same absolute 24 kHz grid.
/// Missing time is padded for playback and counted separately from digital silence.
final class ProbeTrack {
    static let rate: Int64 = 24_000
    private let file: FileHandle
    private(set) var frames: Int64 = 0
    private(set) var missing: Int64 = 0
    var inputPackets: Int64 { pcm.inputPackets }
    var nonzero: Int64 { pcm.nonzero }
    var splitPackets: Int64 { pcm.splitPackets }
    private var closed = false

    init(url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProbeFailure("open-track", errno) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Self.header(frames: 0))
    }

    private static func frame(at us: Int64) -> Int64 {
        (us * rate + 999_999) / 1_000_000
    }

    static func header(frames: Int64) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + frames * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(rate))
        append(UInt32(rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(frames * 2))
        return data
    }

    private func fill(until target: Int64) throws {
        guard target <= Self.rate * 3700 else { throw ProbeFailure("track-duration") }
        while frames < target {
            let count = min(target - frames, Self.rate)
            try file.write(contentsOf: Data(count: Int(count * 2)))
            frames += count
            missing += count
        }
    }

    private(set) var outputDelays: [[String: Int64]] = []
    private(set) lazy var pcm = CapturePCM(failOnOverflow: true) { [unowned self] start, samples, latency in
        try fill(until: start)
        if outputDelays.last?["latencyUS"] != latency {
            outputDelays.append(["startFrame": start, "latencyUS": latency])
        }
        try samples.withUnsafeBytes { try file.write(contentsOf: $0) }
        frames += Int64(samples.count)
    }

    func accept(_ input: UnsafeBufferPointer<Float>, channels: Int, start: Int64, end: Int64,
                latency: Int64 = 0, clock: CaptureClock, access: CaptureClock? = nil) throws {
        try pcm.accept(input, channels: channels, start: start, end: end, latency: latency, clock: clock, access: access)
    }

    func present(through now: Int64, clock: CaptureClock, access: CaptureClock?) throws {
        try pcm.present(through: now, clock: clock, access: access)
    }

    // A TCC revocation may terminate the process. Keep the preceding full
    // observation windows readable even when there can be no "closed" event.
    func checkpoint() throws {
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Self.header(frames: frames))
        _ = try file.seekToEnd()
    }

    func close(at activeUS: Int64?) throws {
        if closed { return }
        defer { closed = true }
        do {
            if let activeUS { try fill(until: Self.frame(at: activeUS)) }
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Self.header(frames: frames))
            try file.synchronize()
        } catch {
            try? file.close()
            throw error
        }
        try file.close()
    }
}
