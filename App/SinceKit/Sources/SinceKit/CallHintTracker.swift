import Foundation

/// Count only intervals bounded by successful samples. Keep first sighting
/// separately so an unavailable interval can't turn two arrivals into a tie.
struct MicrophoneActivity {
    static let holdDelay = Duration.seconds(7)
    static let releaseDelay = Duration.seconds(8)
    /// These apps take the microphone only for a call, so two seconds are enough.
    static let callHoldDelay = Duration.seconds(2)
    static let callApps: Set<String> = [
        "com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary", "us.zoom.xos",
        "com.microsoft.teams", "com.microsoft.teams2", "com.apple.FaceTime",
        "Cisco-Systems.Spark", "com.webex.meetingmanager"
    ]

    static func holdDelay(for app: MicrophoneApplication) -> Duration {
        callApps.contains(app.bundleID) ? callHoldDelay : holdDelay
    }
    private struct Holder {
        let app: MicrophoneApplication
        let firstSeen: SuspendingClock.Instant
        let since: Duration
    }

    private var holders: [String: Holder] = [:]
    private var lastRead: SuspendingClock.Instant?
    private(set) var observed = Duration.zero
    var available: Bool { lastRead != nil }

    func contains(_ app: MicrophoneApplication) -> Bool {
        holders[app.bundleID] != nil
    }

    var qualified: [MicrophoneApplication] { qualified(after: .zero) }

    /// Holders counted only from `floor` on, for example from the end of a recording.
    func qualified(after floor: Duration) -> [MicrophoneApplication] {
        guard available else { return [] }
        return holders.values.filter { observed - max($0.since, floor) >= Self.holdDelay(for: $0.app) }.sorted {
            if $0.firstSeen != $1.firstSeen { return $0.firstSeen < $1.firstSeen }
            if $0.app.name != $1.app.name { return $0.app.name < $1.app.name }
            return $0.app.bundleID < $1.app.bundleID
        }.map(\.app)
    }

    mutating func read(_ sample: MicrophoneSample, at now: SuspendingClock.Instant) {
        guard case .applications(let apps, _) = sample else {
            lastRead = nil
            return
        }
        if let lastRead { observed += now - lastRead }
        lastRead = now
        let previous = holders
        holders.removeAll(keepingCapacity: true)
        for app in apps {
            let prior = previous[app.bundleID]
            holders[app.bundleID] = Holder(app: app, firstSeen: prior?.firstSeen ?? now, since: prior?.since ?? observed)
        }
    }
}

struct CallHint: Identifiable, Equatable {
    let id = UUID()
    let application: MicrophoneApplication
}

struct CallHintTracker {
    private var activity = MicrophoneActivity()
    private var idleSince: Duration?
    private var released: [String: Duration] = [:]
    /// A dismissed hint or a stopped call: not offered again until the app releases the microphone.
    private var muted: Set<MicrophoneApplication> = []
    private(set) var hints: [CallHint] = []

    // A visible hint survives a short dropout. Manual starts require a current holder.
    var manualApplication: MicrophoneApplication? { activity.qualified.first }

    // A manual restart can use a continuous hold across Stop. A new hint
    // counts only the hold observed outside the recording.
    mutating func recordingStarted() {
        idleSince = nil
        released.removeAll()
        hints.removeAll()
    }

    /// Only a current hold is muted: an app that already let go starts a new call next time.
    mutating func mute(_ app: MicrophoneApplication) {
        if activity.contains(app) { muted.insert(app) }
        hints.removeAll { $0.application.bundleID == app.bundleID }
        released[app.bundleID] = nil
    }

    mutating func read(_ sample: MicrophoneSample, at now: SuspendingClock.Instant, recording: Bool = false) {
        activity.read(sample, at: now)
        guard activity.available else { return }
        // Released and taken again is a new call.
        muted = muted.filter { activity.contains($0) }
        guard !recording else { return }
        let idleSince = idleSince ?? activity.observed
        self.idleSince = idleSince
        hints.removeAll { hint in
            let app = hint.application
            if activity.contains(app) {
                released[app.bundleID] = nil
                return false
            }
            if released[app.bundleID] == nil { released[app.bundleID] = activity.observed }
            guard let since = released[app.bundleID],
                  activity.observed - since >= MicrophoneActivity.releaseDelay else { return false }
            released[app.bundleID] = nil
            return true
        }
        for app in activity.qualified(after: idleSince)
        where !muted.contains(where: { $0.bundleID == app.bundleID })
            && !hints.contains(where: { $0.application.bundleID == app.bundleID }) {
            hints.append(CallHint(application: app))
        }
    }
}
