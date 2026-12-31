import Foundation
import Observation
import SinceMeetings

@MainActor @Observable final class RecordingSettings {
    let preferences: RecordingPreferences
    let models: SpeechModels
    let directory: URL
    let voiceNamingEnabled: Bool
    private(set) var devices: RecordingDevices?
    private(set) var size = "Measuring…"

    static func root(bundleID: String?, data: URL) -> URL? {
        let root: URL
        switch (bundleID, data.lastPathComponent) {
        case (AppIdentity.releaseBundleIdentifier, AppIdentity.releaseDataDirectoryName):
            root = data.deletingLastPathComponent().appending(path: EngineDirectory.rootName)
        case (AppIdentity.devBundleIdentifier, AppIdentity.devDataDirectoryName):
            root = data.appending(path: AppIdentity.devRecordingDirectoryName)
        default: return nil
        }
        for folder in [data, root] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) != nil { return nil }
        }
        return root
    }

    static func live(bundleID: String? = Bundle.main.bundleIdentifier,
                     data: URL = AppIdentity.dataDirectory) -> RecordingSettings? {
        guard let root = root(bundleID: bundleID, data: data) else { return nil }
        let voiceNaming = AppIdentity.voiceNamingEnabled(forBundleIdentifier: bundleID)
        return RecordingSettings(root: root, preferences: RecordingPreferences(),
                                 models: SpeechModels(root: root, voiceNamingEnabled: voiceNaming),
                                 voiceNamingEnabled: voiceNaming)
    }

    init(root: URL, preferences: RecordingPreferences, models: SpeechModels,
         voiceNamingEnabled: Bool = false) {
        directory = root.appending(path: "Meetings")
        self.preferences = preferences
        self.models = models
        self.voiceNamingEnabled = voiceNamingEnabled
    }

    func openLibrary(continuations: Set<UUID> = []) async throws -> MeetingStore {
        let catalog = try EngineDirectory(root: directory.deletingLastPathComponent())
        return try await MeetingStore.open(in: catalog, continuations: continuations)
    }

    func refreshDevices(_ snapshot: RecordingDevices) {
        if devices != snapshot { devices = snapshot }
    }

    func measure() async {
        do {
            let bytes = try await Self.recordingBytes(in: directory)
            if !Task.isCancelled { size = StorageUsage.text(bytes) }
        } catch {
            if !Task.isCancelled { size = "Unavailable" }
        }
    }

    /// Measure only the meeting tree. Models, scratch data, probes and links are excluded.
    nonisolated static func recordingBytes(in folder: URL) async throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        do {
            let root = try folder.resourceValues(forKeys: keys)
            guard root.isDirectory == true, root.isSymbolicLink != true else { throw CocoaError(.fileReadUnknown) }
        } catch CocoaError.fileReadNoSuchFile { return 0 }
        var failure: Error?
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                        errorHandler: { _, error in failure = error; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var bytes: Int64 = 0
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            let info = try file.resourceValues(forKeys: keys)
            guard info.isSymbolicLink != true, info.isRegularFile == true else { continue }
            guard let length = info.fileSize else { throw CocoaError(.fileReadUnknown) }
            bytes += Int64(length)
        }
        if let failure { throw failure }
        return bytes
    }
}
