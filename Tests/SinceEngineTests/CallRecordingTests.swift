#if DEBUG
import CoreAudio
import Foundation
import os
import Testing
@testable import WhisprCapture
import WhisprCore
import WhisprMeetings

@Test func buttonRecordingKeepsAuthorizedWarmupAndPresentationLead() async throws {
    let clock = try CaptureClock(startUS: 500_000)
    for (authorized, readyAfter, latency, expectedWarmup) in [
        (true, 100_000, 32_000, 100_000), (true, 900_000, 32_000, 750_000), (false, 900_000, 32_000, 0)
    ] {
        var elapsed = 0
        var drained = [Int64]()
        let lead = await CallRecording.warmupLead(clock: clock, authorized: authorized,
            outputLatency: { elapsed >= readyAfter ? Int64(latency) : nil }, drain: { drained.append($0) },
            now: { clock.origin + Int64(elapsed) }, wait: { elapsed += 5_000 })
        #expect(elapsed == expectedWarmup)
        #expect(drained.count == expectedWarmup / 5_000)
        #expect(lead == (elapsed >= readyAfter ? Int64(latency) : 0) + 50_000)
    }
}

@Test func recordingArmsBothSourcesOnTheFutureOriginWithoutCallModels() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let lock = try RecordingLock.acquire(in: root)
    let lead = await CallRecording.warmupLead(clock: try CaptureClock(startUS: recordingHostUS()),
                                              authorized: true, outputLatency: { 32_000 }, drain: { _ in })
    let before = recordingHostUS()
    let session = try await CallRecording.begin(recorder: recorder, lock: lock,
        mic: SyntheticRecordingSource(.mic, .silence), mac: SyntheticRecordingSource(.remote, .silence), leadUS: lead)
    #expect(session.originUS >= before + 82_000)
    #expect(session.originUS <= recordingHostUS())
    _ = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
    try await store.close()
}
#endif

/// Feed native packets with a known presentation delay; compare storage frames at
/// both access edges, even when a packet straddles Pause and Resume.
private final class DelayedPackets: RecordingSource, @unchecked Sendable {
    var latency: Int64
    var limitUS: Int64?
    var dropped: Span?
    var muted = false
    var newSegment = false
    let amplitude: Float
    var didRead: (@Sendable (Int64) -> Void)?
    var didFinish: (@Sendable () -> Void)?
    var failsCleanup = false
    var denied = false
    var playing: Bool?
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? { playing }
    var producedUntil: Int64?
    init(latency: Int64, amplitude: Float) { self.latency = latency; self.amplitude = amplitude }
    func accessCode(at elapsedUS: Int64) -> Int? { denied ? 1 : 0 }
    func routeChange() -> MacRebuildReason? { nil }
    func rebuild() async {}
    func finish() async throws {
        didFinish?()
        if failsCleanup { throw RecordingFailure.sourceLost }
    }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        if let dropped {
            pcm.noteOverflow(at: clock.origin + dropped.startUS, until: clock.origin + dropped.endUS)
            self.dropped = nil
        }
        if muted { producedUntil = now; didRead?(now - clock.origin); return }
        let now = min(now, limitUS.map { clock.origin + $0 } ?? now)
        if newSegment { pcm.beginSegment(inputLatencyUS: 0); newSegment = false }
        var start = producedUntil ?? clock.origin - latency
        while start < now {
            let end = min(now, start + 10_000)
            let count = Int((end - start) * 24_000 / 1_000_000)
            // Carry a sub-sample tail into the next poll.
            guard count > 0 else { break }
            try [Float](repeating: amplitude, count: count).withUnsafeBufferPointer {
                try pcm.accept($0, channels: 1, start: start, end: end, latency: latency, clock: clock, access: access)
            }
            start = end
        }
        producedUntil = start
        try pcm.present(through: now, clock: clock, access: access)
        didRead?(now - clock.origin)
    }
}

@Test(arguments: [false, true])
func liveMicrophoneSilenceEndsAtStopOrReturningMarker(returns: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.5)
    let track = try RecordingTrack(channel: .mic, recorder: recorder, source: source, clock: clock)
    _ = try await track.step(clock: clock, now: 1_010_000)
    source.muted = true
    _ = try await track.step(clock: clock, now: 31_010_000)
    source.muted = !returns
    let stop: Int64 = returns ? 31_020_000 : 31_010_000
    let duration = try clock.stop(at: stop)
    _ = try await track.step(clock: clock, now: stop, final: true)
    let saved = try await recorder.waitForClose(endUS: duration)
    #expect(saved.outcome == .partial && saved.positions[0].stop == nil)
    #expect(saved.tracks[0].audioGaps == [AudioGap(span: Span(10_000,30_010_000)!, kind: .loss, reason: .noPackets)])
    if returns {
        #expect(try await store.samples(saved.id, channel: .mic, range: Span(30_010_000,30_010_125)!) == [16384,16384,16384])
    }
}

@Test(arguments: [true, false])
func macOverflowBetweenExpectedGapsPreservesNoDataAndIdle(playing: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.5)
    source.muted = true
    source.playing = true
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    for second in 0...6 {
        if second == 4 { source.dropped = Span(3_250_000,3_375_000); source.playing = playing }
        if second == 6 { try clock.stop(at: 7_000_000) }
        _ = try await track.step(clock: clock, now: clock.origin + Int64(second * 1_000_000), final: second == 6)
        _ = try await recorder.waitForCheckpoint(.remote)
    }
    let saved = try await recorder.waitForClose(endUS: 6_000_000)
    let gaps = saved.tracks[1].audioGaps
    #expect(gaps.filter { $0.kind == .loss } == [AudioGap(span: Span(3_250_000,3_375_000)!, kind: .loss, reason: .overflow)])
    #expect(gaps.contains { $0.kind == .macNoData && $0.span.endUS == 3_250_000 })
    #expect(gaps.last?.kind == .macNoData && gaps.last?.span.endUS == (playing ? 6_000_000 : 4_000_000))
    if !playing { #expect(saved.tracks[1].parts.contains { $0.startUS == 4_000_000 }) }
}

