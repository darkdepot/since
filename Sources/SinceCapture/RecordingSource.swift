import AVFoundation
import CoreAudio
import os
import WhisprCaptureHAL
import WhisprCore
import WhisprMeetings

public struct RecordingMicrophone: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let name: String
    public let builtIn: Bool
    public let uid: String?

    package init(id: UInt32, name: String, builtIn: Bool, uid: String? = nil) {
        self.id = id
        self.name = name
        self.builtIn = builtIn
        self.uid = uid
    }
}

/// Output selection is for playback only, independent of the system tap.
public struct PlaybackOutput: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let uid: String
    public let name: String

    public static func available() async -> [PlaybackOutput] {
        (try? ProbeDeviceIO.playbackOutputs()) ?? []
    }
}

public enum MicrophoneAccess: Sendable { case allowed, denied, undetermined }

public struct RecordingInputs: Sendable {
    public let microphones: [RecordingMicrophone]
    public let microphoneAccess: MicrophoneAccess
    public let macAccessCode: Int?

    public static func macAccessCodeNow() -> Int? { ProbeAudioPermission.read().raw }

    public static func read(macAccess: @Sendable () -> Int? = macAccessCodeNow) async -> Self {
        let access = microphoneAccessNow()
        return Self(microphones: availableMicrophones(), microphoneAccess: access, macAccessCode: macAccess())
    }

    /// Only after a Record action. An undetermined Mac grant requires starting a
    /// private tap. No recorder or files exist while the system asks for access.
    public static func requestAccess() async {
        if microphoneAccessNow() == .undetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        let access = macAccessCodeNow()
        guard access != 0, access != 1 else { return }
        let tap = ProbeSystemTap()
        await tap.replaceInput()
        await tap.finishInput()
    }

    package static func microphoneDiagnostics(namePrefix: String? = nil) throws -> [MicrophoneDiagnostic] {
        try ProbeDeviceIO.microphoneDiagnostics(namePrefix: namePrefix)
    }

    package static func microphoneAccessNow() -> MicrophoneAccess {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .authorized ? .allowed : status == .notDetermined ? .undetermined : .denied
    }

    package static func availableMicrophones() -> [RecordingMicrophone] {
        (try? ProbeDeviceIO.microphones()) ?? []
    }
}

package func recordingHostUS() -> Int64 { Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000) }

/// Each input has one consumer, including its render queue. The Mac tap has a separate setup executor.
package protocol RecordingSource: AnyObject, Sendable {
    /// Exclusive end of received audio on the presentation clock, including buffered packets.
    var latestPresentationEndUS: Int64? { get }
    var meetingDeviceID: UInt32? { get }
    func meetingDevice() -> MeetingDevice?
    func probeDevice() -> ProbeDeviceMetrics
    func accessCode(at elapsedUS: Int64) -> Int?
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool?
    func routeChange() -> MacRebuildReason?
    func rebuild() async
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws
    func finish() async throws
}

package extension RecordingSource {
    var meetingDeviceID: UInt32? { nil }
    func meetingDevice() -> MeetingDevice? { nil }
    var latestPresentationEndUS: Int64? { nil }
    func probeDevice() -> ProbeDeviceMetrics { .init() }
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? { nil }
}

final class MicrophoneSource: RecordingSource, @unchecked Sendable {
    var latestPresentationEndUS: Int64? { device.stream.latestPresentationEndUS }
    var meetingDeviceID: UInt32? { device.device }
    func meetingDevice() -> MeetingDevice? {
        try? ProbeDeviceIO.meetingDevice(device.device, latencyUS: device.stream.inputLatencyUS)
    }
    private let device: ProbeDeviceIO
    func probeDevice() -> ProbeDeviceMetrics { ProbeDeviceIO.probeMetrics(device.device, microphone: true) }
    private var nextDeviceCheckUS: Int64 = 0
    init(id: UInt32) throws { device = try ProbeDeviceIO(device: id, monoTap: false) }
    func accessCode(at elapsedUS: Int64) -> Int? { nil }
    func routeChange() -> MacRebuildReason? { nil }
    func rebuild() async {}
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        if now >= nextDeviceCheckUS {
            guard device.alive else { throw RecordingFailure.sourceLost }
            nextDeviceCheckUS = now + 500_000
        }
        try device.stream.checkDelivery()
        _ = try device.stream.drain(into: pcm, clock: clock, through: now)
    }
    func finish() async throws { try device.stop() }
}

