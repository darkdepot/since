import CoreAudio
import CryptoKit
import Foundation
import WhisprCaptureHAL
import WhisprCore
import WhisprMeetings
import os

struct ProbeFailure: Error {
    let operation: String
    let status: OSStatus
    init(_ operation: String, _ status: OSStatus = -1) {
        self.operation = operation
        self.status = status
    }
}

private func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw ProbeFailure(operation, status) }
}

private func address(_ selector: UInt32, _ scope: UInt32) -> AudioObjectPropertyAddress {
    .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func property<T>(_ object: AudioObjectID, _ selector: UInt32, _ initial: T,
                         scope: UInt32 = kAudioObjectPropertyScopeGlobal) throws -> T {
    var key = address(selector, scope)
    var size = UInt32(MemoryLayout<T>.size)
    var value = initial
    try withUnsafeMutablePointer(to: &value) {
        try check(AudioObjectGetPropertyData(object, &key, 0, nil, &size, $0), "property-\(selector)")
    }
    return value
}

private func latencyFrames(_ object: AudioObjectID, selector: UInt32, scope: UInt32) throws -> UInt64 {
    var key = address(selector, scope)
    guard AudioObjectHasProperty(object, &key) else { return 0 }
    return UInt64(try property(object, selector, UInt32(0), scope: scope))
}

private func objects(_ object: AudioObjectID, _ selector: UInt32,
                     _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
    var key = address(selector, scope)
    var bytes: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(object, &key, 0, nil, &bytes), "size-\(selector)")
    guard bytes > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.size)
    try ids.withUnsafeMutableBytes {
        try check(AudioObjectGetPropertyData(object, &key, 0, nil, &bytes, $0.baseAddress!), "list-\(selector)")
    }
    return Array(ids.prefix(Int(bytes) / MemoryLayout<AudioObjectID>.size))
}

private func currentAudioProcess() throws -> AudioObjectID {
    var key = address(kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal)
    var pid = getpid()
    var process = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout.size(ofValue: process))
    try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key,
                                         UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process), "own-process")
    return process
}

/// One process known to Core Audio, including idle processes and the caller.
public struct AudioProcessActivity: Sendable, Equatable {
    public let pid: pid_t
    public let parentPID: pid_t?
    /// Empty when Core Audio has no bundle identifier for this process.
    public let bundleID: String
    public let isRunningInput: Bool
    public let isRunningOutput: Bool

    public init(pid: pid_t, parentPID: pid_t?, bundleID: String,
                isRunningInput: Bool, isRunningOutput: Bool = false) {
        self.pid = pid
        self.parentPID = parentPID
        self.bundleID = bundleID
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
    }

    /// Reads a snapshot without starting a recording or requesting audio access.
    /// Call off the main thread. A failed HAL read throws instead of returning a partial list.
    public static func read() throws -> [Self] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        return try read(processes: { try objects(system, kAudioHardwarePropertyProcessObjectList) }) { object in
            try readProcess(
                object,
                pid: { try property($0, kAudioProcessPropertyPID, pid_t(0)) },
                bundleID: { try property($0, kAudioProcessPropertyBundleID, Unmanaged<CFString>?.none)?.takeRetainedValue() as String? ?? "" },
                isRunningInput: { try property($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) != 0 },
                isRunningOutput: { try property($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0 }
            )
        }
    }

    static func readProcess(
        _ object: AudioObjectID,
        pid: (AudioObjectID) throws -> pid_t,
        bundleID: (AudioObjectID) throws -> String,
        parentPID: (pid_t) -> pid_t? = AudioProcessActivity.parentPID(of:),
        isRunningInput: (AudioObjectID) throws -> Bool,
        isRunningOutput: (AudioObjectID) throws -> Bool
    ) throws -> Self {
        let processID = try pid(object)
        let bundle = try bundleID(object)
        let input = try isRunningInput(object)
        let output = (try? isRunningOutput(object)) ?? false
        return Self(pid: processID, parentPID: parentPID(processID), bundleID: bundle,
                    isRunningInput: input, isRunningOutput: output)
    }

    static func read(processes: () throws -> [AudioObjectID],
                     activity: (AudioObjectID) throws -> Self) throws -> [Self] {
        let ids = try processes()
        do {
            return try ids.map(activity)
        } catch let failure as ProbeFailure where failure.status == kAudioHardwareBadObjectError {
            // An object may disappear during enumeration. Retry the entire sample once.
            return try processes().map(activity)
        }
    }