@Test func fullPresentationQueuePreservesQueuedPacketsAndFollowingMarker() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let clock = try CaptureClock(startUS: 5_000_000)
    let source = DelayedPackets(latency: 3_200_000, amplitude: 0.5)
    source.producedUntil = clock.origin
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    for elapsed in stride(from: Int64(0), through: 7_000_000, by: 50_000) {
        _ = try await track.step(clock: clock, now: clock.origin + elapsed)
        if elapsed % 250_000 == 0 { _ = try await recorder.waitForCheckpoint(.remote) }
    }
    let saved = try await recorder.waitForClose(endUS: 7_000_000)
    let loss = try #require(saved.tracks[1].audioGaps.first { $0.reason == .overflow })
    #expect(loss.kind == .loss && loss.span.startUS == 6_200_000)
    for start in [loss.span.startUS - 125, loss.span.endUS] {
        #expect(try await store.samples(saved.id, channel: .remote, range: Span(start,start + 125)!) == [16384,16384,16384])
    }
}

@Test(arguments: [false, true])
func firstMacPacketPreservesStartupEdgeAndLaterMissingPacketsRemainLoss(internalLoss: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 5_000_000)
    let source = DelayedPackets(latency: 160_000, amplitude: 0.5)
    source.producedUntil = clock.origin + 167_208
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    _ = try await remote.step(clock: clock, now: clock.origin + 500_000)
    if internalLoss { source.producedUntil = clock.origin + 600_000 }
    try clock.stop(at: clock.origin + 1_000_000)
    _ = try await remote.step(clock: clock, now: clock.origin + 1_000_000, final: true)
    _ = try await recorder.accept(Array(repeating: 1, count: 24_000), channel: .mic, startUS: 0)
    let saved = try await recorder.waitForClose(endUS: 1_000_000)
    try await store.close()
    let reopened = try await MeetingStore.open(in: directory)
    let meeting = try await reopened.recording(saved.id)
    let track = try #require(meeting.tracks.first { $0.channel == .remote })
    #expect(meeting.outcome == (internalLoss ? .partial : .saved))
    #expect(track.parts.first?.startUS == 327_208)
    #expect(track.audioGaps.first?.span == Span(0, 327_208))
    #expect(track.audioGaps.first?.kind.rawValue == "startEdge")
    #expect(track.audioGaps.filter { $0.kind == .loss }.map(\.span) == (internalLoss ? [Span(660_000, 760_000)!] : []))
    let pcm = try await reopened.samples(saved.id, channel: .remote, range: Span(0, 327_250)!)
    #expect(pcm.count == 7854 && pcm.prefix(7853).allSatisfy { $0 == 0 } && pcm.last == 16384)
    try await reopened.close()
}

@Test func accessRevokedDuringRebuildKeepsDeniedGapAndCheckpointsItBeforeStop() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 3_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.5)
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    for t in stride(from: Int64(0), through: 4_000_000, by: 100_000) {
        source.denied = (1_000_000..<3_000_000).contains(t)
        if t == 1_000_000 { source.newSegment = true }
        if t == 4_000_000 { try clock.stop(at: clock.origin + t) }
        _ = try await track.step(clock: clock, now: clock.origin + t, final: t == 4_000_000, forceTrial: t == 900_000)
        if t == 2_500_000 {
            let seen = try await store.recording(recorder.id)
            let gap = try #require(seen.tracks.first { $0.channel == .remote }?.audioGaps.first)
            #expect(gap.kind == .macAccessDenied && gap.span.startUS == 1_000_000 && gap.span.endUS >= 2_000_000)
        }
        if t % 500_000 == 0 { _ = try await recorder.waitForCheckpoint(.remote) }
    }
    _ = try await recorder.waitForClose(endUS: 4_000_000)
    let disk = try await store.recording(recorder.id)
    let gaps = try #require(disk.tracks.first { $0.channel == .remote }).audioGaps
    #expect(gaps.allSatisfy { $0.kind == .macAccessDenied })
    #expect(gaps.first?.span.startUS == 1_000_000 && gaps.last?.span.endUS == 3_000_000)
    try await store.close()
}

@Test func shorterOutputLatencyPreservesOldAudioAndCountsDiscardedIncomingSamplesAsLoss() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 360_000, amplitude: 0.5)
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    for t in stride(from: Int64(0), through: 2_000_000, by: 50_000) {
        if t == 1_050_000 { source.latency = 160_000; source.newSegment = true }
        if t == 2_000_000 { try clock.stop(at: clock.origin + t) }
        _ = try await track.step(clock: clock, now: clock.origin + t, final: t == 2_000_000, forceTrial: t == 1_000_000)
        if t > 0 {
            _ = try await recorder.accept(Array(repeating: 1, count: 1200), channel: .mic, startUS: t - 50_000)
        }
        if t % 500_000 == 0 { _ = try await recorder.waitForCheckpoint(.mic); _ = try await recorder.waitForCheckpoint(.remote) }
    }
    let saved = try await recorder.waitForClose(endUS: 2_000_000)
    #expect(saved.outcome == .partial)
    #expect(saved.tracks.first { $0.channel == .remote }?.audioGaps == [.init(span: Span(1_160_000, 1_360_000)!, kind: .loss)])
    let audio = try await store.samples(saved.id, channel: .remote, range: Span(0, 2_000_000)!)
    #expect(audio.allSatisfy { $0 == 16_384 })
    try await store.close()
}

@Test func firstPacketAfterStartupTimeoutKeepsNoDataReasonWithoutAnIntermediatePoll() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.5)
    source.producedUntil = clock.origin + 3_100_000
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    try clock.stop(at: clock.origin + 3_200_000)
    _ = try await remote.step(clock: clock, now: clock.origin + 3_200_000, final: true)
    let result = try await recorder.waitForClose(endUS: 3_200_000)
    #expect(result.tracks.first { $0.channel == .remote }?.audioGaps == [AudioGap(span: Span(0, 3_100_000)!, kind: .macNoData)])
    try await store.close()
}

