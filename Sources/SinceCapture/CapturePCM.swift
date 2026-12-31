import Foundation
import WhisprCore

/// Renders both probe WAVs and meeting parts on the same absolute sample grid.
/// Each consumer owns its presentation queue and reads only its own HAL ring.
package final class CapturePCM {
    var observedPacket: ((Int64) -> Void)?
    static let rate: Int64 = 24_000
    static func frame(at us: Int64) -> Int64 { (us * rate + 999_999) / 1_000_000 }

    private(set) var firstPacket: (sourceUS: Int64, presentationUS: Int64)?
    private(set) var lastPacketEndUS: Int64?
    private(set) var inputPackets: Int64 = 0
    private(set) var nonzero: Int64 = 0
    private(set) var splitPackets: Int64 = 0
    struct Segment: Equatable {
        var number = 0
        var startedAtUS: Int64?
        var inputLatencyUS: Int64 = 0
        var speakerLatencyUS: Int64?
    }
    private(set) var segmentReceivedPackets = false
    var hasQueuedPackets: Bool { !delayed.isEmpty }
    private(set) var segment = Segment()
    private(set) var presentedStartUS: Int64 = 0
    private(set) var presenting = Segment()

    func beginSegment(inputLatencyUS: Int64, speakerLatencyUS: Int64? = nil, startedAtUS: Int64? = nil) {
        segmentReceivedPackets = false
        segment = Segment(number: segment.number + 1, startedAtUS: startedAtUS, inputLatencyUS: inputLatencyUS, speakerLatencyUS: speakerLatencyUS)
    }

    private var renderedSegment = 0
    private var previousSegmentEnd: Int64 = 0
    private(set) var discardedFrames: [Range<Int64>] = []

    func takeDiscardedFrames() -> [Range<Int64>] {
        defer { discardedFrames.removeAll(keepingCapacity: true) }
        return discardedFrames
    }

    private var nextFrame: Int64 = 0
    private let write: (Int64, [Int16], Int64) throws -> Void

    private let failOnOverflow: Bool

    init(failOnOverflow: Bool = false, write: @escaping (Int64, [Int16], Int64) throws -> Void) {
        self.failOnOverflow = failOnOverflow
        self.write = write
    }

    private struct DelayedPacket {
        let segment: Segment
        let samples: [Float]
        let channels: Int
        let start, end, latency: Int64
        var renderedThrough: Int64?
    }

    private var delayed: ArraySlice<DelayedPacket> = []
    private var queuedSamples = 0
    private var queuedUS: Int64 = 0
    struct Overflow {
        let startUS: Int64
        let endUS: Int64?
    }
    private var overflows: [Overflow] = []

    func noteOverflow(at start: Int64, until end: Int64? = nil) {
        guard !failOnOverflow else { return }
        if let last = overflows.last, last.endUS == start {
            overflows[overflows.count - 1] = Overflow(startUS: last.startUS, endUS: end)
        } else {
            overflows.append(Overflow(startUS: start, endUS: end))
        }
    }

    func takeOverflows() -> [Overflow] {
        defer { overflows.removeAll(keepingCapacity: true) }
        return overflows
    }

    func accept(_ input: UnsafeBufferPointer<Float>, channels: Int, start: Int64, end: Int64,
                latency: Int64 = 0, clock: CaptureClock, access: CaptureClock? = nil) throws {
        if inputPackets == 0 { firstPacket = (start, start + latency) }
        lastPacketEndUS = end + latency
        segmentReceivedPackets = true
        inputPackets += 1
        if latency == 0 && delayed.isEmpty {
            presenting = segment
            try render(input, channels: channels, start: start, end: end, latency: latency, clock: clock, access: access)
            return
        }
        // Only the mono tap needs to wait for its presentation time. Keep at most
        // three seconds at the maximum supported rate, including writer scheduling.
        guard queuedUS + (end - start) <= 3_000_000, queuedSamples + input.count <= 3 * 192_000 else {
            if failOnOverflow { throw ProbeFailure("presentation-queue-full") }
            noteOverflow(at: start + latency, until: end + latency)
            return
        }
        queuedUS += end - start
        delayed.append(.init(segment: segment, samples: Array(input), channels: channels, start: start, end: end, latency: latency))
        queuedSamples += input.count
    }

    func present(through now: Int64, clock: CaptureClock, access: CaptureClock?) throws {
        while let first = delayed.first, clock.phase == .stopped || first.end + first.latency <= now {
            _ = delayed.popFirst()
            queuedSamples -= first.samples.count
            queuedUS -= first.end - first.start
            presenting = first.segment
            try first.samples.withUnsafeBufferPointer {
                try render($0, channels: first.channels, start: first.start, end: first.end,
                           latency: first.latency, clock: clock, access: access, from: first.renderedThrough)
            }
        }
        // The first queued buffer may straddle the wake stamp. Its prefix belongs
        // before the gap even when its final samples are not due for presentation.
        if let first = delayed.first, let wake = clock.sleeps.last?.hostUS,
           (first.renderedThrough ?? (first.start + first.latency)) < wake, wake < first.end + first.latency {
            presenting = first.segment
            try first.samples.withUnsafeBufferPointer {
                try render($0, channels: first.channels, start: first.start, end: first.end,
                           latency: first.latency, clock: clock, access: access, from: first.renderedThrough, through: wake)
            }
            delayed[delayed.startIndex].renderedThrough = wake
        }
        // Release storage for consumed packets even during a long continuous run.
        if delayed.startIndex >= 256 { delayed = ArraySlice(Array(delayed)) }
    }

    private func render(_ input: UnsafeBufferPointer<Float>, channels: Int, start: Int64, end: Int64,
                        latency: Int64, clock: CaptureClock, access: CaptureClock?, from lower: Int64? = nil, through upper: Int64? = nil) throws {
        guard let source = Span(start, end) else { return }
        let count = input.count / channels
        let hostUS = start + latency
        let sampleRate = Double(count) * 1e6 / Double(source.durationUS)
        let allowed = access?.recordingIntervals(in: source) ?? [source]
        let intervals = allowed.compactMap {
            Span(max($0.startUS + latency, lower ?? .min), min($0.endUS + latency, upper ?? .max))
        }.flatMap { buffer in
            let parts = clock.recordingIntervals(in: buffer)
            if parts.contains(where: { $0 != buffer }) { splitPackets += 1 }
            return parts
        }
        let permitted = access.map { gate in intervals.flatMap { gate.recordingIntervals(in: $0) } } ?? intervals
        for interval in permitted {
            guard let position = clock.position(of: interval.startUS) else { continue }
            let start = Self.frame(at: position)
            let end = Self.frame(at: position + interval.durationUS)
            if renderedSegment != presenting.number {
                previousSegmentEnd = nextFrame
                renderedSegment = presenting.number
            }
            let clippedEnd = min(previousSegmentEnd, end)
            if start < clippedEnd {
                if let last = discardedFrames.last, last.upperBound == start {
                    discardedFrames[discardedFrames.count - 1] = last.lowerBound..<clippedEnd
                } else {
                    discardedFrames.append(start..<clippedEnd)
                }
            }
            let firstFrame = max(nextFrame, start)
            guard firstFrame < end else { continue }
            // Restrict the source index to active samples, even at a sub-frame pause.
            let lower = max(0, Int(ceil(Double(interval.startUS - hostUS) * sampleRate / 1e6)))
            let upper = min(count, Int(ceil(Double(interval.endUS - hostUS) * sampleRate / 1e6)))
            guard lower < upper else { continue }
            var samples = [Int16]()
            samples.reserveCapacity(Int(end - firstFrame))
            for frame in firstFrame..<end {
                let offsetUS = Double(frame) * 1e6 / Double(Self.rate) - Double(position)
                let source = min(upper - 1, max(lower, Int(((Double(interval.startUS - hostUS) + offsetUS)
                    * sampleRate / 1e6).rounded())))
                var mono: Float = 0
                for ch in 0..<channels { mono += input[source * channels + ch] }
                mono /= Float(channels)
                let value = mono.isFinite ? Int16((max(-1, min(1, mono)) * 32767).rounded()) : 0
                samples.append(value.littleEndian)
                if value != 0 { nonzero += 1 }
            }
            presentedStartUS = interval.startUS + (firstFrame - start) * 125 / 3
            try write(firstFrame, samples, latency)
            nextFrame = end
        }
    }

}
