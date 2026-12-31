import CoreAudio
import Foundation
import Testing
import os
import WhisprCaptureHAL
@testable import WhisprCapture
import WhisprCore
import WhisprMeetings

private func deliver(_ samples: [Float], to ring: OpaquePointer, hostUS: UInt64, sampleTime: Double? = nil, scalar: Double? = nil) {
    var stamp = AudioTimeStamp()
    stamp.mFlags = .hostTimeValid
    if let sampleTime { stamp.mFlags.insert(.sampleTimeValid); stamp.mSampleTime = sampleTime }
    if let scalar { stamp.mFlags.insert(.rateScalarValid); stamp.mRateScalar = scalar }
    stamp.mHostTime = AudioConvertNanosToHostTime(hostUS * 1_000)
    samples.withUnsafeBytes { raw in
        let buffer = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count),
                                 mData: UnsafeMutableRawPointer(mutating: raw.baseAddress))
        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        ProbeRingCopyInput(ring, &input, &stamp)
    }
}

@Test func fullRingCannotOverwriteAnUnreadPacket() throws {
    let ring = try #require(ProbeRingCreate(1, 8, 64))
    defer { ProbeRingDestroy(ring) }
    for i in 0...64 {
        deliver([Float(i)], to: ring, hostUS: UInt64(i + 100))
    }
    #expect(ProbeRingOverruns(ring) == 1)
    #expect(ProbeRingCallbacks(ring) == 65)
    var packet = ProbePacket()
    for i in 0..<64 {
        try #require(ProbeRingPeek(ring, &packet))
        #expect(packet.samples?.pointee == Float(i))
        #expect(packet.hostTime == AudioConvertNanosToHostTime(UInt64(i + 100) * 1_000))
        ProbeRingPop(ring)
    }
    #expect(!ProbeRingPeek(ring, &packet))
    ProbeRingCopyInput(ring, nil, nil)
    #expect(ProbeRingInvalidPackets(ring) == 1)
}

@Test func ringWrapsWholePacketsAndNeverOverwritesTheOldestUnreadOne() throws {
    let ring = try #require(ProbeRingCreate(1, 4, 10))
    defer { ProbeRingDestroy(ring) }
    var packet = ProbePacket()
    deliver([1, 1, 1, 1], to: ring, hostUS: 100)
    deliver([2, 2, 2, 2], to: ring, hostUS: 200)
    // Two frames remain at the end, so the next packet needs the start, still held by packet 1.
    deliver([3, 3, 3, 3], to: ring, hostUS: 300)
    #expect(ProbeRingOverruns(ring) == 1)
    try #require(ProbeRingPeek(ring, &packet))
    #expect(Array(UnsafeBufferPointer(start: packet.samples, count: 4)) == [1, 1, 1, 1])
    ProbeRingPop(ring)
    deliver([4, 4, 4, 4], to: ring, hostUS: 400)
    #expect(ProbeRingOverruns(ring) == 1)
    for value: Float in [2, 4] {
        try #require(ProbeRingPeek(ring, &packet))
        #expect(packet.frames == 4)
        #expect(Array(UnsafeBufferPointer(start: packet.samples, count: 4)) == [value, value, value, value])
        ProbeRingPop(ring)
    }
    #expect(!ProbeRingPeek(ring, &packet))
}

// ProbeDeviceIO sizes a packet for at least 2048 frames; the HAL usually delivers 512 at 48 kHz.
@Test(arguments: [(48_000, 512), (96_000, 64)])
func captureRingHoldsEverySampleWhileTheReaderWaitsOutAPartDeadline(rate: Int, frames: Int) throws {
    let stream = try ProbeStream(channels: 1, rate: Double(rate), capacity: 2048)
    let stepUS = frames * 1_000_000 / rate
    let packets = (4 * rate + frames - 1) / frames + 1
    for i in 0..<packets {
        deliver((0..<frames).map { Float(i * frames + $0) }, to: stream.ring, hostUS: UInt64(1_000_000 + i * stepUS))
    }
    #expect(ProbeRingOverruns(stream.ring) == 0)
    var packet = ProbePacket()
    for i in 0..<packets {
        try #require(ProbeRingPeek(stream.ring, &packet))
        try #require(packet.frames == frames)
        try #require(Array(UnsafeBufferPointer(start: packet.samples, count: frames)) == (0..<frames).map { Float(i * frames + $0) })
        ProbeRingPop(stream.ring)
    }
    #expect(!ProbeRingPeek(stream.ring, &packet))
    // A reader later than the whole ring still sees an honest overrun.
    for i in 0..<(Int(ProbeStream.ringSeconds) * rate / frames + 1) {
        deliver(Array(repeating: 0, count: frames), to: stream.ring, hostUS: UInt64(100_000_000 + i * stepUS))
    }
    #expect(ProbeRingOverruns(stream.ring) == 1)
}