    /// Follows a parent outside the audio list. Returns nil if the process exited or is inaccessible.
    public static func parentPID(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(exactly: info.pbsi_ppid)
    }
}

/// The only shared mutable memory is the C SPSC ring. HAL owns the producer;
/// the recording loop alone consumes it. Each track has its own instance.
final class ProbeStream: @unchecked Sendable {
    let deviceID: AudioObjectID?
    let channels: Int
    let rate: Double
    let inputLatencyUS: Int64
    let outputLatencyUS: Int64
    private(set) var startedAtUS: Int64?
    func markStarted() { startedAtUS = recordingHostUS() }
    private var previousEndUS: Int64?
    private var nextSampleTime: Double?
    private var observedOverruns: UInt64 = 0
    let ring: OpaquePointer
    /// The consumer may wait out a stalled part write (4 s deadline) before it reads again.
    /// The ring never holds less than the former 64 full packets.
    static let ringSeconds = 8.0

    init(channels: Int, rate: Double, capacity: UInt32, latencyFrames: UInt64 = 0,
         outputLatencyUS: Int64 = 0, actualRate: Double? = nil, deviceID: AudioObjectID? = nil) throws {
        let frames = max(64 * capacity, UInt32((rate * Self.ringSeconds).rounded(.up)))
        guard let ring = ProbeRingCreate(UInt32(channels), capacity, frames) else { throw ProbeFailure("ring-capacity") }
        self.deviceID = deviceID
        self.channels = channels
        self.rate = rate
        ProbeRingSetRates(ring, rate, actualRate ?? rate)
        self.outputLatencyUS = outputLatencyUS
        inputLatencyUS = Int64((Double(latencyFrames) * 1e6 / rate).rounded())
        self.ring = ring
    }

    func drain(into track: ProbeTrack, clock: CaptureClock, access: CaptureClock? = nil) throws -> Int64? {
        try drain(into: track.pcm, clock: clock, access: access)
    }

    var latestPresentationEndUS: Int64? {
        let end = ProbeRingLatestEndUS(ring)
        return end == 0 ? nil : Int64(end) - inputLatencyUS + outputLatencyUS
    }

    func drain(into track: CapturePCM, clock: CaptureClock, access: CaptureClock? = nil, through now: Int64? = nil) throws -> Int64? {
        func checkOverruns(_ count: UInt64) {
            if count > observedOverruns {
                observedOverruns = count
                track.noteOverflow(at: (previousEndUS ?? clock.origin) + outputLatencyUS)
            }
        }
        var latest: Int64?
        var packet = ProbePacket()
        // After Stop the last read must take everything the ring still holds, not one batch.
        for _ in 0..<(clock.phase == .stopped ? Int.max : 64) {
            guard ProbeRingPeek(ring, &packet) else { break }
            let nanos = AudioConvertHostTimeToNanos(packet.hostTime)
            let sourceUS = Int64(nanos / 1000) - inputLatencyUS
            guard (1...2e9).contains(packet.durationNS) else {
                ProbeRingPop(ring)
                throw ProbeFailure("packet-duration")
            }
            let end = Int64(packet.endUS) - inputLatencyUS
            // A delayed consumer may still hold a timeline sampled before sleep.
            // Leave later packets in the ring until their timeline has been distributed.
            if let now, clock.phase != .stopped, end > now { break }
            defer { ProbeRingPop(ring) }
            checkOverruns(packet.overruns)
            track.observedPacket?(Int64(nanos / 1000))
            var start = sourceUS
            // Independent host stamps anchor every end. A contiguous sample counter
            // also tolerates timestamp jitter. Missing native samples or a host-clock
            // discontinuity keep their own start; host-only stamps join below half a sample.
            let hasCounter = packet.hasSampleTime && nextSampleTime != nil
            let contiguous = !hasCounter || packet.sampleTime == nextSampleTime
            let toleranceUS = hasCounter ? packet.durationNS / 2000 : 1 + packet.durationNS / (2000 * Double(packet.frames))
            if contiguous, let previousEndUS, abs(Double(sourceUS - previousEndUS)) <= toleranceUS {
                start = previousEndUS
            }
            previousEndUS = end
            nextSampleTime = packet.hasSampleTime ? packet.sampleTime + Double(packet.frames) : nil
            latest = sourceUS
            guard end > start else { continue }
            try track.accept(.init(start: packet.samples, count: Int(packet.frames) * channels),
                             channels: channels, start: start, end: end, latency: outputLatencyUS,
                             clock: clock, access: access)
        }
        let overruns = ProbeRingOverruns(ring)
        if !ProbeRingPeek(ring, &packet) { checkOverruns(overruns) }
        return latest
    }

