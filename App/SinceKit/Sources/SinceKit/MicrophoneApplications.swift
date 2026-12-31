import Darwin
import Foundation
import SinceCapture

struct MicrophoneApplication: Hashable, Sendable {
    let bundleID: String
    let name: String
}

struct MicrophoneApplicationResolver {
    private static let serviceOwners = [
        "com.apple.avconferenced": "com.apple.FaceTime",
        "us.zoom.CptHost": "us.zoom.xos",
        "org.mozilla.plugincontainer": "org.mozilla.firefox",
        "com.apple.WebKit.GPU": "com.apple.Safari",
        "com.apple.WebKit.WebContent": "com.apple.Safari"
    ]

    static let excludedAppsDefaultsKey = "ExcludedMicrophoneApps"

    static let excludedPrefixes = [
        AppIdentity.releaseBundleIdentifier, // Includes Since Dev.
        "com.electron.wispr-flow",
        "com.superduper.superwhisper",
        "com.goodsnooze.MacWhisper",
        "com.prakashjoshipax.VoiceInk",
        "ai.plaud.desktop.plaud",
        "com.apple.accessibility.heard",
        "com.apple.CoreSpeech",
        "com.apple.assistantd",
        "com.apple.cmio.ContinuityCaptureAgent",
        "com.apple.replayd",
        "com.apple.iphonesimulator",
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.openai.codex"
    ]

    static func userExcludedPrefixes(defaults: UserDefaults = .standard) -> [String] {
        guard let raw = defaults.object(forKey: excludedAppsDefaultsKey) else { return [] }
        let values: [String]
        if let list = raw as? [String] {
            values = list
        } else if let list = raw as? [Any] {
            values = list.compactMap { $0 as? String }
        } else if let single = raw as? String {
            values = [single]
        } else {
            return []
        }
        return values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func excludedPrefixes(defaults: UserDefaults = .standard) -> [String] {
        excludedPrefixes + userExcludedPrefixes(defaults: defaults)
    }

    struct Activity: Equatable, Sendable {
        var input: Set<MicrophoneApplication> = []
        var output: Set<MicrophoneApplication> = []
    }

    let apps: [pid_t: MicrophoneApplication]
    let responsible: ((pid_t) -> pid_t?)?
    let parent: (pid_t) -> pid_t?

    func activity(using processes: [AudioProcessActivity], ownPID: pid_t = getpid(),
                  excluding prefixes: [String]? = nil,
                  defaults: UserDefaults = .standard) -> Activity {
        let activePrefixes = prefixes ?? Self.excludedPrefixes(defaults: defaults)
        func excluded(_ id: String) -> Bool {
            activePrefixes.contains { matches(id, prefix: $0) }
        }
        var input = [String: MicrophoneApplication]()
        var output = [String: MicrophoneApplication]()
        for process in processes where (process.isRunningInput || process.isRunningOutput) && process.pid != ownPID {
            guard let id = identifier(for: process), !excluded(id),
                  let app = resolve(process), !excluded(app.bundleID) else { continue }
            if process.isRunningInput { input[app.bundleID] = app }
            if process.isRunningOutput { output[app.bundleID] = app }
        }
        return Activity(input: Set(input.values), output: Set(output.values))
    }

    func applications(using processes: [AudioProcessActivity], ownPID: pid_t = getpid(),
                      excluding prefixes: [String]? = nil,
                      defaults: UserDefaults = .standard) -> Set<MicrophoneApplication> {
        activity(using: processes, ownPID: ownPID, excluding: prefixes, defaults: defaults).input
    }

    private func identifier(for process: AudioProcessActivity) -> String? {
        process.bundleID.isEmpty ? apps[process.pid]?.bundleID : process.bundleID
    }

    func resolve(_ process: AudioProcessActivity) -> MicrophoneApplication? {
        guard let id = identifier(for: process) else { return nil }
        if let pid = responsible?(process.pid), pid != process.pid, let app = apps[pid] {
            return app
        }

        var visited: Set = [process.pid]
        var next = process.parentPID
        while let pid = next, pid > 1, visited.insert(pid).inserted {
            if let app = apps[pid] { return app }
            next = parent(pid)
        }

        if let owner = Self.serviceOwners[id] {
            return apps.values.first { $0.bundleID == owner }
        }
        return apps.values.lazy.filter { matches(id, prefix: $0.bundleID) }
            .max { $0.bundleID.count < $1.bundleID.count }
    }

    private func matches(_ id: String, prefix: String) -> Bool {
        id == prefix || id.hasPrefix(prefix + ".")
    }
}
