import Accelerate
import Foundation
import WhisprCore

/// Each RMS window is aligned to the meeting clock. Only recorded frames
/// contribute energy or duration, including in windows that straddle a gap.
struct PlaybackLevel: Sendable {
    let speechDB: Double?
    let gain: Float

    init(speechDB: Double?) {
        self.speechDB = speechDB
        gain = speechDB.map { Float(pow(10, min(24, max(-12, -20 - $0)) / 20)) } ?? 1
    }

    static func measure(_ track: AudioTrack, read: (AudioPart) async throws -> [Int16]?) async throws -> Self {
        var windows = SpeechWindows()
        for part in track.parts {
            guard let samples = try await read(part) else { continue }
            windows.add(samples, at: try PCMClock.frame(part.startUS))
        }
        return windows.finish()
    }
}

private struct SpeechWindows {
    private let size = PCMClock.rate / 10
    private var window: Int64?
    private var energy = 0.0
    private var frames = 0
    private var speechFrames = 0
    private var powers: [Double] = []

    mutating func add(_ samples: [Int16], at start: Int64) {
        let pcm = vDSP.integerToFloatingPoint(samples, floatingPointType: Float.self)
        pcm.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let frame = start + Int64(offset)
                let index = frame / Int64(size)
                if index != window {
                    endWindow()
                    window = index
                }
                let count = min(buffer.count - offset, size - Int(frame % Int64(size)))
                var sum: Float = 0
                vDSP_svesq(buffer.baseAddress! + offset, 1, &sum, vDSP_Length(count))
                energy += Double(sum)
                frames += count
                offset += count
            }
        }
    }

    private mutating func endWindow() {
        guard frames > 0 else { return }
        let power = energy / Double(frames) / (32768 * 32768)
        if power > 0.000003162277660168379 { // -55 dBFS in mean-square units
            powers.append(power)
            speechFrames += frames
        }
        energy = 0
        frames = 0
    }

    mutating func finish() -> PlaybackLevel {
        endWindow()
        guard speechFrames >= 3 * PCMClock.rate else { return PlaybackLevel(speechDB: nil) }
        powers.sort()
        let rank = powers.count - powers.count / 10
        return PlaybackLevel(speechDB: 10 * log10(powers[rank - 1]))
    }
}

/// Subscribers share a scan, but can stop waiting independently. The last
/// subscriber leaving cancels the scan; a completed level lives until close.
actor PlaybackLevels {
    private struct Key: Hashable {
        let meeting: UUID
        let channel: Channel
    }
    private final class Scan {
        let task: Task<Void, Never>
        var listeners: [UUID: AsyncThrowingStream<PlaybackLevel, Error>.Continuation] = [:]
        init(_ task: Task<Void, Never>) { self.task = task }
    }
    private var scans: [Key: Scan] = [:]
    private var measured: [Key: PlaybackLevel] = [:]
    private let measure: @Sendable (UUID, AudioTrack) async throws -> PlaybackLevel

    init(measure: @escaping @Sendable (UUID, AudioTrack) async throws -> PlaybackLevel) {
        self.measure = measure
    }

    /// A level an earlier playback already measured, without starting a scan.
    func measured(for meeting: UUID, channel: Channel) -> PlaybackLevel? {
        measured[Key(meeting: meeting, channel: channel)]
    }

    func level(for meeting: UUID, track: AudioTrack) async throws -> PlaybackLevel {
        try Task.checkCancellation()
        let key = Key(meeting: meeting, channel: track.channel)
        if let value = measured[key] { return value }
        let id = UUID()
        let (stream, listener) = AsyncThrowingStream<PlaybackLevel, Error>.makeStream()
        let scan = activeScan(for: track, key: key)
        scan.listeners[id] = listener
        defer { unsubscribe(id, key: key) }
        var it = stream.makeAsyncIterator()
        guard let value = try await it.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return value
    }

    private func activeScan(for track: AudioTrack, key: Key) -> Scan {
        if let active = scans[key] { return active }
        let scan = Scan(Task {
            let result: Result<PlaybackLevel, Error>
            do { result = .success(try await measure(key.meeting, track)) }
            catch { result = .failure(error) }
            // A stopped scan may return after its replacement has started.
            guard !Task.isCancelled, let active = scans.removeValue(forKey: key) else { return }
            if case .success(let level) = result { measured[key] = level }
            for listener in active.listeners.values {
                listener.yield(with: result)
                listener.finish()
            }
        })
        scans[key] = scan
        return scan
    }

    private func unsubscribe(_ id: UUID, key: Key) {
        guard let scan = scans[key], scan.listeners.removeValue(forKey: id) != nil,
              scan.listeners.isEmpty else { return }
        scans.removeValue(forKey: key)?.task.cancel()
    }

    private func stop(_ key: Key) {
        guard let scan = scans.removeValue(forKey: key) else { return }
        scan.task.cancel()
        for listener in scan.listeners.values { listener.finish(throwing: CancellationError()) }
    }

    func close(_ meeting: UUID) {
        for key in scans.keys where key.meeting == meeting { stop(key) }
        measured = measured.filter { $0.key.meeting != meeting }
    }

    func close(_ meeting: UUID, channel: Channel) {
        let key = Key(meeting: meeting, channel: channel)
        stop(key)
        measured.removeValue(forKey: key)
    }

    func closeAll() {
        for key in scans.keys { stop(key) }
        measured.removeAll()
    }
}
