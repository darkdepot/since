import CoreAudio
import Darwin

/// Host and continuous time share a tick scale. Only continuous time advances during sleep.
package struct RecordingTime: Sendable {
    package struct Sample: Sendable {
        package let absoluteUS: Int64
        package let continuousUS: Int64

        package init(absoluteUS: Int64, continuousUS: Int64) {
            self.absoluteUS = absoluteUS
            self.continuousUS = continuousUS
        }
    }

    let sample: @Sendable () -> Sample
    let wakeUS: @Sendable () -> Int64?
    var waitForNextRead: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(4)) }

    package static let system = Self(sample: {
        Sample(absoluteUS: microseconds(mach_absolute_time()), continuousUS: microseconds(mach_continuous_time()))
    }, wakeUS: {
        var ticks: UInt64 = 0
        var size = MemoryLayout.size(ofValue: ticks)
        guard sysctlbyname("kern.wake_abs_time", &ticks, &size, nil, 0) == 0, size == MemoryLayout<UInt64>.size else { return nil }
        return microseconds(ticks)
    })

    private static func microseconds(_ ticks: UInt64) -> Int64 {
        Int64(AudioConvertHostTimeToNanos(ticks) / 1000)
    }
}
