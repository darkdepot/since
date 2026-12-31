import Foundation
import Observation
import SinceCapture
import SinceMeetings

/// Core Audio numbers are valid only for this snapshot. Persist UIDs in the Since domain.
struct RecordingDevices: Sendable, Equatable {
    struct Device: Sendable, Equatable {
        let id: UInt32
        let uid: String
        let name: String
    }

    var microphones: [Device]
    var outputs: [Device]
    var microphoneAccess: MicrophoneAccess
    var macAccess: Int?

    static func read() async -> Self {
        let inputs = await RecordingInputs.read()
        let microphones = inputs.microphones.compactMap { mic in
            mic.uid.map { Device(id: mic.id, uid: $0, name: mic.name) }
        }
        let builtIn = inputs.microphones.first(where: \.builtIn)?.id
        let outputs = await PlaybackOutput.available()
        return Self(microphones: microphones.sorted { $0.id == builtIn && $1.id != builtIn },
                    outputs: outputs.map { Device(id: $0.id, uid: $0.uid, name: $0.name) },
                    microphoneAccess: inputs.microphoneAccess, macAccess: inputs.macAccessCode)
    }
}

@MainActor @Observable final class RecordingPreferences {
    enum Failure: Error { case microphoneUnavailable, microphoneDenied, macAudioDenied, outputUnavailable }
    static let microphoneUIDKey = "meetRecordingMicrophoneUID"
    static let outputUIDKey = "meetPlaybackOutputUID"
    static let meetingRemindersKey = "meetMeetingReminders"
    static let callDetectionKey = "meetCallDetection"
    static let stopAutomaticallyKey = "meetStopAutomatically"
    private let defaults: UserDefaults
    var microphoneUID: String? {
        didSet { defaults.set(microphoneUID, forKey: Self.microphoneUIDKey) }
    }
    var outputUID: String? {
        didSet { defaults.set(outputUID, forKey: Self.outputUIDKey) }
    }
    /// Notifications are on until the owner turns one off on the Recording page.
    var meetingReminders: Bool {
        didSet { defaults.set(meetingReminders, forKey: Self.meetingRemindersKey) }
    }
    var callDetection: Bool {
        didSet { defaults.set(callDetection, forKey: Self.callDetectionKey) }
    }
    var stopAutomatically: Bool {
        didSet {
            defaults.set(stopAutomatically, forKey: Self.stopAutomaticallyKey)
            if stopAutomatically && !oldValue { stopRestarts += 1 }
        }
    }
    /// Counts each switch back on, so even a quick off and on restarts an open question.
    @ObservationIgnored private(set) var stopRestarts = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        microphoneUID = defaults.string(forKey: Self.microphoneUIDKey)
        outputUID = defaults.string(forKey: Self.outputUIDKey)
        meetingReminders = defaults.object(forKey: Self.meetingRemindersKey) as? Bool ?? true
        callDetection = defaults.object(forKey: Self.callDetectionKey) as? Bool ?? true
        stopAutomatically = defaults.object(forKey: Self.stopAutomaticallyKey) as? Bool ?? true
    }

    func microphone(in devices: RecordingDevices) -> RecordingDevices.Device? {
        guard let microphoneUID else { return devices.microphones.first }
        return devices.microphones.first { $0.uid == microphoneUID }
    }

    /// The first undetermined access request belongs to the explicit start, never the settings page.
    func start<Session>(using devices: RecordingDevices, _ start: (UInt32) async throws -> Session) async throws -> Session {
        guard devices.microphoneAccess != .denied else { throw Failure.microphoneDenied }
        guard devices.macAccess != 1 else { throw Failure.macAudioDenied }
        guard let mic = microphone(in: devices) else { throw Failure.microphoneUnavailable }
        return try await start(mic.id)
    }

    func start(in store: MeetingStore) async throws -> CallRecording {
        try await start(using: RecordingDevices.read()) { id in
            try await CallRecording.start(microphoneID: id, store: store)
        }
    }

    func outputDeviceID(in devices: RecordingDevices) throws -> UInt32? {
        guard let outputUID else { return nil }
        guard let output = devices.outputs.first(where: { $0.uid == outputUID }) else { throw Failure.outputUnavailable }
        return output.id
    }
}
