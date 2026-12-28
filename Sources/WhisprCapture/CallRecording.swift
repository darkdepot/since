import AVFoundation
import CoreAudio
import Foundation
import os
import WhisprCore
import WhisprMeetings

public enum RecordingFailure: Error {
    case microphoneDenied, sourceLost, invalidPacket, admissionStopped(AdmissionStop)
}

public struct RecordingProgress: Sendable {
    public fileprivate(set) var elapsedUS: Int64 = 0
    public fileprivate(set) var paused = false
    public fileprivate(set) var micLevel = 0.0
    package fileprivate(set) var segments: [MacCaptureSegment] = []
    fileprivate(set) var rebuilds: [RebuildEvent] = []
    public fileprivate(set) var macLevel = 0.0
    public fileprivate(set) var macStatus = MacAudioStatus.waiting
    public fileprivate(set) var microphoneLost = false
    public fileprivate(set) var lowSpace = false
    public fileprivate(set) var stops: [Channel: AdmissionStop] = [:]
}

/// A button press creates one recording. Its two consumers run independently until
/// Stop drains both rings and the store returns the durable result.
public final class CallRecording: Sendable {
    private let session: RecordingSession
    public let id: UUID

    package let originUS: Int64

    private init(_ session: RecordingSession, originUS: Int64) {
        self.originUS = originUS
        self.session = session
        id = session.id
    }

    public static func start(microphoneID: UInt32, store: MeetingStore, meetingID: UUID = UUID(),
                             readMacAccess: @escaping @Sendable () -> Int? = RecordingInputs.macAccessCodeNow) async throws -> CallRecording {
        try await start(microphoneID: microphoneID, store: store, meetingID: meetingID, allowedProbeRoot: nil, readMacAccess: readMacAccess)
    }

    package static func start(microphoneID: UInt32, store: MeetingStore, meetingID: UUID = UUID(), allowedProbeRoot: URL?,
                             readMacAccess: @escaping @Sendable () -> Int? = RecordingInputs.macAccessCodeNow) async throws -> CallRecording {
        try await start(microphoneID: microphoneID, store: store, meetingID: meetingID, lock: RecordingLock.acquire(), allowedProbeRoot: allowedProbeRoot,
                        microphoneAccess: { await AVCaptureDevice.requestAccess(for: .audio) },
                        readMacAccess: readMacAccess)
    }

    package static func start(microphoneID: UInt32, store: MeetingStore, meetingID: UUID = UUID(), lock: RecordingLock, allowedProbeRoot: URL? = nil,
                              microphoneAccess: @Sendable () async -> Bool,
                              readMacAccess: @escaping @Sendable () -> Int? = RecordingInputs.macAccessCodeNow,
                              observeWarmup: ((Int64, Int64, Int64) -> Void)? = nil) async throws -> CallRecording {
        let activity = RecordingActivity.begin()
        do {
            guard await microphoneAccess() else { throw RecordingFailure.microphoneDenied }
            try Task.checkCancellation()
            let directory = try StabilityJournal.directory(for: store.root, allowedRoot: allowedProbeRoot)
            let recorder = try await store.createRecording(id: meetingID)
            let probe: StabilityJournal?
            do { probe = try directory.map { try StabilityJournal.open(in: $0, meeting: recorder.id) } }
            catch {
                _ = try? await recorder.close(endUS: 0)
                throw error
            }
            let microphone = MicrophoneOpening { try MicrophoneSource(id: microphoneID) }
            let mac = MacRecordingSource(probeRoot: allowedProbeRoot, readAccess: readMacAccess)
            let setup = Task { await mac.rebuild() }
            // Only a previously authorized tap can delay arming. Keep the selected
            // input draining while HAL sets up; a first permission dialog never blocks it.
            let warmClock = try CaptureClock(startUS: recordingHostUS())
            let discard = CapturePCM { _, _, _ in }
            let lead = await warmupLead(clock: warmClock, authorized: readMacAccess() == 0, microphoneReady: { microphone.settled },
                                        outputLatency: { mac.outputLatencyUS }, drain: { now in
                try? microphone.read(discard, clock: warmClock, access: nil, now: now)
            })
            let warmed = recordingHostUS()
            let mic = microphone.joined
            // An input may be identifiable even when its stream cannot be opened.
            if mic == nil, let timing = try? ProbeDeviceIO.reportedTiming(microphoneID, scope: kAudioDevicePropertyScopeInput),
               let selected = try? ProbeDeviceIO.meetingDevice(microphoneID, latencyUS: timing.delayUS) {
                recorder.devices.append(selected, role: .microphone, at: 0)
            }
            let recording = try await begin(recorder: recorder, lock: lock, mic: mic, mac: mac, setup: setup, leadUS: lead, activity: { activity }, probe: probe)
            observeWarmup?(warmClock.origin, warmed, recording.originUS - lead)
            return recording
        } catch {
            activity.end()
            await lock.release()
            throw error
        }
    }