    deinit { ProbeRingDestroy(ring) }
}

/// Sole owner of the IOProc registration on one device.
final class ProbeDeviceIO {
    let device: AudioObjectID
    let stream: ProbeStream
    private var io: AudioDeviceIOProcID?

    init(device: AudioObjectID, monoTap: Bool, outputLatencyUS: Int64 = 0, reading: Bool = true) throws {
        self.device = device
        let streams = try objects(device, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        guard streams.count == 1 else { throw ProbeFailure("input-stream-layout") }
        let format = try property(streams[0], kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        let channels = format.mChannelsPerFrame
        guard (1...32).contains(channels), !monoTap || channels == 1,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mBytesPerFrame == channels * 4,
              (8_000...192_000).contains(format.mSampleRate) else { throw ProbeFailure("input-pcm-layout") }
        let frames = try property(device, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        // Input device and stream declare separate pipeline delays in sample frames.
        let deviceLatency = try latencyFrames(device, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeInput)
        let streamLatency = try latencyFrames(streams[0], selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
        let measured = try? property(device, kAudioDevicePropertyActualSampleRate, Double(0))
        let actualRate = measured.flatMap { (8_000...192_000).contains($0) ? $0 : nil }
        stream = try ProbeStream(channels: Int(channels), rate: format.mSampleRate, capacity: max(frames, 2048),
                                 latencyFrames: deviceLatency + streamLatency, outputLatencyUS: outputLatencyUS, actualRate: actualRate, deviceID: device)
        try check(ProbeAttachIO(device, stream.ring, &io), "create-io")
        if reading { try check(AudioDeviceStart(device, io), "start-io") }
    }

    static func probeMetrics(_ id: AudioObjectID, microphone: Bool) -> ProbeDeviceMetrics {
        var metrics = ProbeDeviceMetrics()
        metrics.bufferFrames = (try? property(id, kAudioDevicePropertyBufferFrameSize, UInt32(0))).map(Int64.init) ?? -1
        if microphone {
            if let rate = try? property(id, kAudioDevicePropertyNominalSampleRate, Double(0)),
               (1...384_000).contains(rate) { metrics.rate = Int64(rate.rounded()) }
            metrics.transport = (try? property(id, kAudioDevicePropertyTransportType, UInt32(0))).map(Int64.init) ?? -1
            if let uid = try? uid(id) {
                metrics.fingerprint = SHA256.hash(data: Data(uid.utf8)).prefix(4).reduce(0) { ($0 << 8) | Int64($1) }
            }
        }
        return metrics
    }

    static func reportedTiming(_ device: AudioObjectID, scope: AudioObjectPropertyScope) throws
        -> (rate: Double, deviceFrames: UInt64, streamFrames: UInt64, delayUS: Int64) {
        let rate = try property(device, kAudioDevicePropertyNominalSampleRate, Double(0))
        guard rate.isFinite, rate > 0 else { throw ProbeFailure("device-rate") }
        let deviceFrames = try latencyFrames(device, selector: kAudioDevicePropertyLatency, scope: scope)
        let streams = try objects(device, kAudioDevicePropertyStreams, scope)
        let streamFrames = try streams.map {
            try latencyFrames($0, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
        }.max() ?? 0
        let us = (Double(deviceFrames + streamFrames) * 1e6 / rate).rounded()
        guard let delayUS = Int64(exactly: us) else { throw ProbeFailure("device-latency") }
        return (rate, deviceFrames, streamFrames, delayUS)
    }

    static func meetingDevice(_ id: AudioObjectID, latencyUS: Int64) throws -> MeetingDevice {
        let transport = try property(id, kAudioDevicePropertyTransportType, UInt32(0))
        return try MeetingDevice(name: stringProperty(id, kAudioObjectPropertyName),
                                 connection: DeviceConnection(transport: transport), latencyUS: latencyUS)
    }

    private static func deviceIDs() throws -> [AudioObjectID] {
        try objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    }

    private static func microphoneInput(_ id: AudioObjectID) throws -> AudioDeviceCandidate? {
        try candidate(id, scope: kAudioDevicePropertyScopeInput)
    }

    static func playbackOutputs() throws -> [PlaybackOutput] {
        try deviceIDs().compactMap { try? candidate($0, scope: kAudioDevicePropertyScopeOutput)?.playbackOutput }
    }

    private static func candidate(_ id: AudioObjectID, scope: UInt32) throws -> AudioDeviceCandidate? {
        guard try !objects(id, kAudioDevicePropertyStreams, scope).isEmpty else { return nil }
        let transport = try property(id, kAudioDevicePropertyTransportType, UInt32(0))
        let objectClass = try property(id, kAudioObjectPropertyClass, AudioClassID(0))
        let aggregate = objectClass == kAudioAggregateDeviceClassID || transport == kAudioDeviceTransportTypeAggregate
        var isPrivate = false
        if aggregate {
            let composition = try AudioHardwareAggregateDevice(id: id).composition
            isPrivate = (composition[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue ?? false
        }
        return try AudioDeviceCandidate(id: id, name: try? stringProperty(id, kAudioObjectPropertyName),
                                       uid: uid(id), transport: transport, aggregate: aggregate, isPrivate: isPrivate)
    }

    static func microphones() throws -> [RecordingMicrophone] {
        try deviceIDs().compactMap { try? microphoneInput($0)?.microphone }
    }

    static func microphoneDiagnostics(
        namePrefix: String?,
        deviceIDs: () throws -> [AudioObjectID] = deviceIDs,
        readInput: (AudioObjectID) throws -> AudioDeviceCandidate? = microphoneInput
    ) throws -> [MicrophoneDiagnostic] {
        try deviceIDs().compactMap { try? readInput($0)?.diagnostic(matchingNamePrefix: namePrefix) }
    }

    var alive: Bool { (try? property(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0))) == 1 }

    static func builtInDevice(scope: UInt32) throws -> AudioObjectID {
        let devices = try objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        return try selectBuiltIn(devices) { id in
            let transport = try property(id, kAudioDevicePropertyTransportType, UInt32(0))
            guard transport == kAudioDeviceTransportTypeBuiltIn else { return false }
            return try !objects(id, kAudioDevicePropertyStreams, scope).isEmpty
        }
    }

    #if DEBUG
    static func switchTrialInput() throws -> (previous: AudioObjectID, selected: AudioObjectID) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let selector = kAudioHardwarePropertyDefaultInputDevice
        let previous = try property(system, selector, AudioObjectID(0))
        let output = try property(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        let transport = try property(output, kAudioDevicePropertyTransportType, UInt32(0))
        guard [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport),
              previous != output else { throw ProbeFailure("trial-headset-input") }
        let inputs = try objects(system, kAudioHardwarePropertyDevices).filter { id in
            (try? property(id, kAudioDevicePropertyTransportType, UInt32(0))) == transport &&
                (try? objects(id, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput).isEmpty) == false
        }
        guard let selected = inputs.contains(output) ? output : (inputs.count == 1 ? inputs.first : nil),
              previous != selected else { throw ProbeFailure("trial-headset-input") }
        try setTrialInput(selected)
        return (previous, selected)
    }

    static func restoreTrialInput(_ input: (previous: AudioObjectID, selected: AudioObjectID)) throws {
        let current = try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        if current == input.selected { try setTrialInput(input.previous) }
    }

    private static func setTrialInput(_ id: AudioObjectID) throws {
        var value = id
        var key = address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
        try check(AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key, 0, nil,
                                             UInt32(MemoryLayout.size(ofValue: value)), &value), "trial-default-input")
    }
    #endif

    static func markerSpeakerIsAudible(_ id: AudioObjectID) throws -> Bool {
        let scope = kAudioDevicePropertyScopeOutput
        var volumes: [Float32] = []
        for element: UInt32 in [0, 1, 2] {
            var mute = address(kAudioDevicePropertyMute, scope)
            mute.mElement = element
            if AudioObjectHasProperty(id, &mute) {
                var flag: UInt32 = 0
                var size: UInt32 = 4
                try check(AudioObjectGetPropertyData(id, &mute, 0, nil, &size, &flag), "speaker-mute")
                if flag != 0 { return false }
            }
            var volume = address(kAudioDevicePropertyVolumeScalar, scope)
            volume.mElement = element
            if AudioObjectHasProperty(id, &volume) {
                var value: Float32 = 0
                var size: UInt32 = 4
                try check(AudioObjectGetPropertyData(id, &volume, 0, nil, &size, &value), "speaker-volume")
                volumes.append(value)
            }
        }
        return volumes.contains { $0 > 0 }
    }

    static func selectBuiltIn(_ devices: [AudioObjectID], matches: (AudioObjectID) throws -> Bool) throws -> AudioObjectID {
        for device in devices where (try? matches(device)) == true { return device }
        throw ProbeFailure("built-in-device-unavailable")
    }

    static func uid(_ device: AudioObjectID) throws -> String {
        try stringProperty(device, kAudioDevicePropertyDeviceUID)
    }

    private static func stringProperty(_ device: AudioObjectID, _ selector: UInt32) throws -> String {
        var key = address(selector, kAudioObjectPropertyScopeGlobal)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        try check(AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value), "device-uid")
        guard let value else { throw ProbeFailure("device-uid") }
        return value.takeRetainedValue() as String
    }

    /// The no-data probe interrupts only HAL delivery for the system track.
    func setReading(_ enabled: Bool) throws {
        guard let io else { throw ProbeFailure("missing-io") }
        try check(enabled ? AudioDeviceStart(device, io) : AudioDeviceStop(device, io), "system-delivery")
    }

    func stop() throws {
        guard let io else { return }
        let stopped = AudioDeviceStop(device, io)
        try check(AudioDeviceDestroyIOProcID(device, io), "destroy-io")
        self.io = nil
        try check(stopped, "stop-io")
    }

    deinit {
        try? stop()
        // A callback which HAL failed to detach must retain its storage until exit.
        if io != nil { _ = Unmanaged.passRetained(stream) }
    }
}

/// Changes of the system preference are observations. The IOProc stays on its selected ID.
final class ProbeDefaultInputMonitor {
    private let queue = DispatchQueue(label: "Whispr.probe.default-input")
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var key = address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
    private let listener: AudioObjectPropertyListenerBlock

    init(selected: AudioObjectID, origin: Int64, journal: ProbeJournal) throws {
        let read = {
            let current = try? property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
            let now = Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000)
            try? journal.write("defaultInput", ["wallUS": now - origin, "device": current.map(Int64.init) ?? -1,
                                                "selectedDevice": Int64(selected)])
        }
        listener = { _, _ in read() }
        try check(AudioObjectAddPropertyListenerBlock(system, &key, queue, listener), "observe-default-input")
        queue.sync { read() }
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(system, &key, queue, listener)
        queue.sync {}
    }
}

struct TapObservation: Sendable {
    var stream: ProbeStream?
    var retired: [ProbeStream] = []
    var retiredPresentationEndUS: Int64?
    var counters: [String: Int64] = [:]
}

/// Blocking HAL operations (including permission dialogs and teardown) stay off
/// the microphone writer. Only the immutable stream handle and observations cross queues.
actor ProbeSystemTap {
    private let queue = DispatchSerialQueue(label: "Whispr.probe.system")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let observation = OSAllocatedUnfairLock(initialState: TapObservation())
    private let markerSpeaker: AudioObjectID?
    init(markerSpeaker: AudioObjectID? = nil) { self.markerSpeaker = markerSpeaker }
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var input: ProbeDeviceIO?
    private var ownProcess = AudioObjectID(kAudioObjectUnknown)
    private var lastOutput: AudioObjectID?
    private var outputChanges = 0
    private var tapStatus: OSStatus = 0
    private var reading = true

    #if DEBUG
    func setTrialReading(_ enabled: Bool) throws {
        guard let input else { throw ProbeFailure("missing-trial-input") }
        try input.setReading(enabled)
        reading = enabled
    }
    #endif

    #if DEBUG
    /// The Dev microphone agent's nested app: Debug recordings keep it out of the Mac track whenever it starts.
    static let agentMicBundleID = "io.darkdepot.whispr.agentmic"
    #endif

    static func makeDescription(excluding process: AudioObjectID) throws -> CATapDescription {
        guard process != kAudioObjectUnknown else { throw ProbeFailure("missing-own-process") }
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [process])
        var bundleIDs = Bundle.main.bundleIdentifier.map { [$0] } ?? []
        #if DEBUG
        bundleIDs.append(agentMicBundleID)
        #endif
        if !bundleIDs.isEmpty { desc.bundleIDs = bundleIDs }
        desc.isPrivate = true
        desc.name = "Whispr system audio"
        desc.muteBehavior = .unmuted
        return desc
    }

    private func start() throws {
        var config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whispr system probe",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true
        ]
        ownProcess = try currentAudioProcess()
        let desc = try Self.makeDescription(excluding: ownProcess)
        tapStatus = AudioHardwareCreateProcessTap(desc, &tap)
        try check(tapStatus, "create-tap")
        config[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: desc.uuid.uuidString]]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate), "create-aggregate")
        try Task.checkCancellation()
        let output = try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        let timing = try Self.outputTiming(output)
        // For the acoustic comparison the common pulse is physically presented by
        // the built-in speaker. Preserve default (Bluetooth) timing separately.
        let markerDelay = try markerSpeaker.map { try Self.outputTiming($0).delayUS }
        input = try ProbeDeviceIO(device: aggregate, monoTap: true, outputLatencyUS: markerDelay ?? timing.delayUS, reading: reading)
        observation.withLock { $0.counters["markerSpeakerLatencyUS"] = markerDelay }
        observation.withLock { $0.counters.merge(timing.properties) { _, new in new } }
        input?.stream.markStarted()
        lastOutput = output
        observation.withLock { [stream = input?.stream] in $0.stream = stream }
    }

    // Measure the physical output on every route setup, independently of the tap format.
    static func outputTiming(_ device: AudioObjectID) throws -> (delayUS: Int64, properties: [String: Int64]) {
        let timing = try ProbeDeviceIO.reportedTiming(device, scope: kAudioDevicePropertyScopeOutput)
        guard timing.delayUS <= 2_000_000 else { throw ProbeFailure("output-latency") }
        let transport = try property(device, kAudioDevicePropertyTransportType, UInt32(0))
        return (timing.delayUS, [
            "outputRate": Int64(timing.rate.rounded()), "outputDeviceLatencyFrames": Int64(timing.deviceFrames),
            "outputStreamLatencyFrames": Int64(timing.streamFrames), "outputLatencyUS": timing.delayUS,
            "outputBluetooth": [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport) ? 1 : 0
        ])
    }

    static func otherOutputPlaying() throws -> Bool {
        try otherOutputPlaying(processes: objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList),
                               excluding: currentAudioProcess(),
                               bundleID: { try? property($0, kAudioProcessPropertyBundleID, Unmanaged<CFString>?.none)?.takeRetainedValue() as String? }) {
            try property($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0
        }
    }

    /// The tap cannot hear excluded processes, so they do not count as playing either.
    static func otherOutputPlaying(processes: [AudioObjectID], excluding own: AudioObjectID,
                                   bundleID: (AudioObjectID) -> String?,
                                   running: (AudioObjectID) throws -> Bool) throws -> Bool {
        guard own != kAudioObjectUnknown else { throw ProbeFailure("missing-own-process") }
        var others = processes.filter { $0 != own }
        #if DEBUG
        others.removeAll { bundleID($0) == agentMicBundleID }
        #endif
        return try others.contains(where: running)
    }

    private func observe() throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let output = try property(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        if let lastOutput, output != lastOutput { outputChanges += 1 }
        lastOutput = output
        let processes = try objects(system, kAudioHardwarePropertyProcessObjectList).filter { $0 != ownProcess }
        let outputs = processes.compactMap { try? property($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) }
        let values: [String: Int64] = [
            "outputChanges": Int64(outputChanges), "outputAvailable": output == kAudioObjectUnknown ? 0 : 1,
            "processes": Int64(processes.count), "runningOutputs": Int64(outputs.filter { $0 != 0 }.count),
            "unknownOutputs": Int64(processes.count - outputs.count), "tapStatus": Int64(tapStatus)
        ]
        observation.withLock { $0.counters.merge(values) { _, new in new } }
    }

    private func attemptStart() {
        do {
            try Task.checkCancellation()
            try start()
        } catch let failure as ProbeFailure {
            observation.withLock { [tapStatus] in
                $0.counters["tapStatus"] = Int64(tapStatus)
                $0.counters["remoteStartError"] = Int64(failure.status)
                $0.counters["remoteSetupFailed"] = 1
                $0.counters["remote-" + failure.operation] = Int64(failure.status)
            }
        } catch { /* Stop requested during setup. */ }
    }

    private func teardown(retire: Bool = false) {
        do { try input?.stop() }
        catch { observation.withLock { $0.counters["remoteStopError"] = Int64((error as? ProbeFailure)?.status ?? -1) } }
        let retired = retire ? input?.stream : nil
        observation.withLock { state in
            if let retired { state.retired.append(retired) }
            state.stream = nil
        }
        input = nil
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }

    func replaceInput() {
        teardown(retire: true)
        attemptStart()
    }

    func finishInput() { teardown() }

    struct Route: Equatable {
        let output: AudioObjectID
        let input: AudioObjectID?
        let outputRate: Double?
    }

    static func route() -> Route? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let output = try? property(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)),
              output != kAudioObjectUnknown else { return nil }
        let input = try? property(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        let rate = try? property(output, kAudioDevicePropertyNominalSampleRate, Double(0))
        return Route(output: output, input: input == kAudioObjectUnknown ? nil : input,
                     outputRate: rate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
    }

    func monitor(microphone: AudioObjectID?, scenario: ProbeScenario, origin: Int64, journal: ProbeJournal) async {
        var denied = journal.permissionClock.withLock { $0.phase == .paused }
        attemptStart()
        defer { teardown() }
        var handledOutputChanges = outputChanges
        var lastPacketCount: UInt64 = 0
        var lastDelivery = origin
        var received = false
        var interruptAttempted = false
        var interrupted = false
        let interruptUS: Int64 = scenario == .equipment ? 84_000_000 : 15_000_000
        let resumeUS: Int64 = scenario == .equipment ? 94_000_000 : 30_000_000
        while !Task.isCancelled {
            let elapsed = Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000) - origin
            if (scenario == .noData || scenario == .equipment), let input {
                do {
                    if !interruptAttempted && elapsed >= interruptUS {
                        interruptAttempted = true
                        try input.setReading(false)
                        interrupted = true
                        observation.withLock { $0.counters["deliveryInterruptedUS"] = elapsed }
                    } else if interrupted && elapsed >= resumeUS {
                        interrupted = false
                        lastDelivery = origin + elapsed
                        try input.setReading(true)
                        observation.withLock { $0.counters["deliveryResumedUS"] = elapsed }
                    }
                } catch {
                    observation.withLock { $0.counters["deliveryControlError"] = Int64((error as? ProbeFailure)?.status ?? -1) }
                }
            }
            if let microphone {
                let alive: UInt32? = try? property(microphone, kAudioDevicePropertyDeviceIsAlive, UInt32(0))
                observation.withLock { $0.counters["micAlive"] = alive.map(Int64.init) }
            }
            do { try observe() }
            catch { observation.withLock { $0.counters["observationError"] = Int64((error as? ProbeFailure)?.status ?? -1) } }
            let isDenied = journal.permissionClock.withLock { $0.phase == .paused }
            let count = input.map { ProbeRingDelivered($0.stream.ring) } ?? 0
            let now = origin + elapsed
            if count != lastPacketCount {
                received = true
                lastDelivery = now
                lastPacketCount = count
            }
            let timedOut = now - lastDelivery >= (received ? 2_000_000 : 3_000_000)
            let routeChanged = handledOutputChanges != outputChanges
            if !isDenied && !interrupted && (denied || routeChanged || timedOut) {
                teardown()
                attemptStart()
                handledOutputChanges = outputChanges
                observation.withLock {
                    $0.counters["tapRebuilds", default: 0] += 1
                }
                lastDelivery = Int64(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000)
                lastPacketCount = 0
                received = false
            }
            denied = isDenied
            do { try await Task.sleep(for: .seconds(1)) } catch { break }
        }
    }
}