@Test func accessReturnFollowsPresentationLatencyAndBothTracksCutTheSamePause() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 5_000_000)
    let mac = DelayedPackets(latency: 160_000, amplitude: 0.5)
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: mac, clock: clock)
    let local = try RecordingTrack(channel: .mic, recorder: recorder, source: mic, clock: clock)
    for elapsed in stride(from: Int64(0), through: 4_000_000, by: 50_000) {
        let now = clock.origin + elapsed
        mac.denied = (1_000_000..<2_000_000).contains(elapsed)
        if elapsed == 3_050_000 { try clock.pause(at: clock.origin + 3_001_250) }
        if elapsed == 3_200_000 { try clock.resume(at: clock.origin + 3_151_250) }
        if elapsed == 4_000_000 { try clock.stop(at: now) }
        _ = try await remote.step(clock: clock, now: now, final: elapsed == 4_000_000)
        _ = try await local.step(clock: clock, now: now, final: elapsed == 4_000_000)
        if elapsed % 500_000 == 0 {
            _ = try await recorder.waitForCheckpoint(.mic)
            _ = try await recorder.waitForCheckpoint(.remote)
        }
    }
    let end: Int64 = 3_850_000
    let saved = try await recorder.waitForClose(endUS: end)
    #expect(saved.outcome == .saved)
    let range = try #require(Span(0, end))
    let micSamples = try await store.samples(saved.id, channel: .mic, range: range)
    let remoteSamples = try await store.samples(saved.id, channel: .remote, range: range)
    #expect(micSamples.count == 92_400 && remoteSamples.count == 92_400)
    #expect(micSamples.allSatisfy { $0 == 8192 })
    #expect(remoteSamples.prefix(24_000).allSatisfy { $0 == 16384 })
    #expect(remoteSamples[24_000..<51_840].allSatisfy { $0 == 0 })
    #expect(remoteSamples.dropFirst(51_840).allSatisfy { $0 == 16384 })
    try await store.close()
}

#if DEBUG
@Test func hardwareTrialArgumentsOnlyPrepareTheRecordingWindow() {
    for scenario in ["short", "hour", "silence"] {
        let args = ["--recording-trial", scenario]
        #expect(RecordingTrial.scenario(for: args)?.rawValue == scenario)
        #expect(RecordingTrial.scenario(for: args + ["--start"]) == nil)
        #expect(RecordingTrial.scenario(for: args + ["--check"]) == nil)
    }
}
#endif

@Test func halCleanupErrorAfterDrainPreservesStoredAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    let mac = DelayedPackets(latency: 0, amplitude: 0.5)
    let readers = OSAllocatedUnfairLock(initialState: Set<Channel>())
    mic.didRead = { elapsed in if elapsed > 125 { _ = readers.withLock { $0.insert(.mic) } } }
    mac.didRead = { elapsed in if elapsed > 125 { _ = readers.withLock { $0.insert(.remote) } } }
    mic.failsCleanup = true
    mac.failsCleanup = true
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root), mic: mic, mac: mac)
    try await waitForTestEvent("both capture sources to deliver their first samples") {
        readers.withLock { $0.count == 2 }
    }
    let saved = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
    #expect(saved.outcome == .saved)
    for track in saved.positions {
        #expect(track.closed && track.stop == nil)
        let audio = try await store.samples(saved.id, channel: track.channel, range: #require(Span(0, track.confirmedUS)))
        #expect(audio.contains(track.channel == .mic ? 8192 : 16384))
    }
    try await store.close()
}

@Test func syntheticPacketPollBeforeOneMoreSampleDoesNotIntroduceLoss() throws {
    let clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.25)
    var frames: [Int64] = []
    let pcm = CapturePCM { first, samples, _ in
        frames.append(contentsOf: first..<(first + Int64(samples.count)))
    }
    for elapsed: Int64 in [10_001, 20_000] {
        try source.read(pcm, clock: clock, access: nil, now: clock.origin + elapsed)
    }
    #expect(frames == Array(Int64(0)..<480))
}

@Test func previousTapTeardownErrorIsDiagnosticOnly() async throws {
    let tap = ProbeSystemTap()
    tap.observation.withLock { $0.counters["remoteStopError"] = -1 }
    let mac: any RecordingSource = MacRecordingSource(tap: tap, readAccess: { 0 })
    try await mac.finish()
    #expect(tap.observation.withLock { $0.counters["remoteStopError"] } == -1)
}

#if DEBUG
private final class SwitchingRoute: RecordingSource, @unchecked Sendable {
    var switchInput = false
    var justSwitched = false
    var frame: Int64 = 0
    var zeroSamples = 0
    func routeChange() -> MacRebuildReason? {
        defer { justSwitched = false }
        return justSwitched ? .defaultInput : nil
    }
    func accessCode(at elapsedUS: Int64) -> Int? { 0 }
    func rebuild() async {}
    func finish() async {}
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        let end = CapturePCM.frame(at: now - clock.origin)
        if switchInput && frame == 24_000 {
            pcm.beginSegment(inputLatencyUS: 0)
            frame += 1_392
        } // 58 ms without frames.
        guard end > frame else { return }
        let samples: [Float] = (frame..<end).map { i in
            if switchInput && i < 24_000 + 1_392 + 24_240 { zeroSamples += 1; return 0 }
            return 0.5
        }
        try samples.withUnsafeBufferPointer {
            try pcm.accept($0, channels: 1, start: clock.origin + frame * 125 / 3,
                           end: now, clock: clock, access: access)
        }
        frame = end
    }
}

@Test func switchedHeadsetMarksOnlyMissingFramesAndKeepsFirstReturningSample() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let source = SwitchingRoute()
    let clock = try CaptureClock(startUS: 5_000_000)
    let mic = try RecordingTrack(channel: .mic, recorder: recorder, source: SyntheticRecordingSource(.mic, .silence), clock: clock)
    let mac = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    for t in stride(from: Int64(0), through: 3_000_000, by: 50_000) {
        if t == 1_000_000 { source.justSwitched = true }
        if t > 1_000_000 { source.switchInput = true }
        let reading = try await mac.step(clock: clock, now: clock.origin + t, final: t == 3_000_000)
        if t == 1_000_000 { #expect(reading.rebuild) }
        _ = try await mic.step(clock: clock, now: clock.origin + t)
        if t % 500_000 == 0 { _ = try await recorder.waitForCheckpoint(.mic); _ = try await recorder.waitForCheckpoint(.remote) }
    }
    let saved = try await recorder.waitForClose(endUS: 3_000_000)
    let gaps = try #require(saved.tracks.first { $0.channel == .remote }).audioGaps
    #expect(source.zeroSamples == 24_240)
    #expect(saved.outcome == .saved && gaps.allSatisfy { $0.kind == .macNoData })
    #expect(gaps.first?.span.startUS == 1_000_000 && gaps.last?.span.endUS == 1_058_000)
    #expect(zip(gaps, gaps.dropFirst()).allSatisfy { $0.span.endUS == $1.span.startUS })
    let range = try #require(Span(0, 3_000_000))
    let remote = try await store.samples(saved.id, channel: .remote, range: range)
    #expect(remote[23_999] == 16384 && remote[24_000..<49_632].allSatisfy { $0 == 0 } && remote[49_632] == 16384)
    #expect(try await store.samples(saved.id, channel: .mic, range: range).allSatisfy { $0 == 8192 })
    try await store.close()
}
#endif

