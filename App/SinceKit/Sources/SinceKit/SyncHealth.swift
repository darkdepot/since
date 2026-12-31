import Foundation

/// A background source's last failure and when it happened, kept across launches
/// (calendar reconcile or Plaud). Cleared by the next success.
public struct SyncFailure: Codable, Equatable, Sendable {
    public let message: String
    public let date: Date
    public init(message: String, date: Date) { self.message = message; self.date = date }
}

/// The Plaud sync health shown by the sidebar, Meetings sync button, and Settings › General.
/// A Mac that has never connected Plaud and stops because sign-in or the Plaud tool is missing
/// stays `.notConnected`, never a recorded sync failure.
public enum PlaudSyncState: Equatable, Sendable {
    case notConnected
    case ready
    case failed(SyncFailure)

    public var failure: SyncFailure? {
        if case .failed(let failure) = self { return failure }
        return nil
    }
}

/// A recording whose transcript failed on its own (`PlaudError.isRecordingScoped`), kept
/// across launches so Settings › Integrations still lists it and the next sync retries it.
public struct StoredUnreadableRecording: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let start: Date
    public let duration: TimeInterval
    public let reason: String
    init(_ recording: PlaudRecording, reason: PlaudError) {
        id = recording.id; name = recording.name; start = recording.start; duration = recording.duration
        self.reason = reason.recordingScopedCode ?? "unreadableTranscript"
    }
    var recording: PlaudRecording? { try? PlaudRecording(id: id, name: name, start: start, duration: duration) }
    var error: PlaudError { PlaudError(recordingScopedCode: reason) ?? .unreadableTranscript }
}

extension PlaudError {
    /// A stable name for the recording-scoped failures; nil for every other error.
    var recordingScopedCode: String? {
        switch self {
        case .unreadableTranscript: "unreadableTranscript"
        case .incompleteTranscript: "incompleteTranscript"
        case .timeout: "timeout"
        case .processFailed: "processFailed"
        case .outputTooLarge: "outputTooLarge"
        case .recordingNotFound: "recordingNotFound"
        default: nil
        }
    }
    init?(recordingScopedCode code: String) {
        let all: [PlaudError] = [.unreadableTranscript, .incompleteTranscript, .timeout, .processFailed, .outputTooLarge, .recordingNotFound]
        guard let match = all.first(where: { $0.recordingScopedCode == code }) else { return nil }
        self = match
    }
    /// True when sync stops only because Plaud is not signed in or its tool is not installed yet.
    var isUnconnectedSetupError: Bool {
        switch self {
        case .notSignedIn, .toolMissing, .nodeMissing, .versionMismatch: true
        default: false
        }
    }
    /// Localized descriptions of `isUnconnectedSetupError`, including legacy strings from earlier
    /// builds, used to clear stale failures persisted before Plaud was ever connected.
    static let unconnectedDescriptions: Set<String> = Set([
        PlaudError.notSignedIn.localizedDescription,
        PlaudError.toolMissing.localizedDescription,
        PlaudError.nodeMissing.localizedDescription,
        PlaudError.versionMismatch(expected: PlaudRuntime.mcpVersion).localizedDescription,
        PlaudError.legacyToolSyncFailureMessage,
        PlaudError.legacySinceToolSyncFailureMessage,
        PlaudError.legacyToolSetupMessage,
        "Node.js was not found. Install Node.js 20 or later, then reopen Meet.",
        "The Plaud MCP tool was not found. Install @plaud-ai/mcp@\(PlaudRuntime.mcpVersion) globally, then reopen Meet.",
        "Meet requires @plaud-ai/mcp@\(PlaudRuntime.mcpVersion). Ask the owner to install that version globally."
    ])
    static func isUnconnectedFailureMessage(_ message: String) -> Bool {
        unconnectedDescriptions.contains(message)
            || message.hasPrefix("Meet requires @plaud-ai/mcp@")
            || message.hasPrefix("Since requires @plaud-ai/mcp@")
    }
}

extension UserDefaults {
    func defaultsDecoded<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    func defaultsEncode<Value: Encodable>(_ value: Value?, forKey key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else { removeObject(forKey: key); return }
        set(data, forKey: key)
    }
}

/// Which background source needs the owner, for the quiet sidebar hint.
enum SyncIssue: Equatable {
    case agent, calendar, plaud
    var title: String {
        switch self {
        case .agent: "Agent offline"
        case .calendar: "Calendar error"
        case .plaud: "Plaud error"
        }
    }
}