    // Drain the selected microphone until the authorized tap reports its latency.
    // A microphone waits within the same window, including the lead to frame zero;
    // a later one joins the running recording. Place frame zero after in-flight output packets.
    static func warmupLead(clock: CaptureClock, authorized: Bool, microphoneReady: () -> Bool = { true },
                           outputLatency: () -> Int64?, drain: (Int64) -> Void, now: () -> Int64 = recordingHostUS,
                           wait: () async -> Void = { try? await Task.sleep(for: .milliseconds(5)) }) async -> Int64 {
        let deadline = clock.origin + 750_000
        func lead() -> Int64 { (outputLatency() ?? 0) + 50_000 }
        while !Task.isCancelled && (authorized && outputLatency() == nil && now() < deadline
                                    || !microphoneReady() && now() < deadline - lead()) {
            drain(now())
            await wait()
        }
        return lead()
    }

    package static func begin(recorder: MeetingRecorder, lock: RecordingLock, mic: (any RecordingSource)?,
                      mac: any RecordingSource, setup: Task<Void, Never>? = nil, leadUS: Int64 = 0,
                      journal: RebuildJournal? = nil, activity: @Sendable () -> RecordingActivity = RecordingActivity.begin,
                      probe: StabilityJournal? = nil, time: RecordingTime = .system,
                      deadlineClock: (any RecordingDeadlineClock)? = nil,
                      observeDrainDeadline: (@Sendable (SuspendingClock.Instant, SuspendingClock.Instant) -> Void)? = nil,
                      checkSpace: @escaping @Sendable (MeetingRecorder) -> Bool = { $0.volumeIsLow() }) async throws -> CallRecording {
        let initial = time.sample()
        let clock = try CaptureClock(startUS: initial.absoluteUS + leadUS)
        if let probe { await recorder.observePartWrites { probe.partWrite($0) } }
        let session = RecordingSession(activity: activity(), probe: probe, recorder: recorder, lock: lock, clock: clock,
                                       time: time, initial: initial, journal: journal ?? RebuildJournal(directory: recorder.directory),
                                       deadlineClock: deadlineClock ?? recorder.deadlineClock, observeDrainDeadline: observeDrainDeadline)
        await session.listen(mic: mic, mac: mac, setup: setup, checkSpace: checkSpace)
        if leadUS > 0 { try? await Task.sleep(for: .microseconds(leadUS)) }
        if Task.isCancelled {
            _ = try? await session.stop()
            throw CancellationError()
        }
        return CallRecording(session, originUS: clock.origin)
    }

    #if DEBUG
    package func setTrialReading(_ enabled: Bool) async throws {
        guard let source = await session.trialSource, source.trial == .silence else {
            throw RecordingTrial.Failure.invalidResult
        }
        try await source.setTrialReading(enabled)
    }

    package func requestTrialRebuild() async {
        guard await session.trialSource?.trial == .hour else { return }
        await session.requestTrialRebuild()
    }
    #endif
    public func snapshot() async -> RecordingProgress { await session.snapshot() }
    public func pause() async throws { try await session.pause() }
    public func resume() async throws { try await session.resume() }
    public func stop() async throws -> StoredRecording { try await session.stop() }

    deinit {
        let session = self.session
        Task { _ = try? await session.stop() }
    }
}

/// Each consumer signals after device cleanup. The timeout also ends the stream
/// so Stop can move on even if a device never returns from setup or teardown.
struct RecordingConsumerDrain: Sendable {
    private let completion = AsyncStream<Void>.makeStream()

    func finished() { completion.continuation.finish() }

    func wait(until deadline: SuspendingClock.Instant, requestedAt: SuspendingClock.Instant = .now,
              clock: any RecordingDeadlineClock = SuspendingClock(),
              observe: (@Sendable (SuspendingClock.Instant, SuspendingClock.Instant) -> Void)? = nil) async {
        observe?(requestedAt, deadline)
        let timeout = Task {
            try await clock.sleep(until: deadline, tolerance: nil)
            finished()
        }
        defer { timeout.cancel() }
        for await _ in completion.stream {}
    }
}