@Test func readAfterStopTakesEveryQueuedPacketAtOnce() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stream = try ProbeStream(channels: 1, rate: 48_000, capacity: 2048)
    let track = try ProbeTrack(url: directory.appending(path: "remote.wav"))
    var clock = try CaptureClock(startUS: 1_000_000)
    // The reader returns from a two-second wait after Stop; the final read is its only one.
    let packets = 2 * 48_000 / 512
    for i in 0..<packets {
        deliver(Array(repeating: 0.25, count: 512), to: stream.ring, hostUS: UInt64(1_000_000 + i * 10_667))
    }
    _ = try clock.stop(at: 1_000_000 + Int64(packets) * 10_667)
    _ = try stream.drain(into: track, clock: clock)
    #expect(track.inputPackets == Int64(packets))
    var packet = ProbePacket()
    #expect(!ProbeRingPeek(stream.ring, &packet))
}

@Test func separateDeviceInputsKeepMicWhenTapNeverDeliversAndWhenItDropsOut() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    for denied in [true, false] {
        let mic = try ProbeStream(channels: 1, rate: 48_000, capacity: 480)
        let app = try ProbeStream(channels: 1, rate: 44_100, capacity: 441)
        let micURL = directory.appending(path: "mic-\(denied).wav")
        let appURL = directory.appending(path: "remote-\(denied).wav")
        let micFile = try ProbeTrack(url: micURL)
        let appFile = try ProbeTrack(url: appURL)
        let clock = try CaptureClock(startUS: 1_000_000)
        // The tap starts 10 ms late, then loses another 10 ms. Both devices
        // deliver the last marker at the same absolute host time.
        for i in 0..<4 {
            let time = UInt64(1_000_000 + i * 10_000)
            deliver(Array(repeating: i == 3 ? 0.75 : 0.25, count: 480), to: mic.ring, hostUS: time)
            if !denied && (i == 1 || i == 3) {
                deliver(Array(repeating: i == 3 ? 0.75 : -0.5, count: 441), to: app.ring, hostUS: time)
            }
            _ = try mic.drain(into: micFile, clock: clock)
            _ = try app.drain(into: appFile, clock: clock)
        }
        try micFile.close(at: 40_000)
        try appFile.close(at: 40_000)
        #expect(micFile.inputPackets == 4)
        #expect(micFile.missing == 0)
        #expect(appFile.inputPackets == (denied ? 0 : 2))
        #expect(appFile.missing == (denied ? 960 : 480))
        let micBytes = try Data(contentsOf: micURL).dropFirst(44)
        let appBytes = try Data(contentsOf: appURL).dropFirst(44)
        #expect(micBytes.count == 1920 && appBytes.count == 1920)
        #expect(micBytes.contains { $0 != 0 })
        if denied {
            #expect(appBytes.allSatisfy { $0 == 0 })
        } else {
            #expect(appBytes.prefix(480).allSatisfy { $0 == 0 })
            #expect(appBytes.dropFirst(960).prefix(480).allSatisfy { $0 == 0 })
            #expect(micBytes.suffix(480) == appBytes.suffix(480))
        }
    }
}