/// Opens the selected input on its own thread, so a HAL start that never returns holds
/// neither Start, the recording actor nor the shared Swift pool. Until it opens the
/// track receives no packets; a device that opens after Stop is closed unread.
final class MicrophoneOpening: RecordingSource, Sendable {
    private enum State: Sendable { case waiting, opened(any RecordingSource), failed, finished }
    private let state = OSAllocatedUnfairLock<State>(initialState: .waiting)

    init(run: (@escaping @Sendable () -> Void) -> Void = { Thread(block: $0).start() },
         open: @escaping @Sendable () throws -> any RecordingSource) {
        run { [state] in
            let source = try? open()
            let late = state.withLock { current -> (any RecordingSource)? in
                guard case .waiting = current else { return source }
                current = source.map { .opened($0) } ?? .failed
                return nil
            }
            if let late { Task { try? await late.finish() } }
        }
    }

    /// Stop: a device that has not opened yet is closed unread when it does.
    func cancel() { state.withLock { if case .waiting = $0 { $0 = .finished } } }

    var settled: Bool { state.withLock { if case .waiting = $0 { false } else { true } } }
    var opened: (any RecordingSource)? { state.withLock { if case .opened(let source) = $0 { source } else { nil } } }
    /// The opened input, nothing after a failed open, or this placeholder while HAL has not returned.
    var joined: (any RecordingSource)? {
        state.withLock {
            switch $0 {
            case .waiting: self
            case .opened(let source): source
            case .failed, .finished: nil
            }
        }
    }

    var latestPresentationEndUS: Int64? { opened?.latestPresentationEndUS }
    var meetingDeviceID: UInt32? { opened?.meetingDeviceID }
    func meetingDevice() -> MeetingDevice? { opened?.meetingDevice() }
    func probeDevice() -> ProbeDeviceMetrics { opened?.probeDevice() ?? .init() }
    func accessCode(at elapsedUS: Int64) -> Int? { nil }
    func routeChange() -> MacRebuildReason? { nil }
    func rebuild() async {}
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        switch state.withLock({ $0 }) {
        case .opened(let source): try source.read(pcm, clock: clock, access: access, now: now)
        case .failed: throw RecordingFailure.sourceLost
        case .waiting, .finished: break
        }
    }
    func finish() async throws {
        let source = state.withLock { current -> (any RecordingSource)? in
            defer { current = .finished }
            if case .opened(let source) = current { return source }
            return nil
        }
        try await source?.finish()
    }
}

private extension ProbeStream {
    func checkDelivery() throws {
        if ProbeRingInvalidPackets(ring) > 0 {
            throw RecordingFailure.invalidPacket
        }
    }
}

