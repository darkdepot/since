import Foundation

/// Counts `body` evaluations of the window's main views while a test records.
/// Off by default: one Bool check per body, no allocation.
@MainActor enum MeetRenderProbe {
    private(set) static var recording = false
    private(set) static var counts: [String: Int] = [:]
    static func start() { counts = [:]; recording = true }
    @discardableResult static func stop() -> [String: Int] { recording = false; return counts }
    /// `let _ = MeetRenderProbe.hit("Name")` at the top of a body.
    @inline(__always) static func hit(_ name: StaticString) {
        guard recording else { return }
        counts["\(name)", default: 0] += 1
    }
}
