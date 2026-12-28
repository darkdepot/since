import Foundation

/// Validated build-time Sparkle configuration read from the app bundle's Info.plist.
/// Updates stay disabled in Debug builds, unit-test hosts, and builds missing a valid
/// HTTPS feed URL or 32-byte base64 Ed25519 public key.
public struct AppUpdateConfiguration: Equatable, Sendable {
    public static let feedURLKey = "SUFeedURL"
    public static let publicEDKey = "SUPublicEDKey"
    public static let enableAutomaticChecksKey = "SUEnableAutomaticChecks"
    public static let automaticallyUpdateKey = "SUAutomaticallyUpdate"
    public static let enableSystemProfilingKey = "SUEnableSystemProfiling"

    public let feedURL: URL
    public let publicEDKey: String

    public init(feedURL: URL, publicEDKey: String) {
        self.feedURL = feedURL
        self.publicEDKey = publicEDKey
    }

    public static func resolve(
        infoDictionary: [String: Any]?,
        isDebug: Bool,
        isUnitTesting: Bool = false
    ) -> AppUpdateConfiguration? {
        guard !isDebug, !isUnitTesting, let infoDictionary else { return nil }
        guard let rawFeed = (infoDictionary[feedURLKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFeed.isEmpty,
              !rawFeed.contains("$("),
              !rawFeed.contains(where: \.isWhitespace),
              let feedURL = URL(string: rawFeed),
              feedURL.scheme?.lowercased() == "https",
              let host = feedURL.host, !host.isEmpty else {
            return nil
        }
        guard let rawKey = (infoDictionary[publicEDKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawKey.isEmpty,
              !rawKey.contains("$("),
              let keyData = Data(base64Encoded: rawKey),
              keyData.count == 32 else {
            return nil
        }
        return AppUpdateConfiguration(feedURL: feedURL, publicEDKey: rawKey)
    }
}

/// Postpones Sparkle update relaunches while a recording is active, paused, starting, or saving,
/// and resumes the deferred relaunch once the recording is safely saved.
@MainActor public final class AppUpdateRelaunchCoordinator {
    private let isRecordingProtected: () -> Bool
    private var postponedRelaunch: (() -> Void)?

    public var hasPostponedRelaunch: Bool { postponedRelaunch != nil }

    public init(isRecordingProtected: @escaping () -> Bool) {
        self.isRecordingProtected = isRecordingProtected
    }

    /// Mirrors `SPUUpdaterDelegate.updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`.
    /// Returns `true` to delay relaunch until recording finishes saving, or `false` to proceed now.
    public func shouldPostponeRelaunch(untilInvoking installHandler: @escaping () -> Void) -> Bool {
        guard isRecordingProtected() else {
            postponedRelaunch = nil
            return false
        }
        postponedRelaunch = installHandler
        return true
    }

    /// Resumes any postponed relaunch once recording is no longer active, paused, starting, or saving.
    public func recordingProtectionChanged() {
        guard !isRecordingProtected(), let handler = postponedRelaunch else { return }
        postponedRelaunch = nil
        handler()
    }

    /// Drops a pending relaunch handler when an update cycle finishes or aborts.
    public func updateCycleFinished() {
        postponedRelaunch = nil
    }
}
