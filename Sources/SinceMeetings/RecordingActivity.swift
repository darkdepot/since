import Foundation
import os

/// Each recording session or processing attempt owns a separate, idempotent assertion.
package final class RecordingActivity: Sendable {
    private let release: OSAllocatedUnfairLock<(() -> Void)?>

    package init(end: @escaping () -> Void) {
        release = OSAllocatedUnfairLock(uncheckedState: end)
    }

    package static func begin() -> RecordingActivity {
        begin(reason: "Whispr call recording")
    }

    package static func beginProcessing() -> RecordingActivity {
        begin(reason: "Whispr meeting processing")
    }

    private static func begin(reason: String) -> RecordingActivity {
        let process = ProcessInfo.processInfo
        let assertion = process.beginActivity(options: .userInitiated, reason: reason)
        return RecordingActivity { process.endActivity(assertion) }
    }

    package func end() {
        release.withLockUnchecked { action in
            action?()
            action = nil
        }
    }

    deinit { end() }
}