#if DEBUG
private final class FirstPermission: RecordingSource, @unchecked Sendable {
    private var startUS: Int64 = 4_000_000
    var live = false
    var grantObserved = false
    func accessCode(at elapsedUS: Int64) -> Int? {
        grantObserved = elapsedUS >= 4_000_000
        return grantObserved ? 0 : 2
    }
    func rebuild() async { live = grantObserved }
    func routeChange() -> MacRebuildReason? { nil }
    func finish() async {}
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        // The old tap supplies no buffers. Start the new tap at the grant boundary.
        let end = now - clock.origin
        guard live, end > startUS else { return }
        let samples = [Float](repeating: 0.5, count: Int((end - startUS) * 24_000 / 1_000_000))
        try samples.withUnsafeBufferPointer {
            try pcm.accept($0, channels: 1, start: clock.origin + startUS, end: now, clock: clock, access: access)
        }
        startUS = end
    }
}

@Test func firstGrantRearmsMacWithoutStoppingMicrophone() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let clock = try CaptureClock(startUS: 1_000_000)
    let source = FirstPermission()
    let mac = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    let mic = try RecordingTrack(channel: .mic, recorder: recorder, source: SyntheticRecordingSource(.mic, .silence), clock: clock)
    for t in stride(from: Int64(0), through: 6_000_000, by: 100_000) {
        let reading = try await mac.step(clock: clock, now: clock.origin + t, final: t == 6_000_000)
        if t == 4_000_000 { #expect(reading.rebuild) }
        if reading.rebuild { await source.rebuild() }
        _ = try await mic.step(clock: clock, now: clock.origin + t)
        if t % 500_000 == 0 { _ = try await recorder.waitForCheckpoint(.mic); _ = try await recorder.waitForCheckpoint(.remote) }
    }
    let saved = try await recorder.waitForClose(endUS: 6_000_000)
    #expect(saved.outcome == .saved)
    let range = try #require(Span(0, 6_000_000))
    #expect(try await store.samples(saved.id, channel: .mic, range: range).allSatisfy { $0 == 8192 })
    let remote = try await store.samples(saved.id, channel: .remote, range: range)
    #expect(remote.suffix(24_000).allSatisfy { $0 == 16384 })
    try await store.close()
}
#endif

#if DEBUG
@Test func unavailableRebuildJournalPreservesAudioAndRetriesTheEvent() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let writer = RebuildJournal(directory: recorder.directory)
    let file = recorder.directory.appending(path: "mac-rebuilds.jsonl")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    let mac = SyntheticRecordingSource(.remote, .silence)
    let mic = SyntheticRecordingSource(.mic, .silence)
    var clock = try CaptureClock(startUS: 3_000_000)
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: mac, clock: clock, journal: writer)
    let local = try RecordingTrack(channel: .mic, recorder: recorder, source: mic, clock: clock)
    for t in stride(from: Int64(0), through: 1_000_000, by: 100_000) {
        if t == 800_000 { try FileManager.default.removeItem(at: file) }
        if t == 1_000_000 { try clock.stop(at: clock.origin + t) }
        let reading = try await remote.step(clock: clock, now: clock.origin + t, final: t == 1_000_000,
                                            forceTrial: t == 500_000)
        if t == 500_000 { #expect(reading.rebuild && reading.events.last?.reason == .forcedTrial) }
        _ = try await local.step(clock: clock, now: clock.origin + t, final: t == 1_000_000)
    }
    await writer.finish()
    let saved = try await recorder.waitForClose(endUS: 1_000_000)
    #expect(saved.outcome == .saved)
    #expect(saved.tracks.allSatisfy { $0.audioGaps.isEmpty })
    let event = try JSONDecoder().decode(RebuildEvent.self, from: Data(contentsOf: file))
    #expect(event.positionUS == 500_000 && event.reason == .forcedTrial)
    try await store.close()
}
#endif

#if DEBUG
private final class RebuildingSyntheticMac: RecordingSource, @unchecked Sendable {
    private let source: SyntheticRecordingSource
    var didRead: (@Sendable (Int64) -> Void)?
    private var firstRoute = true
    init(_ scenario: RecordingFixture.Scenario) { source = SyntheticRecordingSource(.remote, scenario) }
    func routeChange() -> MacRebuildReason? {
        defer { firstRoute = false }
        return firstRoute ? .defaultOutput : nil
    }
    func accessCode(at elapsedUS: Int64) -> Int? { 0 }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        try source.read(pcm, clock: clock, access: access, now: now)
        didRead?(now - clock.origin)
    }
    func rebuild() async {}
    func finish() async {}
}

@Test func stopRetriesRebuildJournalAfterRemoteOverflow() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let file = recorder.directory.appending(path: "mac-rebuilds.jsonl")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: SyntheticRecordingSource(.mic, .silence), mac: RebuildingSyntheticMac(.overflow))
    let marker = try #require(Span(1_400_000, 1_400_125))
    try await waitForTestEvent("remote marker after overflow to reach disk") {
        let meeting = try await store.recording(recorder.id)
        guard let remote = meeting.positions.first(where: { $0.channel == .remote }),
              remote.confirmedUS >= marker.endUS else { return false }
        return try await store.samples(recorder.id, channel: .remote, range: marker) == [16384,16384,16384]
    }
    #expect(await session.snapshot().stops.isEmpty)
    try FileManager.default.removeItem(at: file)
    let saved = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
    #expect(saved.outcome == .partial)
    #expect(saved.tracks[1].audioGaps.contains(AudioGap(span: Span(1_000_000,1_250_000)!, kind: .loss, reason: .overflow)))
    #expect(try await store.samples(saved.id, channel: .remote, range: marker) == [16384,16384,16384])
    let event = try JSONDecoder().decode(RebuildEvent.self, from: Data(contentsOf: file))
    #expect(event.reason == .defaultOutput)
    try await store.close()
}
#endif

