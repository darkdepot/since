import WhisprCore

package enum RecordingDeadline: Hashable, Sendable {
    case part(Channel), checkpoint(Channel), close, database(Channel?), drain, expiryRetry, deviceFlush, playbackCompletion

    package var duration: Duration {
        switch self {
        case .part, .checkpoint, .drain: .seconds(4)
        case .close: .seconds(8)
        case .database: .seconds(3)
        case .expiryRetry: .seconds(30)
        case .deviceFlush: .milliseconds(300)
        case .playbackCompletion: .seconds(3)
        }
    }
}

package protocol RecordingDeadlineClock: Sendable {
    var now: SuspendingClock.Instant { get }
    func sleep(until deadline: SuspendingClock.Instant, tolerance: Duration?) async throws
    func didArm(_ timer: RecordingDeadline, until deadline: SuspendingClock.Instant)
}

extension RecordingDeadlineClock {
    package func deadline(for timer: RecordingDeadline, from start: SuspendingClock.Instant? = nil) -> SuspendingClock.Instant {
        let deadline = (start ?? now) + timer.duration
        didArm(timer, until: deadline)
        return deadline
    }
}

extension SuspendingClock: RecordingDeadlineClock {
    package func didArm(_ timer: RecordingDeadline, until deadline: Instant) {}
}
