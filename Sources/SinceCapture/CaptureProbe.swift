import AVFoundation
import CoreAudio
import os
import Foundation
import WhisprCaptureHAL
import WhisprCore
import WhisprMeetings

public enum ProbeScenario: String, CaseIterable, Sendable {
    case denial, short, hour, silence, initialSilence, revoke, noData, outputChange, microphone, pause, phrase, equipment
    public var seconds: Int {
        switch self {
        case .equipment: 130
        case .hour: 3600
        case .short: 600
        case .silence: 150
        case .initialSilence: 130
        case .outputChange, .revoke, .noData, .microphone: 60
        case .pause: 30
        case .denial, .phrase: 20
        }
    }
}

public enum ProbeCommand: Sendable { case pause, resume, stop }

private func hostUS(_ ticks: UInt64 = AudioGetCurrentHostTime()) -> Int64 {
    Int64(AudioConvertHostTimeToNanos(ticks) / 1000)
}

/// The journal queue owns the file and pending error. Permission IPC for a
/// window runs here so it cannot stall either the HAL callback or the WAV writer.
final class ProbeJournal: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Whispr.probe.journal")
    let permissionClock: OSAllocatedUnfairLock<CaptureClock>
    private var pendingError: Error?
    private let readPermission: @Sendable () -> ProbeAudioPermission
    private let handle: FileHandle
    init(directory: URL, readPermission: @escaping @Sendable () -> ProbeAudioPermission = ProbeAudioPermission.read) throws {
        permissionClock = OSAllocatedUnfairLock(initialState: try CaptureClock(startUS: 0))
        self.readPermission = readPermission
        let fd = open(directory.appending(path: "events.jsonl").path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ProbeFailure("open-events", errno) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    private func reading(origin: Int64?) -> [String: Int64] {
        let start = hostUS()
        let permission = readPermission()
        var values = permission.fields
        let end = hostUS()
        permissionClock.withLock { clock in
            if permission.denied && clock.phase == .recording { try? clock.pause(at: end) }
            if !permission.denied && clock.phase == .paused { try? clock.resume(at: end) }
        }
        values["audioCaptureReadHostUS"] = end
        values["audioCaptureReadHostStartUS"] = start
        if let origin {
            values["audioCaptureReadStartUS"] = start - origin
            values["audioCaptureReadEndUS"] = end - origin
        }
        return values
    }

    func writeStart() throws {
        var values = reading(origin: nil)
        values["independentInputs"] = 1
        values["systemMix"] = 1
        try write("start", values)
    }

    func writeWindow(_ counters: [String: Int64], origin: Int64) {
        queue.async { [self] in
            guard pendingError == nil else { return }
            var values = counters
            values.merge(reading(origin: origin)) { _, new in new }
            do { try append("window", values) }
            catch { pendingError = error }
        }
    }

    func flush() throws {
        try queue.sync { if let pendingError { throw pendingError } }
    }

    func write(_ event: String, _ values: [String: Int64]) throws {
        try queue.sync {
            if let pendingError { throw pendingError }
            try append(event, values)
        }
    }

    private func append(_ event: String, _ values: [String: Int64]) throws {
        var row: [String: Any] = values
        row["event"] = event
        var bytes = try JSONSerialization.data(withJSONObject: row)
        bytes.append(10)
        try handle.write(contentsOf: bytes)
    }
}

public enum CaptureProbe {
    public static func checkInput() throws {
        _ = try ProbeDeviceIO.builtInDevice(scope: kAudioDevicePropertyScopeInput)
    }

    private static func makeDirectory(_ name: String, in directory: LocalCallsDirectory) throws -> URL {
        let root = directory.probes.appending(path: "capture-system")
            .appending(path: name).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    public static func permissionInfo(in directory: LocalCallsDirectory) throws -> String {
        let begin = hostUS()
        let permission = ProbeAudioPermission.read()
        var values = permission.fields
        values["audioCaptureReadStartUS"] = begin
        values["audioCaptureReadEndUS"] = hostUS()
        let journal = try ProbeJournal(directory: makeDirectory("info", in: directory))
        try journal.write("info", values)
        return "AudioCapture: " + permission.description
    }

    /// The caller obtains a fresh human start for each invocation.
    public static func run(in directory: LocalCallsDirectory, scenario: ProbeScenario,
                           command: @Sendable () -> ProbeCommand?,
                           started: @Sendable () -> Void) async throws {
        let lock = try await RecordingLock.acquire()
        do {
            let selectedInput = try ProbeDeviceIO.builtInDevice(scope: kAudioDevicePropertyScopeInput)
            let root = try makeDirectory(scenario.rawValue, in: directory)
            let journal = try ProbeJournal(directory: root)
            do {
                try journal.writeStart()
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                try journal.write("permission", ["microphone": Int64(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)])
                try await record(allowed: allowed, selectedInput: selectedInput, calls: directory, directory: root, journal: journal,
                                 scenario: scenario, command: command, started: started)
            } catch {
                let failure = error as? ProbeFailure ?? ProbeFailure("writer-or-cancellation")
                try? journal.write(failure.operation, ["error": Int64(failure.status)])
                throw error
            }
        } catch {
            await lock.release()
            throw error
        }
        await lock.release()
    }

    private static func record(allowed: Bool, selectedInput: AudioObjectID, calls: LocalCallsDirectory, directory: URL,
                               journal: ProbeJournal, scenario: ProbeScenario,
                               command: @Sendable () -> ProbeCommand?, started: @Sendable () -> Void) async throws {
        let ae1 = scenario == .short || scenario == .hour
        let speaker = ae1 ? try ProbeDeviceIO.builtInDevice(scope: kAudioDevicePropertyScopeOutput) : nil
        let playback = try ProbePlayback(directory: calls, scenario: scenario, speakerUID: try speaker.map(ProbeDeviceIO.uid))
        var microphone: ProbeDeviceIO?
        var micStartError: ProbeFailure?
        if allowed {
            do { microphone = try ProbeDeviceIO(device: selectedInput, monoTap: false) }
            catch let error as ProbeFailure { micStartError = error }
        }
        defer { try? microphone?.stop() }
        let tap = ProbeSystemTap(markerSpeaker: speaker)
        let origin = hostUS()
        try journal.write("captureOrigin", ["hostUS": origin])
        let inputMonitor = try ProbeDefaultInputMonitor(selected: selectedInput, origin: origin, journal: journal)
        defer { withExtendedLifetime(inputMonitor) {} }
        let micDevice = microphone?.device
        let monitor = Task { await tap.monitor(microphone: micDevice, scenario: scenario, origin: origin, journal: journal) }
        let result: [String: Int64]
        do {
            result = try await writeTracks(microphone: microphone?.stream, micStartError: micStartError,
                                           systemAudio: tap.observation, origin: origin, directory: directory,
                                           journal: journal, scenario: scenario, playback: playback,
                                           speaker: speaker, command: command, started: started)
        } catch {
            monitor.cancel()
            try? microphone?.stop()
            await monitor.value
            throw error
        }
        monitor.cancel()
        var micStopError: ProbeFailure?
        do { try microphone?.stop() }
        catch let error as ProbeFailure { micStopError = error }
        await monitor.value
        if let micStopError { try journal.write("stop-mic", ["error": Int64(micStopError.status)]) }
        if let error = tap.observation.withLock({ $0.counters["remoteStopError"] }) {
            try journal.write("stop-remote", ["error": error])
        }
        try journal.write("closed", result)
    }

    static func writeTracks(microphone: ProbeStream?, micStartError: ProbeFailure?,
                            systemAudio: OSAllocatedUnfairLock<TapObservation>, origin: Int64,
                            directory: URL, journal: ProbeJournal, scenario: ProbeScenario,
                            playback: ProbePlayback? = nil, speaker: AudioObjectID? = nil,
                            command: @Sendable () -> ProbeCommand?,
                            started: @Sendable () -> Void) async throws -> [String: Int64] {
        let mic = try ProbeTrack(url: directory.appending(path: "mic.wav"))
        defer { try? mic.close(at: nil) }
        let remote = try ProbeTrack(url: directory.appending(path: "remote.wav"))
        defer { try? remote.close(at: nil) }
        var clock = try CaptureClock(startUS: origin)
        let end = origin + Int64(scenario.seconds) * 1_000_000
        var nextObservation = origin
        var automaticPause = false
        var automaticResume = false
        var finalUS: Int64?
        var stopWallUS: Int64 = 0
        var lastMicStart = Int64.min
        var lastRemoteStart = Int64.min

        func drain() throws {
            if let latest = try microphone?.drain(into: mic, clock: clock) { lastMicStart = latest }
            let stream = systemAudio.withLock { $0.stream }
            let access = journal.permissionClock.withLock { $0 }
            if let latest = try stream?.drain(into: remote, clock: clock, access: access) { lastRemoteStart = latest }
            try remote.present(through: hostUS(), clock: clock, access: access)
        }
        func observe(_ time: Int64) {
            let snapshot = systemAudio.withLock { $0 }
            var counters = snapshot.counters
            if let micStartError { counters["micStartError"] = Int64(micStartError.status) }
            counters["micReady"] = microphone == nil ? 0 : 1
            counters["tapReady"] = snapshot.stream == nil ? 0 : 1
            for (prefix, stream) in [("mic", microphone), ("remote", snapshot.stream)] {
                if let stream {
                    counters[prefix + "Rate"] = Int64(stream.rate)
                    counters[prefix + "LatencyUS"] = stream.inputLatencyUS
                    counters[prefix + "Callbacks"] = Int64(ProbeRingCallbacks(stream.ring))
                    counters[prefix + "Empty"] = Int64(ProbeRingEmpty(stream.ring))
                    counters[prefix + "Overruns"] = Int64(ProbeRingOverruns(stream.ring))
                    counters[prefix + "Invalid"] = Int64(ProbeRingInvalidPackets(stream.ring))
                }
            }
            counters["overruns"] = (counters["micOverruns"] ?? 0) + (counters["remoteOverruns"] ?? 0)
            counters["invalidPackets"] = (counters["micInvalid"] ?? 0) + (counters["remoteInvalid"] ?? 0)
            counters["wallUS"] = time - origin
            if lastRemoteStart != Int64.min { counters["remoteLastPacketUS"] = lastRemoteStart - origin }
            counters["micPackets"] = mic.inputPackets
            counters["remotePackets"] = remote.inputPackets
            counters["micNonzero"] = mic.nonzero
            counters["remoteNonzero"] = remote.nonzero
            counters["micGapFrames"] = mic.missing
            counters["remoteGapFrames"] = remote.missing
            journal.writeWindow(counters, origin: origin)
        }

        started()
        defer { playback?.stop() }
        try playback?.start()
        let selfTone = Task { await ProbeSelfTone.play(in: scenario, origin: origin, speaker: speaker) }
        defer { selfTone.cancel() }
        let pauseStart: Int64 = scenario == .equipment ? 72_003_321 : 10_003_321
        let pauseEnd: Int64 = scenario == .equipment ? 75_019_753 : 13_019_753
        while finalUS == nil {
            try Task.checkCancellation()
            let now = hostUS()
            var action = command()
            var eventTime = now
            if now >= end {
                action = .stop
                eventTime = end
            } else if (scenario == .pause || scenario == .equipment) && action == nil {
                if !automaticPause && now >= origin + pauseStart {
                    action = .pause
                    automaticPause = true
                } else if automaticPause && !automaticResume && now >= origin + pauseEnd {
                    action = .resume
                    automaticResume = true
                }
            }
            switch action {
            case .pause where clock.phase == .recording:
                try clock.pause(at: eventTime)
                try journal.write("pause", ["wallUS": eventTime - origin])
            case .resume where clock.phase == .paused:
                try clock.resume(at: eventTime)
                try journal.write("resume", ["wallUS": eventTime - origin])
            case .stop:
                selfTone.cancel()
                _ = await selfTone.value
                playback?.stop()
                stopWallUS = eventTime - origin
                finalUS = try clock.stop(at: eventTime)
                // Drain input whose timestamp precedes Stop but which HAL delivers afterwards.
                // Bound the tail wait even if the hardware is no longer producing callbacks.
                let deadline = now + 250_000
                while hostUS() < deadline {
                    let micPending = microphone != nil && lastMicStart < eventTime
                    let systemPending = systemAudio.withLock { $0.stream != nil } && lastRemoteStart < eventTime
                    if !micPending && !systemPending { break }
                    try drain()
                    try await Task.sleep(for: .milliseconds(3))
                }
            default: break
            }
            try drain()
            if now >= nextObservation {
                try mic.checkpoint()
                try remote.checkpoint()
                observe(now)
                nextObservation = now + 1_000_000
            }
            if finalUS == nil { try await Task.sleep(for: .milliseconds(3)) }
        }
        try mic.close(at: finalUS)
        try remote.close(at: finalUS)
        observe(hostUS())
        try journal.flush()
        for change in remote.outputDelays { try journal.write("outputLatency", change) }
        var result = await selfTone.value
        result.merge(["wallUS": stopWallUS, "activeUS": finalUS!, "micFrames": mic.frames, "remoteFrames": remote.frames,
                      "micSplits": mic.splitPackets, "remoteSplits": remote.splitPackets]) { _, new in new }
        return result
    }
}