#if DEBUG
@Test func injectedDrainClockReleasesStopWhileSetupIsHeld() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let clock = TestRecordingClock()
    let setup = AsyncStream<Void>.makeStream()
    let held = Task { for await _ in setup.stream {} }
    defer { setup.continuation.finish() }
    let session = try await CallRecording.begin(recorder: store.createRecording(), lock: RecordingLock.acquire(in: root),
        mic: SyntheticRecordingSource(.mic, .silence), mac: SyntheticRecordingSource(.remote, .silence),
        setup: held, deadlineClock: clock)
    let stop = Task { try await session.stop() }
    try await clock.waitForArm(.drain)
    clock.advance(by: .seconds(4))
    let saved = try await withTestWatchdog("Stop to close the meeting while setup is held") { try await stop.value }
    #expect(saved.id == session.id)
}

@Test func completedConsumersReleaseStopImmediatelyWithoutWaitingForItsDeadline() async throws {
    let drain = RecordingConsumerDrain()
    drain.finished()
    try await withTestWatchdog("completed consumers to release the drain before its deadline") {
        await drain.wait(until: .now + .seconds(60))
    }
}

@Test func stopPassesFourSecondsToConsumerDrain() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock(),
                                            databaseClock: SuspendingClock())
    let budgets = AsyncStream<Duration>.makeStream()
    let session = try await CallRecording.begin(recorder: store.createRecording(), lock: RecordingLock.acquire(in: root),
        mic: SyntheticRecordingSource(.mic, .silence), mac: SyntheticRecordingSource(.remote, .silence),
        deadlineClock: SuspendingClock(), observeDrainDeadline: { now, deadline in budgets.continuation.yield(now.duration(to: deadline)) })
    _ = try await withTestWatchdog("Stop to finish") { try await session.stop() }
    budgets.continuation.finish()
    var iterator = budgets.stream.makeAsyncIterator()
    let budget = try #require(await iterator.next(), "Stop did not pass a deadline to the drain")
    #expect((Duration.milliseconds(3500)...Duration.milliseconds(4500)).contains(budget))
}

@Test(arguments: [false, true])
func stopBoundsBothConsumersAndIgnoresStalledSpaceProbe(blockSetup: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock(),
                                            databaseClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let setup = AsyncStream<Void>.makeStream()
    let blocked = Task { for await _ in setup.stream {} }
    let space = DispatchSemaphore(value: 0)
    let started = AsyncStream<Void>.makeStream()
    let drainClock = TestRecordingClock()
    let observedDrainBudget = OSAllocatedUnfairLock<Duration?>(initialState: nil)
    defer { setup.continuation.finish(); space.signal() }
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    let micRead = AsyncStream<Void>.makeStream()
    let micFinished = AsyncStream<Void>.makeStream()
    mic.didRead = { if $0 >= 60_000 { micRead.continuation.finish() } }
    mic.didFinish = { micFinished.continuation.finish() }
    let mac = DelayedPackets(latency: 0, amplitude: 0.5)
    mac.limitUS = 60_000
    mac.playing = false
    let macFinished = AsyncStream<Void>.makeStream()
    let lastPacket = AsyncStream<Void>.makeStream()
    mac.didRead = { if $0 >= 60_000 { lastPacket.continuation.finish() } }
    mac.didFinish = { macFinished.continuation.finish() }
    // Keep capture time pinned at 60 ms until Stop so a slow pre-Stop pause cannot
    // trigger idle silence commits past the last delivered Mac packet.
    let origin: Int64 = 10_000_000
    let timeline = OSAllocatedUnfairLock(initialState: (started: false, us: origin))
    let time = RecordingTime(sample: {
        let us = timeline.withLock { state -> Int64 in
            if !state.started {
                state.started = true
                return state.us
            }
            if state.us == origin { state.us = origin + 60_000 }
            return state.us
        }
        return RecordingTime.Sample(absoluteUS: us, continuousUS: us)
    }, wakeUS: { nil })
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: mic, mac: mac,
        setup: blockSetup ? blocked : nil, time: time, deadlineClock: drainClock,
        observeDrainDeadline: { now, deadline in
            observedDrainBudget.withLock { $0 = now.duration(to: deadline) }
            timeline.withLock { $0.us = origin + 370_000 }
        },
        checkSpace: { _ in
            started.continuation.yield(())
            space.wait()
            return false
        })
    try await withTestWatchdog("free-space probe to enter") { for await _ in started.stream { break } }
    try await withTestWatchdog("microphone to deliver its first samples") { for await _ in micRead.stream {} }
    try await withTestWatchdog("last synthetic Mac packet") { for await _ in lastPacket.stream {} }
    timeline.withLock { $0.us = origin + 120_000 }
    let saved: StoredRecording
    if blockSetup {
        let expectedDeadline = drainClock.now + RecordingDeadline.drain.duration
        let stop = Task { try await session.stop() }
        try await drainClock.waitForArm(.drain)
        try await withTestWatchdog("healthy microphone consumer to drain before Mac timeout") {
            for await _ in micFinished.stream {}
        }
        drainClock.advance(by: .milliseconds(3999))
        #expect(drainClock.earliestElapsedDeadline == nil)
        #expect(try await store.recording(recorder.id).outcome == .recording)
        drainClock.advance(by: .milliseconds(1))
        saved = try await withTestWatchdog("Stop while setup and the free-space probe are held") { try await stop.value }
        #expect(observedDrainBudget.withLock { $0 } == RecordingDeadline.drain.duration)
        #expect(drainClock.earliestElapsedDeadline == expectedDeadline)
        #expect(saved.outcome == .partial)
        #expect(saved.tracks[1].audioGaps.last?.reason == .noPackets)
        #expect(saved.tracks[1].audioGaps.last?.span.startUS == 60_000)
    } else {
        saved = try await withTestWatchdog("Stop while the free-space probe is held") { try await session.stop() }
        #expect(observedDrainBudget.withLock { $0 } == RecordingDeadline.drain.duration)
        #expect(drainClock.earliestElapsedDeadline == nil)
        #expect(saved.outcome == .saved)
    }
    space.signal()
    #expect(!saved.tracks[0].parts.isEmpty)
    setup.continuation.finish()
    await blocked.value
    try await withTestWatchdog("late Mac consumer to finish cleanup") { for await _ in macFinished.stream {} }
    #expect(try await store.recording(saved.id).tracks[1].audioGaps == saved.tracks[1].audioGaps)
}