final class MacRecordingSource: RecordingSource, @unchecked Sendable {
    private let tap: ProbeSystemTap
    private var lastStream: ProbeStream?
    private var route: ProbeSystemTap.Route?
    #if DEBUG
    func setTrialReading(_ enabled: Bool) async throws { try await tap.setTrialReading(enabled) }
    let trial: ProbeScenario?
    #endif
    private let readRoute: @Sendable () -> ProbeSystemTap.Route?
    private let readAccess: @Sendable () -> Int?
    private let readPlaying: @Sendable () -> Bool?
    init(probeRoot: URL? = nil, tap: ProbeSystemTap = ProbeSystemTap(), readRoute: @escaping @Sendable () -> ProbeSystemTap.Route? = ProbeSystemTap.route,
         readPlaying: @escaping @Sendable () -> Bool? = { try? ProbeSystemTap.otherOutputPlaying() },
         readAccess: @escaping @Sendable () -> Int?) {
        #if DEBUG
        trial = RecordingTrial.scenarioArgument(root: probeRoot)
        #endif
        self.readRoute = readRoute
        self.readPlaying = readPlaying
        self.readAccess = readAccess
        self.tap = tap
        route = readRoute()
    }
    var meetingDeviceID: UInt32? { route?.output }
    func meetingDevice() -> MeetingDevice? {
        guard let output = route?.output,
              let timing = try? ProbeDeviceIO.reportedTiming(output, scope: kAudioDevicePropertyScopeOutput) else { return nil }
        return try? ProbeDeviceIO.meetingDevice(output, latencyUS: timing.delayUS)
    }
    func probeDevice() -> ProbeDeviceMetrics {
        guard let id = tap.observation.withLock({ $0.stream?.deviceID }) else { return .init() }
        return ProbeDeviceIO.probeMetrics(id, microphone: false)
    }
    var latestPresentationEndUS: Int64? {
        tap.observation.withLock { state in
            let ends = state.retired.compactMap(\.latestPresentationEndUS)
            return (ends + [state.stream?.latestPresentationEndUS, state.retiredPresentationEndUS].compactMap { $0 }).max()
        }
    }
    var outputLatencyUS: Int64? { tap.observation.withLock { $0.stream?.outputLatencyUS } }
    func accessCode(at elapsedUS: Int64) -> Int? { readAccess() }
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? { readPlaying() }
    func routeChange() -> MacRebuildReason? {
        guard let new = readRoute() else { return nil }
        let previous = route
        // Keep the last known input/rate across an incomplete poll of the same output.
        if let previous, previous.output == new.output {
            route = .init(output: new.output, input: new.input ?? previous.input, outputRate: new.outputRate ?? previous.outputRate)
        } else {
            route = new
        }
        guard let previous else { return nil }
        if new.output != previous.output { return .defaultOutput }
        if let input = new.input, let old = previous.input, input != old { return .defaultInput }
        if let rate = new.outputRate, let old = previous.outputRate, rate != old { return .sampleRate }
        return nil
    }
    func rebuild() async { await tap.replaceInput() }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        let (retired, current) = tap.observation.withLock { ($0.retired, $0.stream) }
        // Teardown has stopped the producer. Its bounded ring can still contain
        // valid packets or an overrun reported after the preceding drain.
        for stream in retired {
            try drain(stream, into: pcm, clock: clock, access: access, now: now)
            var packet = ProbePacket()
            if ProbeRingPeek(stream.ring, &packet) {
                try pcm.present(through: now, clock: clock, access: access)
                return
            }
            tap.observation.withLock { state in
                if let end = stream.latestPresentationEndUS {
                    state.retiredPresentationEndUS = max(state.retiredPresentationEndUS ?? end, end)
                }
                state.retired.removeAll { $0 === stream }
            }
        }
        if let current { try drain(current, into: pcm, clock: clock, access: access, now: now) }
        try pcm.present(through: now, clock: clock, access: access)
    }
    private func drain(_ stream: ProbeStream, into pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        if stream !== lastStream {
            lastStream = stream
            var speakerLatency: Int64?
            #if DEBUG
            if trial != nil { speakerLatency = try ProbeSystemTap.outputTiming(ProbeDeviceIO.builtInDevice(scope: kAudioDevicePropertyScopeOutput)).delayUS }
            #endif
            pcm.beginSegment(inputLatencyUS: stream.inputLatencyUS, speakerLatencyUS: speakerLatency, startedAtUS: stream.startedAtUS)
        }
        try stream.checkDelivery()
        _ = try stream.drain(into: pcm, clock: clock, access: access, through: now)
    }
    func finish() async { await tap.finishInput() }
}