private actor RecordingSession {
    nonisolated let id: UUID
    private let activity: RecordingActivity
    private let probe: StabilityJournal?
    private var probeTask: Task<Void, Never>?
    private let recorder: MeetingRecorder
    private let lock: RecordingLock
    private let journal: RebuildJournal
    private let time: RecordingTime
    private var sources: [any RecordingSource] = []
    private var previous: RecordingTime.Sample
    private var clock: CaptureClock
    private var progress = RecordingProgress()
    private var consumers: [Task<Void, Never>] = []
    private let deadlineClock: any RecordingDeadlineClock
    private let observeDrainDeadline: (@Sendable (SuspendingClock.Instant, SuspendingClock.Instant) -> Void)?
    private let drained = RecordingConsumerDrain()
    private var runningConsumers = 2
    private var unfinishedChannels: Set<Channel> = [.mic, .remote]
    private var spaceTask: Task<Void, Never>?
    private var closeTask: Task<StoredRecording, Error>?
    private var trialRebuildPending = false
    private var openingMicrophone: MicrophoneOpening?
    #if DEBUG
    fileprivate var trialSource: MacRecordingSource?
    func requestTrialRebuild() { trialRebuildPending = true }
    #endif
    private var stopHostUS: Int64?

    init(activity: RecordingActivity, probe: StabilityJournal?, recorder: MeetingRecorder, lock: RecordingLock, clock: CaptureClock,
         time: RecordingTime, initial: RecordingTime.Sample, journal: RebuildJournal, deadlineClock: any RecordingDeadlineClock,
         observeDrainDeadline: (@Sendable (SuspendingClock.Instant, SuspendingClock.Instant) -> Void)?) {
        self.deadlineClock = deadlineClock
        self.observeDrainDeadline = observeDrainDeadline
        self.activity = activity
        self.probe = probe
        self.journal = journal
        self.recorder = recorder
        self.id = recorder.id
        self.lock = lock
        self.time = time
        previous = initial
        self.clock = clock
    }

    func listen(mic: (any RecordingSource)?, mac: any RecordingSource, setup: Task<Void, Never>?,
                checkSpace: @escaping @Sendable (MeetingRecorder) -> Bool) {
        sources = [mic, mac].compactMap { $0 }
        if let opening = mic as? MicrophoneOpening {
            openingMicrophone = opening
            progress.microphoneLost = true
        }
        if let probe {
            probeTask = Task.detached { [origin = clock.origin] in
                while !Task.isCancelled {
                    probe.sample(origin: origin, mic: mic, mac: mac)
                    do { try await Task.sleep(for: .seconds(1), clock: .suspending) } catch { return }
                }
            }
        }
        spaceTask = Task.detached { [weak self, recorder] in
            while !Task.isCancelled {
                let low = checkSpace(recorder)
                guard !Task.isCancelled else { return }
                await self?.space(low)
                do { try await Task.sleep(for: .seconds(1), clock: .suspending) } catch { return }
            }
        }
        #if DEBUG
        trialSource = mac as? MacRecordingSource
        #endif
        for (ch, source) in [(Channel.mic, mic), (.remote, Optional(mac))] {
            consumers.append(Task.detached { [self] in
                if let source {
                    await consume(ch, source: source, initialSetup: ch == .remote ? setup : nil)
                } else {
                    await failed(ch, error: RecordingFailure.sourceLost)
                }
                await consumerFinished()
            })
        }
        Task { [weak self, recorder] in
            for await stop in recorder.stops { await self?.receive(stop) }
        }
    }

    private func consumerFinished() {
        runningConsumers -= 1
        if runningConsumers == 0 { drained.finished() }
    }

    private nonisolated func consume(_ ch: Channel, source: any RecordingSource, initialSetup: Task<Void, Never>?) async {
        var setup = initialSetup
        do {
            let track = try await RecordingTrack(channel: ch, recorder: recorder, source: source, clock: clock,
                                                 journal: ch == .remote ? journal : nil, probe: probe)
            while true {
                let (clock, stop, now, forced) = await timeline(ch)
                let final = stop.map { now - $0 >= 250_000 } ?? false
                if final { await setup?.value; setup = nil }
                try Task.checkCancellation()
                let reading = try await track.step(clock: clock, now: now, final: final, forceTrial: forced)
                await update(ch, reading: reading, final: final)
                if final { break }
                if reading.rebuild && stop == nil {
                    if let setup { await setup.value }
                    setup = Task { await source.rebuild() }
                }
                try await time.waitForNextRead()
            }
        } catch { if !Task.isCancelled { await failed(ch, error: error) } }
        if let setup { await setup.value }
        // The final read already reported any delivery loss. HAL cleanup cannot
        // invalidate frames accepted by the store.
        try? await source.finish()
    }

    private func timeline(_ channel: Channel) -> (CaptureClock, Int64?, Int64, Bool) {
        let forced = channel == .remote && trialRebuildPending
        if forced { trialRebuildPending = false }
        let now = sampleTimeline()
        return (clock, stopHostUS, now, forced)
    }

    private func sampleTimeline() -> Int64 {
        let now = time.sample()
        defer { previous = now }
        let slept = (now.continuousUS - previous.continuousUS) - (now.absoluteUS - previous.absoluteUS)
        if clock.phase == .recording && slept > 1_000_000 {
            if let wake = time.wakeUS(), wake > previous.absoluteUS, wake <= now.absoluteUS {
                clock.insertSleep(at: wake, durationUS: slept)
            } else {
                let latest = sources.compactMap(\.latestPresentationEndUS).max() ?? previous.absoluteUS
                let boundary = min(now.absoluteUS, max(previous.absoluteUS, latest))
                clock.insertSleep(at: boundary, durationUS: slept, fallbackFromUS: previous.absoluteUS)
            }
        }
        return now.absoluteUS
    }
    private func receive(_ stop: AdmissionStop) {
        progress.stops[stop.channel] = stop
        if progress.stops.count == 2 { activity.end() }
        if stop.channel == .mic { progress.micLevel = 0 } else { progress.macLevel = 0 }
    }
    private func space(_ low: Bool) { progress.lowSpace = low }

    private func failed(_ ch: Channel, error: Error) async {
        if case RecordingFailure.admissionStopped(let stop) = error { receive(stop); return }
        if ch == .mic, case RecordingFailure.sourceLost = error { progress.microphoneLost = true }
        if let stop = try? await recorder.sourceLost(ch, atUS: clock.elapsedUS(at: time.sample().absoluteUS)) { receive(stop) }
    }

    private func update(_ ch: Channel, reading: RecordingTrack.Reading, final: Bool) {
        if final { unfinishedChannels.remove(ch) }
        if ch == .mic, reading.delivered, openingMicrophone != nil {
            openingMicrophone = nil
            progress.microphoneLost = false
        }
        guard progress.stops[ch] == nil else { return }
        if ch == .mic { progress.micLevel = reading.level }
        else {
            progress.macStatus = reading.status
            progress.macLevel = reading.level
            progress.segments = reading.segments
            progress.rebuilds = reading.events
        }
    }

    func snapshot() async -> RecordingProgress {
        if await recorder.diskFull { progress.lowSpace = true }
        progress.elapsedUS = clock.elapsedUS(at: time.sample().absoluteUS)
        progress.paused = clock.phase == .paused
        return progress
    }

    func pause() throws {
        let now = sampleTimeline()
        try clock.pause(at: max(clock.origin, now))
    }

    func resume() throws {
        let now = sampleTimeline()
        try clock.resume(at: now)
    }

    public func stop() async throws -> StoredRecording {
        activity.end()
        openingMicrophone?.cancel()
        if let closeTask { return try await closeTask.value }
        if stopHostUS == nil { stopHostUS = max(clock.origin, sampleTimeline()) }
        let requestedAt = deadlineClock.now
        let deadline = deadlineClock.deadline(for: .drain, from: requestedAt)
        let end = try clock.stop(at: stopHostUS!)
        spaceTask?.cancel()
        probeTask?.cancel()
        let task = Task { [drained, consumers, recorder, lock, journal, probeTask, probe] in
            await drained.wait(until: deadline, requestedAt: requestedAt, clock: deadlineClock, observe: observeDrainDeadline)
            for consumer in consumers { consumer.cancel() }
            async let flushed: Void = journal.finish()
            let saved = try await recorder.close(endUS: end, unfinishedChannels: unfinishedChannels)
            await lock.release()
            if let probe {
                Task.detached {
                    await probeTask?.value
                    probe.finish(endUS: end)
                }
            }
            await flushed
            return saved
        }
        closeTask = task
        do { return try await task.value }
        catch { closeTask = nil; throw error }
    }
}