@Test func stopWithBlockedDiskReturnsPartialAndKeepsHealthyMicrophone() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = DispatchSemaphore(value: 0)
    let entered = AsyncStream<Void>.makeStream()
    let clock = TestRecordingClock()
    let drain = AsyncStream<Void>.makeStream()
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: clock) { ch, point in
        if ch == .remote && point == .beforeSeal {
            entered.continuation.yield(())
            gate.wait()
        }
    }
    defer { gate.signal() }
    let recorder = try await store.createRecording()
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: SyntheticRecordingSource(.mic, .silence), mac: SyntheticRecordingSource(.remote, .stalledDisk),
        observeDrainDeadline: { _, _ in drain.continuation.finish() })
    try await withTestWatchdog("remote disk writer to enter its blocked write") {
        for await _ in entered.stream { break }
    }
    try await clock.waitForArm(.part(.remote))
    clock.advance(by: .seconds(1))
    let expectedExpiry = clock.now + .seconds(4)
    let stop = Task {
        let saved = try await session.stop()
        #expect(clock.now == expectedExpiry)
        return saved
    }
    try await withTestWatchdog("Stop to enter the consumer drain") {
        for await _ in drain.stream {}
    }
    try await clock.waitForArm(.close)
    try await clock.waitForArm(.part(.remote), count: 2)
    try await waitForTestEvent("healthy microphone to close while the remote writer is held") {
        try await store.recording(recorder.id).positions.first?.closed == true
    }
    clock.advance(by: .milliseconds(3999))
    #expect(try await store.recording(recorder.id).outcome == .recording)
    clock.advance(by: .milliseconds(1))
    let saved = try await withTestWatchdog("Stop to return at the rearmed writer deadline") { try await stop.value }
    #expect(clock.earliestElapsedDeadline == expectedExpiry)
    #expect(saved.outcome == .partial)
    #expect(saved.tracks[1].audioGaps.last?.reason == .diskDelay)
    #expect(try await store.samples(recorder.id, channel: .mic, range: Span(100_000,100_125)!) == [8192,8192,8192])
}

@Test func stalledRebuildJournalDoesNotHoldAudioOrStop() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock(),
                                            databaseClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let journal = RebuildJournal { _, _ in
        signal.yield()
        release.wait()
    }
    let mac = RebuildingSyntheticMac(.returns)
    let audio = AsyncStream<Void>.makeStream()
    mac.didRead = { if $0 >= 100_000 { audio.continuation.finish() } }
    let drainClock = TestRecordingClock()
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: SyntheticRecordingSource(.mic, .silence), mac: mac, journal: journal, deadlineClock: drainClock)
    try await withTestWatchdog("journal write to enter") { for await _ in started { break } }
    try await withTestWatchdog("Mac source to deliver the asserted sample range") { for await _ in audio.stream {} }
    let saved = try await withTestWatchdog("Stop while the journal is held") { try await session.stop() }
    #expect(drainClock.earliestElapsedDeadline == nil)
    #expect(saved.outcome == .saved)
    let slice = try #require(Span(50_000, 100_000))
    #expect(try await store.samples(saved.id, channel: .remote, range: slice) == [Int16](repeating: 16384, count: 1200))
    #expect(try await store.samples(saved.id, channel: .mic, range: slice) == [Int16](repeating: 8192, count: 1200))
    try await store.close()
}
#endif

#if DEBUG
@Test func onlyExternalRunningOutputsCount() throws {
    let own: UInt32 = 7
    let bundles: [UInt32: String] = [8: "io.example.player", 9: ProbeSystemTap.agentMicBundleID]
    func playing(_ running: (UInt32) throws -> Bool) throws -> Bool {
        try ProbeSystemTap.otherOutputPlaying(processes: [7, 8, 9], excluding: own, bundleID: { bundles[$0] }, running: running)
    }
    #expect(try !playing { $0 == own })
    #expect(try playing { $0 == 8 })
    #expect(try !playing { $0 == 9 }, "The tap excludes the microphone agent's voice, so Meet must not wait for it")
    #expect(throws: ProbeFailure.self) { try playing { _ in throw ProbeFailure("unreadable") } }
}

enum IdleCaptureCase: CaseIterable {
    case startup, middle, allQuiet, lateFirst, outageUntilIdle, outageUntilPacket, quietRebuild, quietGrant
    case denialDuringStartup, rebuildDuringStartup, soundToIdleRebuild
}

