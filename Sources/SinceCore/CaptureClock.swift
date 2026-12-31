/// Maps both tracks into one active timeline. Host timestamps are in microseconds
/// after converting device host ticks to the same monotonic timebase.
public struct CaptureClock: Sendable {
    public enum Phase: Equatable, Sendable { case recording, paused, stopped }
    public enum ClockError: Error, Equatable { case invalidTransition, invalidTimestamp }

    public let origin: Int64
    public private(set) var phase: Phase = .recording
    public private(set) var stoppedAt: Int64?
    package struct Sleep: Sendable {
        package let hostUS: Int64
        package let interval: Span
        package let fallbackFromUS: Int64?
    }
    package private(set) var sleeps: [Sleep] = []

    package mutating func insertSleep(at hostUS: Int64, durationUS: Int64, fallbackFromUS: Int64? = nil) {
        guard phase == .recording, let start = position(of: hostUS),
              let interval = Span(start, start + durationUS) else { return }
        sleeps.append(Sleep(hostUS: hostUS, interval: interval, fallbackFromUS: fallbackFromUS))
    }

    private var pauses: [Span] = []
    private var pausedAt: Int64?
    private var lastEvent: Int64

    public init(startUS: Int64) throws {
        guard startUS >= 0 else { throw ClockError.invalidTimestamp }
        origin = startUS
        lastEvent = startUS
    }

    public mutating func pause(at hostUS: Int64) throws {
        guard phase == .recording else { throw ClockError.invalidTransition }
        try advance(to: hostUS)
        pausedAt = hostUS
        phase = .paused
    }

    public mutating func resume(at hostUS: Int64) throws {
        guard phase == .paused, let since = pausedAt else { throw ClockError.invalidTransition }
        try advance(to: hostUS)
        if let gap = Span(since, hostUS) { pauses.append(gap) }
        pausedAt = nil
        phase = .recording
    }

    /// Stop is idempotent. A trailing pause contributes no active time.
    @discardableResult
    public mutating func stop(at hostUS: Int64) throws -> Int64 {
        if let stoppedAt { return elapsed(until: stoppedAt) }
        try advance(to: hostUS)
        let end = pausedAt ?? hostUS
        stoppedAt = end
        pausedAt = nil
        phase = .stopped
        return elapsed(until: end)
    }

    /// Late callbacks are classified by their timestamp, never their delivery order.
    /// Split buffers at pause boundaries before using this for individual sample positions.
    public func position(of hostUS: Int64) -> Int64? {
        guard hostUS >= origin else { return nil }
        if let pausedAt, hostUS >= pausedAt { return nil }
        if let stoppedAt, hostUS >= stoppedAt { return nil }
        if pauses.contains(where: { $0.startUS <= hostUS && hostUS < $0.endUS }) { return nil }
        return elapsed(until: hostUS)
    }

    /// Active host-time intervals within one input buffer, including late deliveries.
    public func recordingIntervals(in buffer: Span) -> [Span] {
        var cursor = max(origin, buffer.startUS)
        let end = min(buffer.endUS, pausedAt ?? stoppedAt ?? buffer.endUS)
        var result: [Span] = []
        for pause in pauses where pause.endUS > cursor && pause.startUS < end {
            if let active = Span(cursor, min(pause.startUS, end)) { result.append(active) }
            cursor = max(cursor, pause.endUS)
        }
        if let active = Span(cursor, end) { result.append(active) }
        guard !sleeps.isEmpty else { return result }
        return result.flatMap { active -> [Span] in
            var start = active.startUS
            var parts: [Span] = []
            for sleep in sleeps where start < sleep.hostUS && sleep.hostUS < active.endUS {
                parts.append(Span(start, sleep.hostUS)!)
                start = sleep.hostUS
            }
            parts.append(Span(start, active.endUS)!)
            return parts
        }
    }

    private func elapsed(until hostUS: Int64) -> Int64 {
        let sleepUS = sleeps.reduce(Int64(0)) { $0 + ($1.hostUS <= hostUS ? $1.interval.durationUS : 0) }
        return pauses.reduce(hostUS - origin + sleepUS) { time, pause in
            time - (pause.endUS <= hostUS ? pause.durationUS : 0)
        }
    }

    private mutating func advance(to hostUS: Int64) throws {
        guard hostUS >= lastEvent else { throw ClockError.invalidTimestamp }
        lastEvent = hostUS
    }
}

extension CaptureClock {
    /// The visible duration freezes at Pause or Stop, including while late buffers drain.
    public func elapsedUS(at hostUS: Int64) -> Int64 {
        elapsed(until: max(origin, min(hostUS, pausedAt ?? stoppedAt ?? hostUS)))
    }
}