@Test func tapSetupFailureStillClosesAFullMicrophoneRecording() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let mic = try ProbeStream(channels: 1, rate: 8_000, capacity: 4_000)
    let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1_000
    let origin = (now / 1_000_000 - 21) * 1_000_000
    let samples = Array(repeating: Float(0.25), count: 4_000)
    for i in 0..<40 {
        deliver(samples, to: mic.ring, hostUS: origin + UInt64(i) * 500_000)
    }
    let denied = OSAllocatedUnfairLock(initialState: TapObservation(
        stream: nil, counters: ["remoteStartError": -123, "remoteSetupFailed": 1]))
    let journal = try ProbeJournal(directory: directory)
    let result = try await CaptureProbe.writeTracks(microphone: mic, micStartError: nil,
        systemAudio: denied, origin: Int64(origin), directory: directory, journal: journal,
        scenario: .denial, command: { nil }, started: {})
    #expect(result["activeUS"] == 20_000_000)
    #expect(result["micFrames"] == 480_000 && result["remoteFrames"] == 480_000)
    let file = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
    let last = try #require(file.split(separator: "\n").last)
    let window = try #require(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
    #expect(window["micPackets"] as? Int == 40)
    #expect(window["micNonzero"] as? Int == 480_000)
    #expect(window["micGapFrames"] as? Int == 0)
    #expect(window["remoteGapFrames"] as? Int == 480_000)
    let micPCM = try Data(contentsOf: directory.appending(path: "mic.wav")).dropFirst(44)
    let remotePCM = try Data(contentsOf: directory.appending(path: "remote.wav")).dropFirst(44)
    #expect(micPCM.count == 960_000 && remotePCM.count == 960_000)
    #expect(micPCM.withUnsafeBytes { $0.bindMemory(to: Int16.self).allSatisfy { $0 == 8192 } })
    #expect(remotePCM.allSatisfy { $0 == 0 })
}

@Test func systemTapExcludesOwnProcessAndFollowsAnyOutput() throws {
    let description = try ProbeSystemTap.makeDescription(excluding: 123)
    #expect(description.isExclusive && description.isMono && description.isMixdown)
    #expect(description.processes == [123])
    #expect(description.deviceUID == nil)
    #if DEBUG
    // The Dev microphone agent is excluded beside the recorder itself, on every device.
    #expect(description.bundleIDs == [Bundle.main.bundleIdentifier, ProbeSystemTap.agentMicBundleID].compactMap { $0 })
    #endif
    #expect(description.isPrivate)
    #expect(throws: ProbeFailure.self) {
        try ProbeSystemTap.makeDescription(excluding: AudioObjectID(kAudioObjectUnknown))
    }
}

@Test func permissionIsReadAtStartAndAgainForEveryWindow() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let readings = OSAllocatedUnfairLock(initialState: [Int?]([0, 1, 7, nil]))
    let journal = try ProbeJournal(directory: directory) {
        ProbeAudioPermission(raw: readings.withLock { $0.removeFirst() })
    }
    try journal.writeStart()
    for time: Int64 in [0, 1_000_000, 2_000_000] {
        journal.writeWindow(["wallUS": time], origin: 0)
    }
    try journal.write("closed", [:])
    let lines = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
    let rows = try lines.split(separator: "\n").map {
        try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    #expect(rows.compactMap { $0["event"] as? String } == ["start", "window", "window", "window", "closed"])
    #expect(rows.compactMap { $0["audioCaptureRaw"] as? Int } == [0, 1, 7])
    #expect(rows.compactMap { $0["audioCaptureReaderAvailable"] as? Int } == [1, 1, 1, 0])
    #expect(rows.compactMap { $0["audioCaptureDenied"] as? Int } == [0, 1, 0, 0])
    #expect(ProbeAudioPermission(raw: 2).denied == false)
    #expect(rows.filter { $0["audioCaptureReadEndUS"] != nil }.count == 3)
    #expect(rows.first?["audioCaptureReadHostStartUS"] != nil && rows.first?["audioCaptureReadEndUS"] == nil)
}

@Test func deviceLatencyMovesTheFirstSampleOnTheSharedHostClock() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 1_000_000)
    let stream = try ProbeStream(channels: 1, rate: 48_000, capacity: 480, latencyFrames: 240)
    deliver(Array(repeating: 0.5, count: 480), to: stream.ring, hostUS: 1_015_000)
    _ = try stream.drain(into: writer, clock: clock)
    try writer.close(at: 20_000)
    #expect(writer.missing == 240)
    #expect(writer.nonzero == 240)
}