@Test(arguments: IdleCaptureCase.allCases)
func packetlessIntervalsKeepTheirExactFrames(scenario: IdleCaptureCase) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let source = DelayedPackets(latency: 0, amplitude: 0.5)
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    let mic = try RecordingTrack(channel: .mic, recorder: recorder, source: SyntheticRecordingSource(.mic, .silence), clock: clock)
    let duration: Int64 = switch scenario {
    case .denialDuringStartup, .rebuildDuringStartup, .soundToIdleRebuild: 9
    case .lateFirst: 22
    case .quietRebuild: 133
    case .quietGrant: 65
    default: 126
    }
    func signal(at second: Int64) -> Bool {
        switch scenario {
        case .soundToIdleRebuild: second < 4
        case .rebuildDuringStartup: second >= 5
        case .startup: second >= 120
        case .lateFirst: second >= 21
        case .middle: second < 2 || second >= 122
        case .quietRebuild: second < 10
        case .outageUntilPacket: second >= 125
        default: false
        }
    }
    var events: [RebuildEvent] = []
    var outageObserved = false
    for t in stride(from: Int64(0), through: duration * 1_000_000, by: 250_000) {
        let second = t / 1_000_000
        source.playing = switch scenario {
        case .outageUntilIdle: (120..<125).contains(second)
        case .outageUntilPacket: second >= 120
        case .lateFirst: second >= 20
        case .soundToIdleRebuild: second < 5
        case .denialDuringStartup, .rebuildDuringStartup: second >= 3
        default: signal(at: second)
        }
        source.denied = scenario == .quietGrant && (1..<5).contains(second) || scenario == .denialDuringStartup && second >= 4
        if !signal(at: max(0, t - 1) / 1_000_000) { source.producedUntil = clock.origin + t }
        let shortRebuild = scenario == .rebuildDuringStartup || scenario == .soundToIdleRebuild
        source.newSegment = scenario == .quietRebuild && t == 131_000_000 || shortRebuild && t == 5_000_000
        if t == duration * 1_000_000 { try clock.stop(at: clock.origin + t) }
        let result = try await remote.step(clock: clock, now: clock.origin + t, final: clock.phase == .stopped,
                                           forceTrial: scenario == .quietRebuild && t == 130_000_000 || shortRebuild && t == 4_000_000)
        events = result.events
        if case .noData(let since) = result.status {
            #expect(since == clock.origin + 120_000_000)
            outageObserved = true
        }
        if t > 1_000_000 && !source.denied && source.playing == false && !signal(at: second - 1) {
            #expect(result.status == .silence)
        }
        _ = try await mic.step(clock: clock, now: clock.origin + t, final: clock.phase == .stopped)
        _ = try await recorder.waitForCheckpoint(.mic)
        _ = try await recorder.waitForCheckpoint(.remote)
    }
    let saved = try await recorder.waitForClose(endUS: duration * 1_000_000)
    #expect(saved.outcome == .saved)
    #expect(saved.tracks.first { $0.channel == .mic }?.audioGaps.isEmpty == true)
    let outage = scenario == .outageUntilIdle || scenario == .outageUntilPacket
    #expect(outageObserved == outage)
    #expect(events.map(\.reason) == (outage ? [.noPackets] : [.quietRebuild, .rebuildDuringStartup, .soundToIdleRebuild].contains(scenario) ? [.forcedTrial] :
                                    scenario == .quietGrant ? [.accessAllowed] : []))
    let gaps = try #require(saved.tracks.first { $0.channel == .remote }).audioGaps
    let expected: Span? = switch scenario {
    case .quietRebuild: Span(130_000_000, 131_000_000)
    case .quietGrant: Span(1_000_000, 5_000_000)
    case .denialDuringStartup: Span(4_000_000, 9_000_000)
    case .rebuildDuringStartup: Span(4_000_000, 5_000_000)
    case .soundToIdleRebuild: Span(4_000_000, 5_000_000)
    case .outageUntilIdle, .outageUntilPacket: Span(120_000_000, 125_000_000)
    default: nil
    }
    if let expected {
        #expect(gaps.first?.span.startUS == expected.startUS && gaps.last?.span.endUS == expected.endUS)
        #expect(zip(gaps, gaps.dropFirst()).allSatisfy { $0.span.endUS == $1.span.startUS })
        #expect(gaps.allSatisfy { $0.kind == ([.quietGrant, .denialDuringStartup].contains(scenario) ? .macAccessDenied : .macNoData) })
    } else { #expect(gaps.isEmpty) }
    let samples = try await store.samples(saved.id, channel: .remote, range: Span(0, duration * 1_000_000)!)
    #expect(Int64(samples.count) == duration * 24_000)
    let matches = samples.enumerated().allSatisfy { i, value in value == (signal(at: Int64(i / 24_000)) ? 16384 : 0) }
    #expect(matches)
    try await store.close()
}
#endif

#if DEBUG
@Test(arguments: [false, true])
func firstPacketBeforeDeadlineKeepsItsPrefixAcrossOutputLatency(idleStart: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 5_000_000)
    let source = DelayedPackets(latency: 300_000, amplitude: 0.5)
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: source, clock: clock)
    let since: Int64 = idleStart ? 2_000_000 : 0
    source.producedUntil = clock.origin + since + 2_800_000
    for t in stride(from: Int64(0), through: since + 3_500_000, by: 100_000) {
        source.playing = t >= since
        if t == since + 3_500_000 { try clock.stop(at: clock.origin + t) }
        let reading = try await track.step(clock: clock, now: clock.origin + t, final: clock.phase == .stopped)
        #expect(reading.events.isEmpty)
        _ = try await recorder.waitForCheckpoint(.remote)
    }
    let saved = try await recorder.waitForClose(endUS: since + 3_500_000)
    let gaps = try #require(saved.tracks.first { $0.channel == .remote }).audioGaps
    #expect(gaps == (idleStart ? [] : [.init(span: Span(0, 3_100_000)!, kind: .startEdge)]))
    try await store.close()
}

@Test func callerSuppliedRecordingIDSurvivesStopAndCannotOverwriteAudio() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let id = UUID()
    let recorder = try await store.createRecording(id: id)
    #expect(recorder.id == id)
    try await recorder.requireAccepted([100, 200, 300], channel: .mic, startUS: 0)
    _ = try await recorder.waitForClose(endUS: 125)
    await #expect(throws: MeetingAudioError.self) { try await store.createRecording(id: id) }
    #expect(try await store.samples(id, channel: .mic, range: Span(0, 125)!) == [100, 200, 300])
    try await store.deleteMeeting(id)
    await #expect(throws: MeetingAudioError.self) { try await store.createRecording(id: id) }
    #expect(try await store.closedMeetingIDs().isEmpty)
    try await store.close()
}
/// A HAL start that never returns holds neither Start nor Stop; the Mac track starts at zero.
/// With a Bluetooth output latency the wait and the lead to frame zero still fit the window.
@Test func hungMicrophoneOpenHoldsNeitherStartNorStop() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let gate = DispatchSemaphore(value: 0)
    let late = DelayedPackets(latency: 0, amplitude: 0.25)
    let closed = AsyncStream<Void>.makeStream()
    late.didFinish = { closed.continuation.finish() }
    let warm = try CaptureClock(startUS: 1_000_000)
    let (microphone, waited, lead) = try await withTestWatchdog("Start to leave the warmup window") {
        let microphone = MicrophoneOpening { gate.wait(); return late }
        var elapsed: Int64 = 0
        let lead = await CallRecording.warmupLead(clock: warm, authorized: true, microphoneReady: { microphone.settled },
            outputLatency: { 350_000 }, drain: { _ in }, now: { warm.origin + elapsed }, wait: { elapsed += 5_000 })
        return (microphone, elapsed, lead)
    }
    #expect(waited == 350_000 && lead == 400_000)
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: microphone.joined, mac: DelayedPackets(latency: 0, amplitude: 0.5), deadlineClock: TestRecordingClock())
    #expect(await session.snapshot().microphoneLost)
    try await waitForTestEvent("Mac audio") {
        let progress = await session.snapshot()
        return progress.macLevel > 0.45 && progress.elapsedUS >= 10_000
    }
    // The drain deadline never elapses: Stop returns once both consumers finish.
    let saved = try await withTestWatchdog("Stop while the microphone is opening") { try await session.stop() }
    #expect(try await store.samples(saved.id, channel: .remote, range: Span(0, 10_000)!) == Array(repeating: 16384, count: 240))
    let files = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
    gate.signal()
    try await withTestWatchdog("late microphone to close") { for await _ in closed.stream {} }
    #expect(late.producedUntil == nil)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted() == files)
    try await store.close()
}
/// Opens a microphone when the test calls the returned closure, not on a thread.
private func heldMicrophone(_ open: @escaping @Sendable () throws -> any RecordingSource) -> (MicrophoneOpening, @Sendable () -> Void) {
    let body = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let opening = MicrophoneOpening(run: { run in body.withLock { $0 = run } }, open: open)
    return (opening, { body.withLock { $0 }?() })
}