/// A constant synthetic input makes even one inserted zero visible in the WAV.
@Test(arguments: [0.0, 50.0, -50.0])
func continuousDeviceClockProducesNoInteriorZeros(ppm: Double) throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let stream = try ProbeStream(channels: 1, rate: 48_000, capacity: 256)
    let track = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 1_000_000)
    let period = 256.0 / 48_000 * 1e6 * (1 + ppm / 1e6)
    for i in 0..<700 {
        let start = UInt64(1_000_001 + Double(i) * period)
        deliver(Array(repeating: 0.25, count: 256), to: stream.ring, hostUS: start)
        _ = try stream.drain(into: track, clock: clock)
    }
    try track.close(at: nil)
    let samples = try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(samples.first == 0) // The actual input begins one microsecond after Start.
    #expect(samples.dropFirst().allSatisfy { $0 == 8192 })
    #expect(track.missing == 1)
    #expect(abs(Double(samples.count) - 700 * period * 0.024) <= 2)
}

@Test func skippedNativeFramesStayMissingDespiteClockDriftAndJitter() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let stream = try ProbeStream(channels: 1, rate: 48_000, capacity: 480)
    let track = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 1_000_000)
    for (stamp, sample) in [(0, 0), (10_040, 480), (20_000, 960), (40_000, 1920)] {
        deliver(Array(repeating: 0.25, count: 480), to: stream.ring, hostUS: UInt64(1_000_000 + stamp),
                sampleTime: Double(sample), scalar: 1)
        _ = try stream.drain(into: track, clock: clock)
    }
    try track.close(at: 50_000)
    let samples = try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(samples.count == 1200 && track.missing == 240)
    #expect(samples.enumerated().allSatisfy { i, value in value == ((720..<960).contains(i) ? 0 : 8192) })
}

@Test func builtInInputAndSpeakerAreSelectedIrrespectiveOfDefaultRouteFlaps() throws {
    // IDs 8 and 9 are the built-in mic and speaker, 12 is a Bluetooth headset.
    for currentDefault: AudioObjectID in [12, 8, 12, 8, 12] {
        let devices: [AudioObjectID] = [currentDefault, 12, 9, 8]
        #expect(try ProbeDeviceIO.selectBuiltIn(devices) { $0 == 8 } == 8)
        #expect(try ProbeDeviceIO.selectBuiltIn(devices) { $0 == 9 } == 9)
    }
    #expect(throws: ProbeFailure.self) { try ProbeDeviceIO.selectBuiltIn([12]) { _ in false } }
}

@Test func outputPresentationDelayAlignsAnAcousticPulseAndHonorsSubsequentPauseAndStop() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let remote = try ProbeTrack(url: dir.appending(path: "remote.wav"))
    let mic = try ProbeTrack(url: dir.appending(path: "mic.wav"))
    let tap = try ProbeStream(channels: 1, rate: 48_000, capacity: 480, outputLatencyUS: 150_000)
    let input = try ProbeStream(channels: 1, rate: 48_000, capacity: 480)
    var clock = try CaptureClock(startUS: 1_000_000)
    let pulse = Array(repeating: Float(0.25), count: 480)
    deliver(pulse, to: tap.ring, hostUS: 1_010_000)
    _ = try tap.drain(into: remote, clock: clock)
    try remote.present(through: 1_030_000, clock: clock, access: nil)
    #expect(remote.frames == 0)
    try clock.pause(at: 1_161_000)
    try clock.resume(at: 1_163_000)
    let stop = try clock.stop(at: 1_168_000)
    deliver(pulse, to: input.ring, hostUS: 1_160_000)
    _ = try input.drain(into: mic, clock: clock)
    try remote.present(through: 1_168_000, clock: clock, access: nil)
    try remote.close(at: stop)
    try mic.close(at: stop)
    #expect(remote.nonzero == 144 && remote.missing == 3840)
    #expect(try Data(contentsOf: dir.appending(path: "mic.wav")) == Data(contentsOf: dir.appending(path: "remote.wav")))
    #expect(remote.outputDelays == [["startFrame": 3840, "latencyUS": 150000]])
}

@Test func actualClockRateKeepsFinalMarkerAtItsAbsoluteHostTime() throws {
    // Integral 10 ms nominal buffers isolate drift from microsecond rounding.
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let stream = try ProbeStream(channels: 1, rate: 48_000, capacity: 480)
    let track = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 1_000_000)
    let steady = Array(repeating: Float(0.25), count: 480)
    let marker = Array(repeating: Float(0.5), count: 480)
    for i in 0...1000 {
        let us = UInt64(1_000_000 + Double(i) * 10_000.5)
        deliver(i < 1000 ? steady : marker, to: stream.ring, hostUS: us,
                sampleTime: Double(i * 480), scalar: 1.00005)
        _ = try stream.drain(into: track, clock: clock)
    }
    try track.close(at: nil)
    let pcm = try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(track.missing == 0 && pcm.allSatisfy { $0 != 0 })
    #expect(pcm.firstIndex(of: 16384) == 240012)
}

#if DEBUG
@Test(arguments: [false, true])
func replacementDrainsRetiredPacketsAndPlacesBothMarkersOnTheMicrophoneGrid(playing: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: directory), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let writer = RebuildJournal(directory: recorder.directory)
    var clock = try CaptureClock(startUS: 1_000_000)
    let tap = ProbeSystemTap()
    let old = try ProbeStream(channels: 1, rate: 24_000, capacity: 240, outputLatencyUS: 160_000)
    let new = try ProbeStream(channels: 1, rate: 24_000, capacity: 240, outputLatencyUS: 360_000)
    let mac = MacRecordingSource(tap: tap, readRoute: { nil }, readPlaying: { playing }, readAccess: { 0 })
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: mac, clock: clock, journal: writer)
    tap.observation.withLock { $0.stream = old }
    // Pulses at active positions 600 ms and 2 s. The input host times reflect
    // independent output latencies and are deliberately 200 ms apart in phase.
    for i in -16..<100 {
        deliver(Array(repeating: i == 44 ? 0.75 : 0.25, count: 240), to: old.ring, hostUS: UInt64(1_000_000 + i * 10_000))
        _ = try await track.step(clock: clock, now: max(clock.origin, clock.origin + Int64(i + 1) * 10_000),
                                 forceTrial: i == 99)
        if i % 40 == 0 { _ = try await recorder.waitForCheckpoint(.remote) }
    }
    // A final old-layout packet landed between the last poll and HAL teardown.
    deliver(Array(repeating: -0.5, count: 240), to: old.ring, hostUS: 2_000_000)
    tap.observation.withLock { $0.retired = [old]; $0.stream = new }
    for i in 110..<220 {
        deliver(Array(repeating: i == 164 ? 0.75 : 0.25, count: 240), to: new.ring,
                hostUS: UInt64(1_000_000 + i * 10_000))
        _ = try await track.step(clock: clock, now: clock.origin + Int64(i + 1) * 10_000)
        if i % 40 == 0 { _ = try await recorder.waitForCheckpoint(.remote) }
    }
    try clock.stop(at: 3_300_000)
    let reading = try await track.step(clock: clock, now: 3_600_000, final: true)
    #expect(reading.segments.map(\.outputLatencyUS) == [160_000, 360_000])
    #expect(reading.segments.map(\.startFrame) == [0, 35_040])
    // Independently generated microphone on the same host timeline.
    for i in 0..<230 {
        let value: Int16 = i == 60 || i == 200 ? 24_575 : 8192
        _ = try await recorder.accept(Array(repeating: value, count: 240), channel: .mic, startUS: Int64(i * 10_000))
        if i % 40 == 0 { _ = try await recorder.waitForCheckpoint(.mic) }
    }
    await writer.finish()
    let saved = try await recorder.waitForClose(endUS: 2_300_000)
    #expect(saved.outcome == .saved)
    let gaps = try #require(saved.tracks.first { $0.channel == .remote }).audioGaps
    #expect(gaps == [.init(span: Span(1_170_000, 1_460_000)!, kind: .macNoData)])
    let range = Span(0, 2_300_000)!
    let remote = try await store.samples(saved.id, channel: .remote, range: range)
    let mic = try await store.samples(saved.id, channel: .mic, range: range)
    #expect(remote[27_840..<28_080].allSatisfy { $0 == -16_384 })
    #expect(mic.allSatisfy { $0 != 0 })
    for start in [14_400, 48_000] {
        #expect(mic[start..<start+240].allSatisfy { $0 == 24_575 })
        #expect(remote[start..<start+240] == mic[start..<start+240])
    }
    let journal = try String(contentsOf: recorder.directory.appending(path: "mac-rebuilds.jsonl"), encoding: .utf8)
    let event = try #require(JSONSerialization.jsonObject(with: Data(journal.utf8)) as? [String: Any])
    #expect(Set(event.keys) == ["positionUS", "reason"])
    #expect(event["reason"] as? String == "forcedTrial" && event["positionUS"] as? Int == 1_000_000)
    try await store.close()
}