@Test func microphoneThatAnswersInTimeIsPassedOnUnchanged() async throws {
    let warm = try CaptureClock(startUS: 1_000_000)
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    for fails in [false, true] {
        let (opening, open) = heldMicrophone { if fails { throw RecordingFailure.sourceLost }; return mic }
        var elapsed: Int64 = 0
        let lead = await CallRecording.warmupLead(clock: warm, authorized: true, microphoneReady: { opening.settled },
            outputLatency: { elapsed >= 50_000 ? 32_000 : nil }, drain: { _ in }, now: { warm.origin + elapsed },
            wait: { elapsed += 5_000; if elapsed == 100_000 { open() } })
        #expect(elapsed == 100_000 && lead == 82_000)
        // A failed open keeps the current path: no microphone source, the device row and its stop.
        #expect(fails ? opening.joined == nil : opening.joined === mic)
    }
}

@Test func lateMicrophoneWarningClearsOnceItOpens() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    mic.muted = true
    let reads = AsyncStream<Void>.makeStream()
    mic.didRead = { _ in reads.continuation.yield() }
    let (opening, open) = heldMicrophone { mic }
    let session = try await CallRecording.begin(recorder: store.createRecording(), lock: RecordingLock.acquire(in: root),
        mic: opening.joined, mac: SyntheticRecordingSource(.remote, .silence))
    #expect(await session.snapshot().microphoneLost)
    open()
    // An opened device without packets is still unavailable; the second read follows the first update.
    try await withTestWatchdog("two reads of the opened microphone") { for await _ in reads.stream.prefix(2) {} }
    #expect(await session.snapshot().microphoneLost)
    mic.muted = false
    try await waitForTestEvent("microphone warning to clear") { await session.snapshot().micLevel > 0.2 }
    #expect(await !session.snapshot().microphoneLost)
    _ = try await withTestWatchdog("Stop") { try await session.stop() }
    try await store.close()
}

@Test func stopClosesAMicrophoneThatOpensWhileConsumersDrain() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    let closed = AsyncStream<Void>.makeStream()
    mic.didFinish = { closed.continuation.finish() }
    let (opening, open) = heldMicrophone { mic }
    let drainClock = TestRecordingClock()
    let session = try await CallRecording.begin(recorder: store.createRecording(), lock: RecordingLock.acquire(in: root),
        mic: opening.joined, mac: SyntheticRecordingSource(.remote, .silence), deadlineClock: drainClock)
    let stop = Task { try await session.stop() }
    try await drainClock.waitForArm(.drain)
    open()
    try await withTestWatchdog("late microphone to close") { for await _ in closed.stream {} }
    _ = try await withTestWatchdog("Stop") { try await stop.value }
    #expect(mic.producedUntil == nil)
    try await store.close()
}

/// The late track starts at its real position. Pause and sleep before it opens keep both timelines.
@Test(arguments: ["late", "paused", "slept"])
func lateMicrophoneJoinsAtItsRealTime(scenario: String) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 1_000_000)
    let opensAt: Int64 = scenario == "late" ? 5_000_000 : 3_000_000
    let mic = DelayedPackets(latency: 0, amplitude: 0.25)
    mic.producedUntil = clock.origin + opensAt
    let (opening, open) = heldMicrophone { mic }
    let remote = try RecordingTrack(channel: .remote, recorder: recorder, source: DelayedPackets(latency: 0, amplitude: 0.5), clock: clock)
    let local = try RecordingTrack(channel: .mic, recorder: recorder, source: opening, clock: clock)
    for elapsed in stride(from: Int64(0), through: 8_000_000, by: 100_000) {
        let now = clock.origin + elapsed
        if elapsed == opensAt { open() }
        if scenario == "paused" && elapsed == 2_000_000 { try clock.pause(at: now) }
        if scenario == "paused" && elapsed == 4_000_000 { try clock.resume(at: now) }
        if scenario == "slept" && elapsed == 2_000_000 { clock.insertSleep(at: now, durationUS: 600_000_000) }
        if elapsed == 8_000_000 { try clock.stop(at: now) }
        _ = try await remote.step(clock: clock, now: now, final: elapsed == 8_000_000)
        _ = try await local.step(clock: clock, now: now, final: elapsed == 8_000_000)
        if elapsed % 500_000 == 0 {
            _ = try await recorder.waitForCheckpoint(.mic)
            _ = try await recorder.waitForCheckpoint(.remote)
        }
    }
    let sleep = AudioGap(span: Span(2_000_000, 602_000_000)!, kind: .sleep)
    let (end, first, micGaps, macGaps): (Int64, Int64, [AudioGap], [AudioGap]) = switch scenario {
    case "late": (8_000_000, 5_000_000, [AudioGap(span: Span(0, 5_000_000)!, kind: .loss, reason: .noPackets)], [])
    case "paused": (6_000_000, 2_000_000, [AudioGap(span: Span(0, 2_000_000)!, kind: .loss, reason: .noPackets)], [])
    default: (608_000_000, 603_000_000, [AudioGap(span: Span(0, 2_000_000)!, kind: .loss, reason: .noPackets), sleep,
                                         AudioGap(span: Span(602_000_000, 603_000_000)!, kind: .wakeEdge)], [sleep])
    }
    let saved = try await recorder.waitForClose(endUS: end)
    #expect(saved.tracks.first { $0.channel == .mic }?.audioGaps == micGaps)
    #expect(saved.tracks.first { $0.channel == .remote }?.audioGaps == macGaps)
    let micSamples = try await store.samples(saved.id, channel: .mic, range: Span(first, end)!)
    #expect(micSamples.count == Int((end - first) * 24 / 1_000) && micSamples.allSatisfy { $0 == 8192 })
    for range in scenario == "slept" ? [Span(0, 2_000_000)!, Span(602_000_000, end)!] : [Span(0, end)!] {
        let macSamples = try await store.samples(saved.id, channel: .remote, range: range)
        #expect(macSamples.count == Int(range.durationUS * 24 / 1_000) && macSamples.allSatisfy { $0 == 16384 })
    }
    try await store.close()
}
#endif