@Test func retiredRingOverrunKeepsBufferedAudioAndRecordsMarkerOnNewStream() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let clock = try CaptureClock(startUS: 1_000_000)
    let old = try ProbeStream(channels: 1, rate: 24_000, capacity: 24)
    let new = try ProbeStream(channels: 1, rate: 24_000, capacity: 24)
    let tap = ProbeSystemTap()
    let mac = MacRecordingSource(tap: tap, readRoute: { nil }, readPlaying: { true }, readAccess: { 0 })
    let track = try RecordingTrack(channel: .remote, recorder: recorder, source: mac, clock: clock)
    // The ring keeps a record per 64 frames of its 8 s storage; the next packet overruns it.
    let n = 8 * 24_000 / 64
    for i in 0...n { deliver(Array(repeating: 0.25, count: 24), to: old.ring, hostUS: UInt64(1_000_000 + i * 1_000)) }
    #expect(ProbeRingOverruns(old.ring) == 1)
    tap.observation.withLock { $0.retired = [old]; $0.stream = new }
    let ms = Int64(n) * 1_000
    deliver(Array(repeating: 0.5, count: 24), to: new.ring, hostUS: UInt64(1_001_000 + ms))
    // Each read takes a bounded batch of 64 packets.
    for _ in 0...(n / 64) { _ = try await track.step(clock: clock, now: 1_002_000 + ms) }
    let saved = try await recorder.waitForClose(endUS: ms + 2_000)
    #expect(saved.tracks[1].audioGaps == [AudioGap(span: Span(ms, ms + 1_000)!, kind: .loss, reason: .overflow)])
    let samples = try await store.samples(saved.id, channel: .remote, range: Span(ms - 1_000, ms + 2_000)!)
    #expect(samples == Array(repeating: 8192, count: 24) + Array(repeating: 0, count: 24) + Array(repeating: 16384, count: 24))
}

@Test func unavailableRoutePollDoesNotRebuildAndRealChangesNameTheirCause() {
    let routes = OSAllocatedUnfairLock(initialState: [ProbeSystemTap.Route?]([
        .init(output: 3, input: 1, outputRate: 48_000), nil, .init(output: 3, input: nil, outputRate: nil),
        .init(output: 3, input: 2, outputRate: 48_000), .init(output: 3, input: 2, outputRate: 24_000),
        .init(output: 4, input: 2, outputRate: 24_000)
    ]))
    let mac = MacRecordingSource(readRoute: { routes.withLock { $0.removeFirst() } }, readAccess: { 0 })
    #expect(mac.routeChange() == nil)
    #expect(mac.routeChange() == nil)
    #expect(mac.routeChange() == .defaultInput)
    #expect(mac.routeChange() == .sampleRate)
    #expect(mac.routeChange() == .defaultOutput)
}
#endif

@Test func whisprControlsUseSeparateExplicitOutputsOnTheRecordingClock() {
    let controls = ProbeSelfTone.controls(speaker: 17, output: 31)
    #expect(controls.map(\.second) == [15, 30])
    #expect(controls.map(\.frequency) == [1450, 2600])
    #expect(controls.map(\.device) == [17, 31])
    #expect(ProbeSelfTone.controls(speaker: nil, output: 31).first?.device == nil)
}

@Test func routeToneUsesTheSameAcousticLevelAsTheMicrophoneControl() {
    #expect(ProbeSelfTone.Tone.routeTone.amplitude == 0.06)
    #expect(ProbeSelfTone.Tone.micTone.amplitude == 0.06)
    #expect(ProbeSelfTone.Tone.selfTone.amplitude == 0.008)
}

#if DEBUG
@Test func failedTrialControlsStillExportBothTracksAndPlaybackEvidence() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try TestCatalog.directory(at: root)
    let store = try await MeetingStore.open(in: directory, deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let samples = [Int16](repeating: 17, count: 2400)
    for channel in [Channel.mic, .remote] { _ = try await recorder.accept(samples, channel: channel, startUS: 0) }
    let saved = try await recorder.waitForClose(endUS: 100_000)
    let controls: [String: Int64] = ["micToneDueUS": 15_000_000, "micToneError": 1]
    await #expect(throws: RecordingTrial.Failure.invalidResult) {
        try await RecordingTrial.exportAudio(saved, from: store, probes: directory.probes, label: "short",
                                            segments: [], controls: controls)
    }
    let folder = directory.probes.appending(path: "measurement-short")
    for name in ["mic.wav", "remote.wav"] {
        let wav = try Data(contentsOf: folder.appending(path: name))
        #expect(wav.dropFirst(44) == samples.withUnsafeBytes { Data($0) })
    }
    let data = try Data(contentsOf: folder.appending(path: "timing.json"))
    let timing = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(timing["controls"] as? [String: Int64] == controls)
    #expect(timing["markerTimebase"] as? String == "recordingPresentation")
    try await store.close()
}
#endif

@Test func invalidPacketStillStopsCaptureWhileAnOverrunDoesNotThrow() throws {
    let stream = try ProbeStream(channels: 1, rate: 24_000, capacity: 24)
    let tap = ProbeSystemTap()
    tap.observation.withLock { $0.stream = stream }
    let mac = MacRecordingSource(tap: tap, readRoute: { nil }, readPlaying: { true }, readAccess: { 0 })
    deliver(Array(repeating: 0.5, count: 25), to: stream.ring, hostUS: 1_000_000)
    let clock = try CaptureClock(startUS: 1_000_000)
    #expect {
        try mac.read(CapturePCM { _,_,_ in }, clock: clock, access: nil, now: 1_010_000)
    } throws: { error in
        if case RecordingFailure.invalidPacket = error { return true }
        return false
    }
}

@Test func sleepTimelineLeavesLaterPacketsInRingAndSplitsQueuedPresentation() throws {
    let origin: Int64 = 1_000_000
    var clock = try CaptureClock(startUS: origin)
    let stream = try ProbeStream(channels: 1, rate: 24_000, capacity: 240, outputLatencyUS: 15_000)
    var blocks: [(Int64, [Int16])] = []
    let pcm = CapturePCM { frame, samples, _ in blocks.append((frame, samples)) }
    deliver(Array(repeating: 0.25, count: 240), to: stream.ring, hostUS: UInt64(origin))
    deliver(Array(repeating: 0.5, count: 240), to: stream.ring, hostUS: UInt64(origin + 30_000))
    #expect(stream.latestPresentationEndUS == origin + 55_000)
    _ = try stream.drain(into: pcm, clock: clock, through: origin + 10_000)
    #expect(pcm.inputPackets == 1)

    // The first packet presents from 15 to 25 ms, across the wake stamp at 20 ms.
    clock.insertSleep(at: origin + 20_000, durationUS: 600_000_000)
    try pcm.present(through: origin + 21_000, clock: clock, access: nil)
    #expect(blocks.map(\.0) == [360])
    #expect(blocks.first?.1 == Array(repeating: 8192, count: 120))
    _ = try stream.drain(into: pcm, clock: clock, through: origin + 60_000)
    try pcm.present(through: origin + 60_000, clock: clock, access: nil)
    #expect(blocks.map(\.0) == [360, 14_400_480, 14_401_080])
    try #require(blocks.count == 3)
    #expect(blocks[1].1 == Array(repeating: 8192, count: 120))
    #expect(blocks[2].1 == Array(repeating: 16384, count: 240))
}

@Test func sleepTimelineInvalidDurationDoesNotBlockTheNextPacket() throws {
    let stream = try ProbeStream(channels: 1, rate: 24_000, capacity: 240)
    let clock = try CaptureClock(startUS: 1_000_000)
    var samples: [Int16] = []
    let pcm = CapturePCM { _, block, _ in samples += block }
    deliver([0.25], to: stream.ring, hostUS: 1_010_000, scalar: 1e12)
    deliver([0.5], to: stream.ring, hostUS: 1_020_000)
    #expect(throws: ProbeFailure.self) { try stream.drain(into: pcm, clock: clock) }
    _ = try stream.drain(into: pcm, clock: clock)
    #expect(samples == [16384])
}
