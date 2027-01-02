@preconcurrency import AVFoundation
import Foundation
import os
import GRDB
import Testing
import SinceCore
@testable import SinceMeetings

private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var dir: EngineDirectory { get throws { try TestCatalog.directory(at: root) } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func migrationCopiesPreviouslyCommittedDataAndSetsDurableSQLiteModes() async throws {
    let f = Fixture()
    defer { f.remove() }
    try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
    let original = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
    try await original.write { try $0.execute(sql: "CREATE TABLE sentinel(n); INSERT INTO sentinel VALUES (46)") }
    try original.close()
    let store = try await MeetingStore.open(in: f.dir)
    let modes = try await store.disk.db.read { db in
        try ["journal_mode", "synchronous", "fullfsync", "user_version"].map {
            try String.fetchOne(db, sql: "PRAGMA " + $0)
        }
    }
    #expect(modes == ["wal", "2", "1", "26"])
    let backups = try FileManager.default.contentsOfDirectory(at: f.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    #expect(backups.count == 26)
    let v1 = try #require(backups.filter { $0.lastPathComponent.hasPrefix("before-2-") }.only)
    let prior = try DatabaseQueue(path: v1.path)
    #expect(try await prior.read { try Int.fetchOne($0, sql: "SELECT n FROM sentinel") } == 46)
    #expect(try await prior.read { try $0.tableExists("meetings") && !$0.tableExists("runs") })
    let file = try #require(backups.filter { $0.lastPathComponent.hasPrefix("before-1-") }.only)
    let copy = try DatabaseQueue(path: file.path)
    #expect(try await copy.read { try Int.fetchOne($0, sql: "SELECT n FROM sentinel") } == 46)
    #expect(try await copy.read { try Int.fetchOne($0, sql: "PRAGMA user_version") } == 0)
    #expect(try await copy.read { try !$0.tableExists("meetings") })
    await #expect(throws: MeetingAudioError.busy) { try await MeetingStore.open(in: f.dir) }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private actor Output {
    var values: [Int16] = []
    func append(_ samples: [Int16]) { values += samples }
}

@Test func readsAndRendersExactMarkersThroughPartBoundariesAndSourceLoss() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    for (i, s) in [[11, 12, 13], [21, 22, 23], [31, 32, 33]].enumerated() {
        let start: Int64 = [0, 125, 375][i]
        _ = try await writer.accept(s.map(Int16.init), channel: .remote, startUS: start)
        _ = try await writer.waitForCheckpoint(.remote)
    }
    let result = try await writer.waitForClose(endUS: 500)
    #expect(result.outcome == .partial)
    let remote = try #require(result.tracks.first { $0.channel == .remote })
    #expect(remote.parts.count == 3)
    #expect(remote.gaps == [Span(250, 375)!])
    let span = Span(41, 459)!
    let expected: [Int16] = [12, 13, 21, 22, 23, 0, 0, 0, 31, 32, 33]
    #expect(try await store.samples(writer.id, channel: .remote, range: span) == expected)
    let output = Output()
    try await store.render(writer.id, channel: .remote, range: span) { await output.append($0) }
    #expect(await output.values == expected)

    // Write the player's actual Float32 buffers through the offline audio-file sink.
    let url = f.root.appending(path: "render.caf")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
    do {
        let sink = try AVAudioFile(forWriting: url, settings: format.settings)
        try await store.playbackSamples(writer.id, channel: .remote, range: span) { samples in
            try sink.write(from: RangePlayer.buffer(samples, format: format))
        }
    }
    let rendered = try AVAudioFile(forReading: url)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: rendered.processingFormat, frameCapacity: 512))
    try rendered.read(into: buffer)
    let pointer = try #require(buffer.floatChannelData?[0])
    let actual = (0..<Int(buffer.frameLength)).map { Int16((pointer[$0] * 32768).rounded()) }
    #expect(actual == expected)
    #expect(try await store.samples(writer.id, channel: .remote, range: Span(42, 83)!) == [])
    await #expect(throws: MeetingAudioError.invalidRange) {
        try await store.samples(writer.id, channel: .remote, range: Span(0, 501)!)
    }
}

@Test func newMeetingPreservesPreviousRowsAndFilesAndImportsBothWAVs() async throws {
    let f = Fixture()
    defer { f.remove() }
    let firstID: UUID
    let secondID: UUID
    let original: Data
    let firstHash: String
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let first = try await store.createRecording()
        for ch in [Channel.mic, .remote] {
            _ = try await first.accept([100, -200, 300], channel: ch, startUS: 0)
        }
        let saved = try await first.waitForClose(endUS: 125)
        #expect(saved.outcome == .saved)
        #expect(saved.positions.allSatisfy { $0.closed && $0.confirmedUS == 125 && $0.stop == nil })
        #expect(try await first.waitForClose(endUS: 125).outcome == .saved)
        await #expect(throws: MeetingAudioError.closed) { try await first.accept([4], channel: .mic, startUS: 125) }
        firstID = first.id
        let part = try #require(saved.tracks.first?.parts.only)
        firstHash = part.sha256
        original = try Data(contentsOf: part.file)
        let second = try await store.createRecording()
        secondID = second.id
        #expect(try await store.unfinishedRecordings() == [secondID])
        await #expect(throws: MeetingAudioError.busy) { try await store.close() }
        for ch in [Channel.mic, .remote] {
            #expect(try await store.importWAV(part.file, into: second, channel: ch) == 125)
        }
        #expect(try await second.waitForClose(endUS: 125).outcome == .saved)
        #expect(try await store.unfinishedRecordings().isEmpty)
        try await store.close()
        await #expect(throws: MeetingAudioError.closed) { try await store.createRecording() }
    }
    let reopened = try await MeetingStore.open(in: f.dir)
    let previous = try await reopened.recording(firstID)
    let part = try #require(previous.tracks.first?.parts.only)
    #expect(part.sha256 == firstHash && part.startUS == 0 && part.number == 0 && part.sampleCount == 3)
    #expect(try Data(contentsOf: part.file) == original)
    #expect(firstID != secondID)
    #expect(try await reopened.samples(secondID, channel: .mic, range: Span(0,125)!) == [100,-200,300])
}

@Test func overflowDropsOnlyExcessAndKeepsTheFollowingMarker() async throws {
    let f = Fixture()
    defer { f.remove() }
    let gate = DispatchSemaphore(value: 0)
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock(),
                                            databaseClock: SuspendingClock()) { ch, point in
            if ch == .mic && point == .beforeSeal {
                gate.wait()
                gate.signal()
            }
        }
        let rec = try await store.createRecording()
        id = rec.id
        let block = [Int16](repeating: 46, count: 24_000)
        defer { gate.signal() }
        // One block is in flight; the backlog holds the following 30 s.
        for i in 0..<31 { #expect(try await rec.accept(block, channel: .mic, startUS: Int64(i) * 1_000_000) == .accepted) }
        #expect(try await rec.accept(block, channel: .mic, startUS: 31_000_000) == .dropped(.overflow))
        gate.signal()
        try await waitForTestEvent("admitted blocks and overflow gap to reach disk") {
            try await rec.waitForCheckpoint(.mic) == 32_000_000
        }
        _ = try await rec.recordGap(Span(0, 32_000_000)!, channel: .remote, kind: .loss, reason: .noPackets)
        #expect(try await rec.accept([19,20,21], channel: .mic, startUS: 32_000_000) == .accepted)
        let result = try await rec.waitForClose(endUS: 32_000_125)
        #expect(result.outcome == .partial && result.positions.allSatisfy(\.closed))
        try await store.close()
    }
    let reopened = try await MeetingStore.open(in: f.dir)
    let result = try await reopened.recording(id)
    #expect(result.tracks.first?.gaps == [Span(31_000_000, 32_000_000)!])
    #expect(result.positions.first?.stop == nil)
    #expect(result.tracks.first?.audioGaps.first?.reason == .overflow)
    #expect(try await reopened.samples(id, channel: .mic, range: Span(30_000_000, 31_000_000)!)
            == [Int16](repeating: 46, count: 24_000))
    #expect(try await reopened.samples(id, channel: .mic, range: Span(32_000_000, 32_000_125)!) == [19,20,21])
    #expect(try await reopened.unfinishedRecordings() == [id])
}

@Test func checkpointKeepsItsDeadlineAcrossTwoPartWrites() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal(); release.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { channel, point in
        if channel == .mic && point == .beforeSeal { release.wait() }
    }
    let writer = try await store.createRecording()
    let samples = [Int16](repeating: 7, count: 12_000)
    for start: Int64 in [0, 500_000] {
        try #require(try await writer.accept(samples, channel: .mic, startUS: start) == .accepted)
    }
    let checkpoint = Task { await writer.checkpoint(.mic) }
    try await clock.waitForArm(.part(.mic))
    try await clock.waitForArm(.checkpoint(.mic))
    clock.advance(by: .seconds(2))
    release.signal()
    try await clock.waitForArm(.part(.mic), count: 2)
    clock.advance(by: .seconds(2))
    let confirmed = try await withTestWatchdog("checkpoint to return while the second part is held") {
        await checkpoint.value
    }
    #expect(confirmed == 500_000)
    release.signal()
    _ = try await writer.waitForClose(endUS: 1_000_000)
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(500_000, 1_000_000)!) == samples)
}

/// Holds the first part write on the chosen tracks until the test releases it.
private final class HeldParts: Sendable {
    let held: Set<Channel>
    let entered = AsyncStream<Channel>.makeStream()
    private let gates: [Channel: DispatchSemaphore] = [.mic: DispatchSemaphore(value: 0), .remote: DispatchSemaphore(value: 0)]

    init(_ held: Set<Channel>) { self.held = held }

    func probe(_ channel: Channel, _ point: WritePoint) {
        guard held.contains(channel), point == .beforeSeal else { return }
        entered.continuation.yield(channel)
        gates[channel]!.wait()
        gates[channel]!.signal()
    }

    func waitUntilHeld(_ clock: TestRecordingClock) async throws {
        try await withTestWatchdog("held part writes to enter beforeSeal") {
            var waiting = self.held
            for await channel in self.entered.stream {
                waiting.remove(channel)
                if waiting.isEmpty { break }
            }
        }
        for channel in held { try await clock.waitForArm(.part(channel)) }
    }

    func release() { for gate in gates.values { gate.signal() } }
}

private func pcm(_ frame: Int64, _ count: Int, _ channel: Channel) -> [Int16] {
    (0..<Int64(count)).map { Int16(truncatingIfNeeded: (frame + $0) * (channel == .mic ? 7 : 13)) }
}

@Test(arguments: [2, 5, 10], [[Channel.mic], [.remote], [.mic, .remote]])
func diskStallUpToTenSecondsKeepsEverySample(seconds: Int, stalled: [Channel]) async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let parts = HeldParts(Set(stalled))
    defer { parts.release() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock(),
                                            probe: parts.probe)
    let writer = try await store.createRecording()
    let packet = 2_400
    for ch in [Channel.mic, .remote] { try await writer.requireAccepted(pcm(0, 12_000, ch), channel: ch, startUS: 0) }
    try await parts.waitUntilHeld(clock)
    var frame: Int64 = 12_000
    for _ in 0..<(seconds * 10) {
        for ch in [Channel.mic, .remote] {
            try await writer.requireAccepted(pcm(frame, packet, ch), channel: ch, startUS: PCMClock.time(frame))
        }
        frame += Int64(packet)
        clock.advance(by: .milliseconds(100))
    }
    parts.release()
    let endUS = PCMClock.time(frame)
    for ch in [Channel.mic, .remote] {
        try await waitForTestEvent("\(ch) backlog to reach disk") { try await writer.waitForCheckpoint(ch) == endUS }
    }
    let saved = try await writer.waitForClose(endUS: endUS)
    #expect(saved.outcome == .saved)
    for ch in [Channel.mic, .remote] {
        let track = try #require(saved.tracks.first { $0.channel == ch })
        #expect(track.audioGaps.isEmpty)
        #expect(track.parts.allSatisfy { $0.sampleCount <= 12_000 + packet })
        #expect(zip(track.parts, track.parts.dropFirst()).allSatisfy {
            $0.number + 1 == $1.number && $0.startUS + PCMClock.time(Int64($0.sampleCount)) == $1.startUS
        })
        #expect(try await store.samples(writer.id, channel: ch, range: Span(0, endUS)!) == pcm(0, Int(frame), ch))
    }
}

@Test func diskStallLongerThanTheBacklogLeavesOneLossAndRecordingContinues() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let parts = HeldParts([.mic])
    defer { parts.release() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock(),
                                            probe: parts.probe)
    let writer = try await store.createRecording()
    let packet = 12_000
    try await writer.requireAccepted(pcm(0, packet, .mic), channel: .mic, startUS: 0)
    try await parts.waitUntilHeld(clock)
    var frame = Int64(packet)
    let full = Int64(packet + MeetingRecorder.backlog)
    while frame < full + 2 * Int64(PCMClock.rate) {
        if frame == full {
            // Wait for the 4 s part deadline task to mark the stalled write expired before overflowing.
            #expect(try await writer.waitForCheckpoint(.mic) == 0)
        }
        let admission = try await writer.accept(pcm(frame, packet, .mic), channel: .mic, startUS: PCMClock.time(frame))
        #expect(admission == (frame < full ? .accepted : .dropped(.diskDelay)))
        frame += Int64(packet)
        clock.advance(by: .milliseconds(500))
    }
    parts.release()
    try await waitForTestEvent("backlog and its loss to reach disk") {
        try await writer.waitForCheckpoint(.mic) == PCMClock.time(frame)
    }
    let tail = frame
    for _ in 0..<2 {
        try await writer.requireAccepted(pcm(frame, packet, .mic), channel: .mic, startUS: PCMClock.time(frame))
        frame += Int64(packet)
    }
    let endUS = PCMClock.time(frame)
    let saved = try await writer.waitForClose(endUS: endUS)
    let loss = Span(PCMClock.time(full), PCMClock.time(tail))!
    #expect(saved.tracks[0].audioGaps == [AudioGap(span: loss, kind: .loss, reason: .diskDelay)])
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(0, loss.startUS)!) == pcm(0, Int(full), .mic))
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(loss.endUS, endUS)!)
            == pcm(tail, Int(frame - tail), .mic))
}

@Test func stopDuringAnExpiredStallReturnsWithoutWaitingForTheDisk() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let parts = HeldParts([.mic])
    defer { parts.release() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock(),
                                            probe: parts.probe)
    let writer = try await store.createRecording()
    try await writer.requireAccepted(pcm(0, 12_000, .mic), channel: .mic, startUS: 0)
    try await parts.waitUntilHeld(clock)
    var frame: Int64 = 12_000
    for _ in 0..<20 {
        try await writer.requireAccepted(pcm(frame, 12_000, .mic), channel: .mic, startUS: PCMClock.time(frame))
        frame += 12_000
        clock.advance(by: .milliseconds(500))
    }
    let endUS = PCMClock.time(frame)
    _ = try await writer.recordGap(Span(0, endUS)!, channel: .remote, kind: .loss, reason: .noPackets)
    // The held write expired at 4 s. Stop keeps the current rule and does not wait for it.
    let saved = try await writer.waitForClose(endUS: endUS)
    #expect(saved.outcome == .partial)
    #expect(saved.tracks[0].audioGaps == [AudioGap(span: Span(0, endUS)!, kind: .loss, reason: .diskDelay)])
}

@Test func stopDrainsTheBacklogUnderOneDeadline() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let gate = DispatchSemaphore(value: 0)
    let entered = AsyncStream<Void>.makeStream()
    defer { for _ in 0..<8 { gate.signal() } }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal {
            entered.continuation.yield(())
            gate.wait()
        }
    }
    let writer = try await store.createRecording()
    for frame in stride(from: Int64(0), to: 60_000, by: 12_000) {
        try await writer.requireAccepted(pcm(frame, 12_000, .mic), channel: .mic, startUS: PCMClock.time(frame))
    }
    let endUS = PCMClock.time(60_000)
    _ = try await writer.recordGap(Span(0, endUS)!, channel: .remote, kind: .loss, reason: .noPackets)
    try await withTestWatchdog("first part to enter beforeSeal") { for await _ in entered.stream { break } }
    try await clock.waitForArm(.part(.mic))
    let close = Task { try await writer.close(endUS: endUS) }
    try await clock.waitForArm(.part(.mic), count: 2)
    clock.advance(by: .seconds(3))
    gate.signal()
    try await withTestWatchdog("second part to enter beforeSeal") { for await _ in entered.stream { break } }
    // The second write started after Stop. It does not get a fresh four seconds.
    clock.advance(by: .seconds(1))
    let saved = try await withTestWatchdog("Stop to give up on the backlog four seconds after it began") {
        try await close.value
    }
    #expect(saved.outcome == .partial)
    #expect(saved.tracks[0].audioGaps == [AudioGap(span: Span(500_000, endUS)!, kind: .loss, reason: .diskDelay)])
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(0, 500_000)!) == pcm(0, 12_000, .mic))
}

@Test func partFinishingAfterTheStopDeadlineStartsNoFurtherWrite() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let gate = DispatchSemaphore(value: 0)
    let seals = OSAllocatedUnfairLock(initialState: 0)
    defer { for _ in 0..<8 { gate.signal() } }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal {
            seals.withLock { $0 += 1 }
            gate.wait()
        }
    }
    let writer = try await store.createRecording()
    for frame in stride(from: Int64(0), to: 36_000, by: 12_000) {
        try await writer.requireAccepted(pcm(frame, 12_000, .mic), channel: .mic, startUS: PCMClock.time(frame))
    }
    let endUS = PCMClock.time(36_000)
    _ = try await writer.recordGap(Span(0, endUS)!, channel: .remote, kind: .loss, reason: .noPackets)
    try await waitForTestEvent("first part to enter beforeSeal") { seals.withLock { $0 } == 1 }
    let close = Task { try await writer.close(endUS: endUS) }
    try await clock.waitForArm(.part(.mic), count: 2)
    clock.advance(by: .seconds(4))
    // The held part completes right after the Stop deadline. The deadline stays spent.
    gate.signal()
    let saved = try await withTestWatchdog("Stop to return at its deadline") { try await close.value }
    #expect(seals.withLock { $0 } == 1)
    #expect(saved.outcome == .partial)
    let gap = try #require(saved.tracks[0].audioGaps.only)
    #expect([0, 500_000].contains(gap.span.startUS) && gap.span.endUS == endUS && gap.reason == .diskDelay)
}

@Test func queuedMicrophoneLossIsDurableWithoutAnotherPacketOrStop() async throws {
    let f = Fixture()
    defer { f.remove() }
    let gate = DispatchSemaphore(value: 0)
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock(),
                                            databaseClock: SuspendingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal { gate.wait() }
    }
    defer { gate.signal(); gate.signal() }
    let writer = try await store.createRecording()
    let block = [Int16](repeating: 13, count: 12_000)
    #expect(try await writer.accept(block, channel: .mic, startUS: 0) == .accepted)
    #expect(try await writer.accept([21,22,23], channel: .mic, startUS: 500_000) == .accepted)
    let loss = AudioGap(span: Span(500_125,3_000_000)!, kind: .loss, reason: .noPackets)
    #expect(try await writer.recordGap(loss.span, channel: .mic, kind: loss.kind, reason: loss.reason) == nil)
    gate.signal()
    gate.signal()
    try await waitForTestEvent("queued microphone loss to become durable") {
        try await store.recording(writer.id).tracks[0].audioGaps.contains(loss)
    }
    let snapshot = try await store.recording(writer.id)
    #expect(snapshot.tracks[0].audioGaps == [loss])
    #expect(snapshot.positions[0].confirmedUS == loss.span.endUS)
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(500_000,500_125)!) == [21,22,23])
}

@Test func noSpaceSealingTailAtStopReportsTrackAndPreservesAcknowledgedSamples() async throws {
    let f = Fixture()
    defer { f.remove() }
    let lock = NSLock()
    final class Disk: @unchecked Sendable { var full = false }
    let disk = Disk()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal && lock.withLock({ disk.full }) { throw POSIXError(.ENOSPC) }
    }
    let rec = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        _ = try await rec.accept([1, 2, 3], channel: ch, startUS: 0)
        _ = try await rec.waitForCheckpoint(ch)
        _ = try await rec.accept([4, 5, 6], channel: ch, startUS: 125)
    }
    lock.withLock { disk.full = true }
    let result = try await rec.waitForClose(endUS: 250)
    #expect(result.outcome == .partial)
    #expect(await rec.diskFull)
    #expect(result.positions.map(\.confirmedUS) == [125, 250])
    #expect(result.positions.map(\.closed) == [false, true])
    #expect(result.tracks.first?.gaps == [Span(125, 250)!])
    #expect(try await store.samples(rec.id, channel: .mic, range: Span(0, 250)!) == [1,2,3,0,0,0])
}

@Test func resumingAfterLongSourceOutageConfirmsFirstNewMarker() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let rec = try await store.createRecording()
    _ = try await rec.accept([1,2,3], channel: .remote, startUS: 0)
    #expect(try await rec.accept([4,5,6], channel: .remote, startUS: 60_000_000) == .accepted)
    let result = try await rec.waitForClose(endUS: 60_000_125)
    #expect(result.tracks.last?.gaps == [Span(125, 60_000_000)!])
    #expect(try await store.samples(rec.id, channel: .remote, range: Span(59_999_875,60_000_125)!) == [0,0,0,4,5,6])
}

@Test func sqliteFullDuringStopQuarantinesUnindexedPartAndClosesHealthyTrack() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let rec = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        _ = try await rec.accept([1,2,3], channel: ch, startUS: 0)
        _ = try await rec.waitForCheckpoint(ch)
        _ = try await rec.accept([4,5,6], channel: ch, startUS: 125)
    }
    // Exhaust SQLite's real page budget on exactly the final mic transaction.
    try await store.disk.db.write { db in
        try db.execute(sql: """
            CREATE TABLE pressure(data BLOB);
            CREATE TRIGGER full_at_stop BEFORE INSERT ON parts WHEN NEW.channel='mic' AND NEW.number=1
            BEGIN INSERT INTO pressure VALUES(zeroblob(4194304)); END;
            """)
        let pages = try #require(try Int.fetchOne(db, sql: "PRAGMA page_count"))
        try db.execute(sql: "PRAGMA max_page_count=\(pages + 4)")
    }
    let saved = try await rec.waitForClose(endUS: 250)
    #expect(saved.outcome == .partial)
    #expect(await rec.diskFull)
    #expect(saved.positions.map(\.confirmedUS) == [125, 250])
    #expect(saved.positions.map(\.closed) == [false, true])
    #expect(saved.tracks.first?.gaps == [Span(125,250)!])
    let quarantine = store.disk.folder(rec.id).appending(path: "Quarantine")
    let files = try FileManager.default.contentsOfDirectory(at: quarantine, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    #expect(try await store.samples(rec.id, channel: .remote, range: Span(0,250)!) == [1,2,3,4,5,6])
}

@Test func stopRetriesOnlyMissingMetadataAfterOneTrackTransactionFails() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let rec = try await store.createRecording()
    for ch in [Channel.mic, .remote] { _ = try await rec.accept([1,2,3], channel: ch, startUS: 0) }
    try await store.disk.db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER reject_close BEFORE UPDATE OF finished ON tracks WHEN NEW.channel='mic'
            BEGIN SELECT RAISE(ABORT, 'synthetic close failure'); END;
            """)
    }
    await #expect(throws: MeetingAudioError.unavailable) { try await rec.waitForClose(endUS: 125) }
    let partial = try await store.recording(rec.id)
    #expect(partial.positions.map(\.closed) == [false, true])
    await #expect(throws: MeetingAudioError.closed) { try await rec.accept([4], channel: .mic, startUS: 125) }
    try await store.disk.db.write { try $0.execute(sql: "DROP TRIGGER reject_close") }
    #expect(try await rec.waitForClose(endUS: 125).outcome == .saved)
}

@Test func conflictingOrphanNumbersAreQuarantinedAndRecoveryIsIdempotent() async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let rec = try await store.createRecording()
        id = rec.id
        _ = try await rec.accept([1,2,3], channel: .mic, startUS: 0)
        _ = try await rec.waitForCheckpoint(.mic)
        let part = try #require(try await store.recording(id).tracks.first?.parts.first)
        for start in [125,250] {
            let orphan = part.file.deletingLastPathComponent().appending(path: "mic-1-\(start).wav")
            try FileManager.default.copyItem(at: part.file, to: orphan)
        }
    }
    for _ in 0..<2 {
        let reopened = try await MeetingStore.open(in: f.dir)
        let snapshot = try await reopened.recording(id)
        #expect(snapshot.positions.first?.confirmedUS == 125)
        #expect(snapshot.positions.first?.unknownTail == true)
        #expect(snapshot.tracks.first?.parts.count == 1)
        #expect(snapshot.tracks.first?.gaps.isEmpty == true)
        let dir = reopened.disk.folder(id).appending(path: "Quarantine")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }
}

@Test func firstBufferAfterLongGapReturnsBeforeDisk() async throws {
    let f = Fixture()
    defer { f.remove() }
    let stalled = DispatchSemaphore(value: 0)
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock()) { ch, point in
        if ch == .remote && point == .beforeSeal { stalled.wait() }
    }
    let rec = try await store.createRecording()
    defer { stalled.signal() }
    let admission = try await withTestWatchdog("first buffer to return while the disk is blocked") {
        try await rec.accept([1,2,3], channel: .remote, startUS: 60_000_000)
    }
    #expect(admission == .accepted)
    stalled.signal()
    let result = try await rec.waitForClose(endUS: 60_000_125)
    #expect(try await store.samples(rec.id, channel: .remote, range: Span(60_000_000,60_000_125)!) == [1,2,3])
    #expect(result.outcome == .partial)
}

@Test func stopReturnsPartialWhileOneWriterIsStillBlockedAndLatePartCannotChangeIt() async throws {
    let f = Fixture()
    defer { f.remove() }
    for boundary in [WritePoint.beforeSeal, .afterRename] {
        let dir = try TestCatalog.directory(at: f.root.appending(path: UUID().uuidString))
        let (entered, signal) = AsyncStream.makeStream(of: Void.self)
        let closing = AsyncStream<Void>.makeStream()
        let stop = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { stop.signal(); release.signal() }
        let clock = TestRecordingClock()
        let store = try await MeetingStore.open(in: dir, deadlineClock: clock) { channel, point in
            if channel == .mic && point == boundary {
                signal.yield(())
                release.wait()
            } else if channel == .remote && point == .stop {
                closing.continuation.yield(())
                stop.wait()
            }
        }
        let recorder = try await store.createRecording()
        for ch in [Channel.mic, .remote] {
            _ = try await recorder.accept([1, 2, 3], channel: ch, startUS: 0)
        }
        let cancelled = Task { try await recorder.close(endUS: 125) }
        try await withTestWatchdog("microphone writer to enter its blocked write") {
            for await _ in entered { break }
        }
        try await withTestWatchdog("shared close to reach the healthy track stop barrier") {
            for await _ in closing.stream { break }
        }
        try await clock.waitForArm(.close)
        try await clock.waitForArm(.part(.mic))
        let expectedExpiry = clock.now + .seconds(4)
        cancelled.cancel()
        let cancellation = try await withTestWatchdog("cancelled close to return before the shared close is released") {
            await cancelled.result
        }
        #expect(throws: CancellationError.self) { try cancellation.get() }
        let secondClose = Task {
            let saved = try await recorder.close(endUS: 125)
            #expect(clock.now == expectedExpiry)
            return saved
        }
        defer { secondClose.cancel() }
        try await clock.waitForArm(.close, count: 2)
        stop.signal()
        try await waitForTestEvent("healthy track to close while the microphone writer is held") {
            try await store.recording(recorder.id).positions.last?.closed == true
        }
        clock.advance(by: .milliseconds(3999))
        #expect(try await store.recording(recorder.id).outcome == .recording)
        clock.advance(by: .milliseconds(1))
        let partial = try await withTestWatchdog("partial close to return while the writer is held") {
            try await secondClose.value
        }
        #expect(clock.earliestElapsedDeadline == expectedExpiry)
        #expect(partial.outcome == .partial)
        #expect(partial.positions.map(\.closed) == [false, true])
        #expect(partial.positions.map(\.confirmedUS) == [0, 125])
        #expect(try await store.samples(recorder.id, channel: .remote, range: Span(0, 125)!) == [1, 2, 3])

        let quarantine = store.disk.folder(recorder.id).appending(path: "Quarantine")
        if boundary == .beforeSeal {
            // Recovery cleans up even if the process died before the writer returned.
            try await store.close()
            let reopened = try await MeetingStore.open(in: dir)
            #expect((try? FileManager.default.contentsOfDirectory(atPath: quarantine.path).count) == 1)
            release.signal()
            try await reopened.close()
        } else {
            // Let a renamed file return against the still-open, finalized catalog.
            release.signal()
            try await waitForTestEvent("late renamed part to reach quarantine") {
                (try? FileManager.default.contentsOfDirectory(atPath: quarantine.path).count) == 1
            }
            try await store.close()
        }
        let reopened = try await MeetingStore.open(in: dir)
        let recovered = try await reopened.recording(recorder.id)
        #expect(recovered.outcome == .partial && recovered.tracks.first?.parts.isEmpty == true)
        #expect(recovered.positions.map(\.confirmedUS) == [0, 125])
    }
}

@Test func closeTimeoutAllowsRetryWhileOtherTrackAlreadyClosed() async throws {
    let f = Fixture()
    defer { f.remove() }
    let release = DispatchSemaphore(value: 0)
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { channel, point in
        if channel == .mic && point == .stop { release.wait() }
    }
    let recorder = try await store.createRecording()
    defer { release.signal() }
    for ch in [Channel.mic, .remote] { _ = try await recorder.accept([7], channel: ch, startUS: 0) }
    let closing = Task { try await recorder.close(endUS: 41) }
    try await clock.waitForArm(.close)
    try await waitForTestEvent("healthy track to finish before the blocked close expires") {
        try await store.recording(recorder.id).positions.last?.closed == true
    }
    clock.advance(by: .seconds(8))
    let result = try await withTestWatchdog("blocked close to report its timeout") { await closing.result }
    #expect(throws: MeetingAudioError.closeTimedOut) { try result.get() }
    let interim = try await store.recording(recorder.id)
    #expect(interim.positions.map(\.closed) == [false, true])
    release.signal()
    #expect(try await recorder.waitForClose(endUS: 41).outcome == .saved)
}

@Test func sameQuarterSecondTailRequiresCleanStopToBeSaved() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    for lost in [false, true] {
        let rec = try await store.createRecording()
        _ = try await rec.accept([Int16](repeating: 1, count: 12_000), channel: .mic, startUS: 0)
        _ = try await rec.accept([2, 3, 4], channel: .remote, startUS: 0)
        let resume: Int64 = lost ? 250 : 125
        let frames = 6_000 - Int(try PCMClock.frame(resume))
        _ = try await rec.accept(Array(repeating: 5, count: frames), channel: .remote, startUS: resume)
        let saved = try await rec.waitForClose(endUS: 500_000)
        #expect(saved.outcome == (lost ? .partial : .saved))
        let remote = try #require(saved.tracks.last)
        #expect(remote.audioGaps.last == AudioGap(span: Span(250_000, 500_000)!, kind: lost ? .loss : .stopEdge))
        if lost {
            #expect(remote.audioGaps.first == AudioGap(span: Span(125,250)!, kind: .loss))
        }
        #expect(saved.positions.last?.confirmedUS == (lost ? 250_000 : 500_000))
        #expect(try await store.samples(rec.id, channel: .remote, range: Span(249_875, 250_125)!) == [5,5,5,0,0,0])
    }
}

@Test func recoveryAfterSingleClosedTrackOrFailedTrackWithOrphanStaysPartial() async throws {
    let f = Fixture(), recoveredFixture = Fixture()
    defer { f.remove(); recoveredFixture.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let oneTrack = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        _ = try await oneTrack.accept(Array(repeating: 3, count: 6_000), channel: ch, startUS: 0)
    }
    try await store.disk.db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER reject_mic_close BEFORE UPDATE OF finished ON tracks WHEN NEW.channel='mic'
            BEGIN SELECT RAISE(ABORT, 'synthetic crash after remote close'); END;
            """)
    }
    await #expect(throws: MeetingAudioError.unavailable) { try await oneTrack.waitForClose(endUS: 500_000) }
    try await store.disk.db.write { try $0.execute(sql: "DROP TRIGGER reject_mic_close") }

    // Also stage a meeting where both tracks finished via Stop, mic failed (closed=0) with an orphan WAV,
    // and the process crashed before finalize.
    let failedMic = try await store.createRecording()
    _ = try await failedMic.accept([1, 2, 3], channel: .mic, startUS: 0)
    _ = try await failedMic.waitForCheckpoint(.mic)
    _ = try await failedMic.accept(Array(repeating: 5, count: 6_000), channel: .remote, startUS: 0)
    _ = try await failedMic.waitForCheckpoint(.remote)
    _ = try PartFile.seal(samples: [9, 9, 9], channel: .mic, number: 1, start: 3,
                          directory: store.disk.folder(failedMic.id, .mic), probe: { _, _ in })
    try store.disk.finishTrack(failedMic.id, .mic, end: 500_000, stop: nil, closed: false, tailReason: .diskDelay)
    try store.disk.finishTrack(failedMic.id, .remote, end: 500_000, stop: nil, closed: true)

    let fm = FileManager.default
    try fm.createDirectory(at: recoveredFixture.root, withIntermediateDirectories: true)
    let crashDB = try DatabaseQueue(path: recoveredFixture.root.appending(path: "recordings.sqlite").path)
    try store.disk.db.backup(to: crashDB)
    try crashDB.close()
    try fm.copyItem(at: f.root.appending(path: "Meetings"),
                    to: recoveredFixture.root.appending(path: "Meetings"))

    let reopened = try await MeetingStore.open(in: recoveredFixture.dir, deadlineClock: TestRecordingClock())
    let single = try await reopened.recording(oneTrack.id)
    #expect(single.outcome == .partial)
    #expect(single.positions.first { $0.channel == .mic }?.unknownTail == true)
    #expect(single.positions.first { $0.channel == .remote }?.unknownTail == false)

    let failed = try await reopened.recording(failedMic.id)
    #expect(failed.outcome == .partial)
    #expect(failed.tracks.first { $0.channel == .mic }?.audioGaps == [
        AudioGap(span: Span(125, 500_000)!, kind: .loss, reason: .diskDelay)])
    #expect(failed.tracks.first { $0.channel == .remote }?.audioGaps == [
        AudioGap(span: Span(250_000, 500_000)!, kind: .stopEdge)])
    #expect(failed.positions.first { $0.channel == .mic }?.confirmedUS == 125)
    #expect(failed.positions.first { $0.channel == .remote }?.confirmedUS == 500_000)
    #expect(try fm.contentsOfDirectory(atPath: reopened.disk.folder(failedMic.id).appending(path: "Quarantine").path).count == 1)
    try await reopened.close()
}

@Test func preStopDeadlineDoesNotRetireFinalPartDuringClose() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let entered = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: SuspendingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal {
            entered.continuation.finish()
            release.wait()
        }
    }
    let writer = try await store.createRecording()
    let samples = Array(repeating: Int16(19), count: 12_000)
    _ = try await writer.accept(samples, channel: .remote, startUS: 0)
    _ = try await writer.waitForCheckpoint(.remote)
    _ = try await writer.accept(samples, channel: .mic, startUS: 0)
    try await withTestWatchdog("microphone writer to enter beforeSeal") { for await _ in entered.stream {} }
    try await clock.waitForArm(.part(.mic))
    clock.advance(by: .seconds(2))
    let closing = Task { try await writer.close(endUS: 500_000) }
    try await clock.waitForArm(.part(.mic), count: 2)
    // At 5 s the original deadline (4 s) has passed and the close deadline for the part (6 s) has not.
    clock.advance(by: .seconds(3))
    release.signal()
    let saved = try await withTestWatchdog("close to save the rearmed microphone part") { try await closing.value }
    #expect(saved.outcome == .saved)
    #expect(saved.tracks.first?.parts.only?.sampleCount == 12_000)
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(499_875, 500_000)!) == [19,19,19])
    #expect(!FileManager.default.fileExists(atPath: store.disk.folder(writer.id).appending(path: "Quarantine").path))
}

@Test func macGapFromStartAndLongGapWithReturnSurviveReopen() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    var ids: [UUID] = []
    let outageEnd: Int64 = 6_000_000
    for returns in [false, true] {
        let recorder = try await store.createRecording()
        ids.append(recorder.id)
        let end = outageEnd + (returns ? 125 : 0)
        for second in 0..<6 {
            _ = try await recorder.accept(Array(repeating: 11, count: 24_000), channel: .mic, startUS: Int64(second * 1_000_000))
            _ = try await recorder.waitForCheckpoint(.mic)
        }
        if returns {
            _ = try await recorder.accept([11, 12, 13], channel: .mic, startUS: outageEnd)
            _ = try await recorder.accept([1, 2, 3], channel: .remote, startUS: 0)
        }
        let span = Span(returns ? 125 : 0, outageEnd)!
        #expect(try await recorder.recordMacAudioGap(span, reason: returns ? .noData : .accessDenied) == nil)
        #expect(try await store.recording(recorder.id).positions.last?.confirmedUS == outageEnd)
        if returns {
            _ = try await recorder.accept([4, 5, 6], channel: .remote, startUS: outageEnd)
        }
        let saved = try await recorder.waitForClose(endUS: end)
        #expect(saved.outcome == .saved)
        #expect(saved.positions.last?.confirmedUS == end)
    }
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.dir)
    for (index, id) in ids.enumerated() {
        let returns = index == 1
        let meeting = try await reopened.recording(id)
        let remote = try #require(meeting.tracks.last)
        #expect(meeting.outcome == .saved && meeting.positions.allSatisfy(\.closed))
        #expect(remote.audioGaps == [AudioGap(span: Span(returns ? 125 : 0, outageEnd)!, kind: returns ? .macNoData : .macAccessDenied)])
        #expect(meeting.positions.last?.confirmedUS == outageEnd + (returns ? 125 : 0))
        let end = returns ? outageEnd + 125 : outageEnd
        #expect(try await reopened.samples(id, channel: .remote, range: Span(outageEnd - 125, end)!) == (returns ? [0,0,0,4,5,6] : [0,0,0]))
        #expect(try await reopened.samples(id, channel: .mic, range: Span(0,125)!) == [11,11,11])
    }
}

@Test func missingMicrophoneRemainsALossEvenWithAnAcknowledgedFinalPart() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let rec = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        _ = try await rec.accept([1,2,3], channel: ch, startUS: 0)
    }
    _ = try await rec.waitForCheckpoint(.mic)
    let stop = try await rec.sourceLost(.mic, atUS: 125)
    _ = try await rec.accept([4,5,6], channel: .remote, startUS: 125)
    let saved = try await rec.waitForClose(endUS: 250)
    #expect(saved.outcome == .partial)
    #expect(stop.channel == .mic && stop.confirmedUS == 125)
    #expect(saved.positions.first?.stop == stop && saved.positions.first?.confirmedUS == 125)
    #expect(saved.tracks.first?.audioGaps == [AudioGap(span: Span(125,250)!, kind: .loss)])
}

@Test func migrationFromV2BacksUpLossAndPreservesEveryAudioFile() async throws {
    let f = Fixture()
    defer { f.remove() }
    let id = UUID()
    let folder = f.root.appending(path: "Meetings").appending(path: id.uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let old = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
    try await old.write { db in
        try db.execute(sql: MeetingDatabase.recordingSchema)
        try db.execute(sql: MeetingDatabase.analysisSchema)
        try db.execute(sql: "PRAGMA user_version=2")
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'partial')", arguments: [id.uuidString])
    }
    var hashes: [URL: String] = [:]
    for ch in [Channel.mic, .remote] {
        let directory = folder.appending(path: ch.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let part = try PartFile.seal(samples: [1,2,3], channel: ch, number: 0, start: ch == .mic ? 0 : 3,
                                     directory: directory, probe: { _,_ in })
        hashes[part.file] = part.sha256
        try await old.write { db in
            try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,?,1,1)",
                           arguments: [id.uuidString, ch.rawValue, part.startUS + 125])
            try db.execute(sql: "INSERT INTO parts VALUES (?,?,0,?,3,?)", arguments: [id.uuidString, ch.rawValue, part.startUS, part.sha256])
            if ch == .remote {
                try db.execute(sql: "INSERT INTO gaps VALUES (?,?,0,125)", arguments: [id.uuidString, ch.rawValue])
            }
        }
    }
    try old.close()
    let migrated = try await MeetingStore.open(in: f.dir)
    let meeting = try await migrated.recording(id)
    #expect(meeting.outcome == .partial)
    #expect(meeting.tracks.last?.audioGaps == [AudioGap(span: Span(0,125)!, kind: .loss)])
    #expect(meeting.tracks.flatMap(\.parts).count == hashes.count)
    for track in meeting.tracks {
        for part in track.parts {
            #expect(try PartFile.inspect(part.file, channel: track.channel).sha256 == hashes[part.file])
            #expect(part.sha256 == hashes[part.file])
        }
    }
    let backups = try FileManager.default.contentsOfDirectory(at: f.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let reviewBackup = try #require(backups.filter { $0.lastPathComponent.hasPrefix("before-4-") }.only)
    let previous = try DatabaseQueue(path: reviewBackup.path)
    #expect(try await previous.read { try Int.fetchOne($0, sql: "PRAGMA user_version") } == 3)
    #expect(try await previous.read { try !$0.tableExists("people") && Int.fetchOne($0, sql: "SELECT count(*) FROM parts") == 2 })
    #expect(try await migrated.reviewChoices().first?.run.key.meetingID == id)
    let backup = try #require(backups.filter { $0.lastPathComponent.hasPrefix("before-3-") }.only)
    let copy = try DatabaseQueue(path: backup.path)
    #expect(try await copy.read { try Int.fetchOne($0, sql: "PRAGMA user_version") } == 2)
    #expect(try await copy.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM gaps") } == 1)
    #expect(try await copy.read { try $0.columns(in: "gaps").allSatisfy { $0.name != "kind" } })
}

@Test func recoveryKeepsDurableMacGapAndQuarantinesOverlappingOrphan() async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let rec = try await store.createRecording()
        id = rec.id
        _ = try await withTestWatchdog("Mac audio gap to become durable") {
            try await rec.recordMacAudioGap(Span(0, 6_000_000)!, reason: .noData)
        }
        // A complete but unindexed WAV with the next number overlaps acknowledged silence.
        _ = try PartFile.seal(samples: [8,9,10], channel: .remote, number: 0, start: 0,
                              directory: store.disk.folder(id, .remote), probe: { _,_ in })
    }
    let reopened = try await MeetingStore.open(in: f.dir)
    let recovered = try await reopened.recording(id)
    #expect(recovered.outcome == .partial && recovered.positions.last?.unknownTail == true)
    #expect(recovered.positions.last?.confirmedUS == 6_000_000)
    #expect(recovered.tracks.last?.parts.isEmpty == true)
    #expect(recovered.tracks.last?.audioGaps == [AudioGap(span: Span(0,6_000_000)!, kind: .macNoData)])
    let quarantine = reopened.disk.folder(id).appending(path: "Quarantine")
    #expect(try FileManager.default.contentsOfDirectory(atPath: quarantine.path).count == 1)
}

@Test func unreadableRegisteredPartIsDiscoveredByPlaybackOfAnotherPart() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        for start: Int64 in [0, 125] {
            _ = try await writer.accept([11,12,13], channel: ch, startUS: start)
            _ = try await writer.waitForCheckpoint(ch)
        }
    }
    let saved = try await writer.waitForClose(endUS: 250)
    let bad = try #require(saved.tracks.first?.parts.last)
    for _ in 0..<2 {
        let other = try await store.createRecording()
        _ = try await other.waitForClose(endUS: 0)
    }
    try await store.close()
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: bad.file.path)
    let reopened = try await MeetingStore.open(in: f.dir)
    #expect(try await reopened.reviewChoices().count == 3)
    #expect(try await reopened.recording(writer.id).outcome == .saved)
    try await reopened.playbackSamples(writer.id, channel: .mic, range: Span(0,125)!) { _ in }
    let partial = try await reopened.recording(writer.id)
    #expect(partial.outcome == .partial)
    #expect(partial.tracks.first?.audioGaps == [AudioGap(span: Span(125,250)!, kind: .loss, reason: .unreadable)])
    #expect(partial.tracks.last?.audioGaps == [])
    #expect(try await reopened.samples(writer.id, channel: .mic, range: Span(0,250)!) == [11,12,13,0,0,0])
    #expect(try FileManager.default.contentsOfDirectory(atPath: reopened.disk.folder(writer.id).appending(path: "Quarantine").path).count == 1)
}

@Test(arguments: [false, true])
func writerSurvivesSQLiteContention(timeout: Bool) async throws {
    let f = Fixture()
    defer { f.remove() }
    let sealed = DispatchSemaphore(value: 0)
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: timeout ? clock : SuspendingClock()) { ch, point in
        if ch == .mic && point == .afterRename { sealed.signal() }
    }
    let writer = try await store.createRecording()
    let lock = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
    let (locked, acquired) = AsyncStream<Void>.makeStream()
    let unlock = DispatchSemaphore(value: 0)
    defer { unlock.signal() }
    let release = Task {
        try await lock.writeWithoutTransaction { db in
            try db.inTransaction(.immediate) {
                acquired.yield(())
                if timeout {
                    unlock.wait()
                } else {
                    guard sealed.wait(timeout: .now() + 30) == .success else { throw MeetingAudioError.closeTimedOut }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                return .commit
            }
        }
    }
    try await withTestWatchdog("second connection to acquire the catalog") {
        for await _ in locked { break }
    }
    #expect(try await writer.accept([7,8,9], channel: .mic, startUS: 0) == .accepted)
    let checkpoint = Task { await writer.checkpoint(.mic) }
    if timeout {
        try await clock.waitForArm(.database(.mic))
        try await waitForTestEvent("microphone registration to encounter the locked catalog") {
            store.disk.waitingOnBusyDatabase(.mic)
        }
        clock.advance(by: .seconds(3))
    }
    _ = try await withTestWatchdog("first microphone part to finish its SQLite wait") { await checkpoint.value }
    unlock.signal()
    try await release.value
    #expect(try await writer.accept([21,22,23], channel: .mic, startUS: 125) == .accepted)
    _ = try await writer.waitForCheckpoint(.mic)
    _ = try await writer.accept([1,2,3,4,5,6], channel: .remote, startUS: 0)
    let saved = try await writer.waitForClose(endUS: 250)
    #expect(saved.outcome == (timeout ? .partial : .saved))
    #expect(saved.tracks[0].audioGaps == (timeout ? [AudioGap(span: Span(0,125)!, kind: .loss, reason: .databaseBusy)] : []))
    #expect(try await store.samples(writer.id, channel: .mic, range: Span(0,250)!) ==
            (timeout ? [0,0,0,21,22,23] : [7,8,9,21,22,23]))
    let quarantine = store.disk.folder(writer.id).appending(path: "Quarantine")
    if timeout { #expect(try FileManager.default.contentsOfDirectory(atPath: quarantine.path).count == 1) }
    else { #expect(!FileManager.default.fileExists(atPath: quarantine.path)) }
}

@Test func migrationFromPopulatedV5PreservesGapKindsAndAddsReasons() async throws {
    let seed = Fixture(), f = Fixture()
    defer { seed.remove(); f.remove() }
    let latest = try await MeetingStore.open(in: seed.dir)
    try await latest.close()
    let fm = FileManager.default
    let backups = try fm.contentsOfDirectory(at: seed.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let v5 = try #require(backups.first { $0.lastPathComponent.hasPrefix("before-6-") })
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true)
    let dbURL = f.root.appending(path: "recordings.sqlite")
    try fm.copyItem(at: v5, to: dbURL)
    let id = UUID()
    let kinds: [AudioGap.Kind] = [.loss, .startEdge, .stopEdge, .macAccessDenied, .macNoData]
    let old = try DatabaseQueue(path: dbURL.path)
    try await old.write { db in
        #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == 5)
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'partial')", arguments: [id.uuidString])
        for ch in [Channel.mic, .remote] {
            try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,625,1,1)",
                           arguments: [id.uuidString, ch.rawValue])
            for (i, kind) in kinds.enumerated() {
                try db.execute(sql: "INSERT INTO gaps(meeting,channel,startUS,endUS,kind) VALUES (?,?,?,?,?)",
                               arguments: [id.uuidString, ch.rawValue, i * 125, (i + 1) * 125, kind.rawValue])
            }
        }
    }
    try old.close()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let previous = try fm.contentsOfDirectory(at: f.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let backup = try DatabaseQueue(path: #require(previous.filter { $0.lastPathComponent.hasPrefix("before-6-") }.only).path)
    #expect(try await backup.read { try Int.fetchOne($0, sql: "PRAGMA user_version") == 5 && Int.fetchOne($0, sql: "SELECT count(*) FROM gaps") == 10 })
    for track in try await store.recording(id).tracks {
        #expect(track.audioGaps == kinds.enumerated().map { i, kind in
            AudioGap(span: Span(Int64(i) * 125, Int64(i + 1) * 125)!, kind: kind)
        })
    }
    let writer = try await store.createRecording()
    let reasons: [AudioGap.Reason] = [.overflow, .diskDelay, .databaseBusy, .noPackets, .unreadable]
    for ch in [Channel.mic, .remote] {
        for (i, reason) in reasons.enumerated() {
            let start = Int64(i) * 125
            #expect(try await writer.recordGap(Span(start, start + 125)!, channel: ch, kind: .loss, reason: reason) == nil)
        }
    }
    let partial = try await writer.waitForClose(endUS: 625)
    #expect(partial.outcome == .partial)
    for track in partial.tracks { #expect(track.audioGaps.compactMap(\.reason) == reasons) }
}

@Test func sleepAndWakeEdgePreserveCompleteOutcomeOnBothTracks() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    for ch in [Channel.mic, .remote] {
        #expect(try await writer.recordGap(Span(0,600_000_000)!, channel: ch, kind: .sleep) == nil)
        #expect(try await writer.recordGap(Span(600_000_000,600_000_125)!, channel: ch, kind: .wakeEdge) == nil)
    }
    let saved = try await writer.waitForClose(endUS: 600_000_125)
    #expect(saved.outcome == .saved)
    for track in saved.tracks { #expect(track.audioGaps.map(\.kind) == [.sleep, .wakeEdge]) }
}

@Test func unreadableOrphanKeepsAllMeetingsAndUnknownTail() async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        for _ in 0..<2 { _ = try await store.createRecording().waitForClose(endUS: 0) }
        let writer = try await store.createRecording()
        id = writer.id
        let part = try PartFile.seal(samples: [4,5,6], channel: .remote, number: 0, start: 0,
                                     directory: store.disk.folder(id, .remote), probe: { _,_ in })
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: part.file.path)
    }
    let reopened = try await MeetingStore.open(in: f.dir)
    #expect(try await reopened.reviewChoices().count == 3)
    let recovered = try #require(reopened.takeRecoveredRecordings().only)
    #expect(recovered.id == id && recovered.outcome == .partial)
    #expect(recovered.positions.last?.unknownTail == true && recovered.tracks.last?.parts.isEmpty == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: reopened.disk.folder(id).appending(path: "Quarantine").path).count == 1)
}

@Test(arguments: [1, 2])
func interruptedUnreadableQuarantineRecoversNextOrphan(removed: Int) async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        let writer = try await store.createRecording()
        id = writer.id
        for i in 0..<3 {
            _ = try await writer.accept([1,2,3], channel: .mic, startUS: Int64(i) * 125)
            _ = try await writer.waitForCheckpoint(.mic)
        }
        try await waitForTestEvent("three microphone parts to be registered before quarantine") {
            try await store.recording(id).tracks.first { $0.channel == .mic }?.parts.count == 3
        }
        let track = try #require(try await store.recording(id).tracks.first { $0.channel == .mic })
        try #require(track.parts.indices.contains(removed), "Expected the microphone part selected for quarantine")
        let part = track.parts[removed]
        // Stop after committing the catalog transaction, before the file move.
        try store.disk.markUnreadable(part, id, .mic)
        #expect(try await store.recording(id).outcome == .recording)
        _ = try PartFile.seal(samples: [51,52,53], channel: .mic, number: 3, start: 9,
                              directory: store.disk.folder(id, .mic), probe: { _,_ in })
        _ = try PartFile.seal(samples: [71,72,73], channel: .remote, number: 0, start: Int64(3 * removed),
                              directory: store.disk.folder(id, .remote), probe: { _,_ in })
    }
    let reopened = try await MeetingStore.open(in: f.dir)
    let recovered = try #require(reopened.takeRecoveredRecordings().only)
    let start = Int64(removed) * 125
    let gap = AudioGap(span: Span(start, start + 125)!, kind: .loss, reason: .unreadable)
    #expect(recovered.outcome == .partial && recovered.positions[0].unknownTail)
    #expect(recovered.tracks[0].audioGaps == [gap])
    #expect(try await reopened.samples(id, channel: .mic, range: Span(375,500)!) == [51,52,53])
    #expect(try await reopened.samples(id, channel: .remote, range: gap.span) == [71,72,73])
    try await reopened.close()
    let again = try await MeetingStore.open(in: f.dir)
    #expect(try await again.recording(id).tracks[0].audioGaps == [gap])
    #expect(try FileManager.default.contentsOfDirectory(atPath: again.disk.folder(id).appending(path: "Quarantine").path).count == 1)
}

@Test func liveReadOfUnreadablePartStillAllowsCrashRecovery() async throws {
    let f = Fixture(), afterCrash = Fixture()
    defer { f.remove(); afterCrash.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    let id = writer.id
    _ = try await writer.accept([1,2,3], channel: .remote, startUS: 0)
    _ = try await writer.waitForCheckpoint(.remote)
    let part = try #require(try await store.recording(id).tracks[1].parts.first)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: part.file.path)
    #expect(try await store.samples(id, channel: .remote, range: Span(0,125)!) == [0,0,0])
    _ = try await writer.accept([21,22,23], channel: .remote, startUS: 125)
    #expect(try await writer.waitForCheckpoint(.remote) == 250)
    try await writer.recordMacOverlapLoss(Span(0,250)!)
    #expect(try await store.recording(id).outcome == .recording)

    // Open exactly the pre-Stop disk state, independently of the live process lease.
    let fm = FileManager.default
    try fm.createDirectory(at: afterCrash.root, withIntermediateDirectories: true)
    let crashDB = try DatabaseQueue(path: afterCrash.root.appending(path: "recordings.sqlite").path)
    try store.disk.db.backup(to: crashDB)
    try crashDB.close()
    // Copying a fixture with mode 000 would itself try to read the quarantined PCM.
    let quarantined = try #require(fm.contentsOfDirectory(at: store.disk.folder(id).appending(path: "Quarantine"),
                                                          includingPropertiesForKeys: nil).only)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: quarantined.path)
    try fm.copyItem(at: f.root.appending(path: "Meetings"), to: afterCrash.root.appending(path: "Meetings"))
    let reopened = try await MeetingStore.open(in: afterCrash.dir)
    let recovered = try #require(reopened.takeRecoveredRecordings().only)
    #expect(recovered.id == id && recovered.outcome == .partial && recovered.positions[1].unknownTail)
    #expect(recovered.tracks[1].audioGaps == [AudioGap(span: Span(0,125)!, kind: .loss, reason: .unreadable),
                                             AudioGap(span: Span(125,250)!, kind: .loss)])
    #expect(try await reopened.samples(id, channel: .remote, range: Span(125,250)!) == [21,22,23])
}

@Test func bothWritersResumeAfterWaitingForOneSQLiteConnection() async throws {
    let f = Fixture()
    defer { f.remove() }
    let firstWrites = OSAllocatedUnfairLock(initialState: Set<Channel>())
    let resume = DispatchGroup()
    resume.enter()
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { channel, point in
        if point == .beforeSeal && !firstWrites.withLock({ $0.insert(channel).inserted }) {
            resume.wait()
        }
    }
    let writer = try await store.createRecording()
    let holder = try await lockCatalog(f)
    // Stage each marker's first sample behind the busy write in the same actor turn.
    // A blocked checkpoint may return on expiry before writeFinished clears that state.
    func stage(_ writer: isolated MeetingRecorder, _ channel: Channel) throws {
        #expect(try writer.accept([1,2,3], channel: channel, startUS: 0) == .accepted)
        _ = Task.immediate { await writer.checkpoint(channel) }
        #expect(try writer.accept([51], channel: channel, startUS: 125) == .accepted)
    }
    do {
        defer { resume.leave() }
        for ch in [Channel.mic, .remote] { try await stage(writer, ch) }
        for ch in [Channel.mic, .remote] { try await clock.waitForArm(.database(ch)) }
        clock.advance(by: .seconds(3))
        try await waitForTestEvent("both busy parts to reach quarantine") {
            [Channel.mic, .remote].allSatisfy { channel in
                let marker = writer.directory.appending(path: "Quarantine/\(channel.rawValue)-0-125-loss-databaseBusy")
                return FileManager.default.fileExists(atPath: marker.path)
            }
        }
        try holder.close()
    }
    for ch in [Channel.mic, .remote] {
        try await waitForTestEvent("first marker sample to be saved on the resumed track") {
            try await writer.waitForCheckpoint(ch) == 166
        }
        #expect(try await writer.accept([52,53], channel: ch, startUS: 166) == .accepted)
        #expect(try await writer.waitForCheckpoint(ch) == 250)
    }
    let recording = try await writer.waitForClose(endUS: 250)
    for track in recording.tracks {
        #expect(track.audioGaps == [AudioGap(span: Span(0,125)!, kind: .loss, reason: .databaseBusy)])
        #expect(try await store.samples(writer.id, channel: track.channel, range: Span(125,250)!) == [51,52,53])
    }
}

private func lockCatalog(_ fixture: Fixture) async throws -> DatabaseQueue {
    var config = Configuration()
    config.allowsUnsafeTransactions = true
    let holder = try DatabaseQueue(path: fixture.root.appending(path: "recordings.sqlite").path,
                                   configuration: config)
    try await holder.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }
    return holder
}

@Test func busyExplicitGapKeepsItsKindAndAdmitsTheNextPart() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let writer = try await store.createRecording()
    let holder = try await lockCatalog(f)
    let gap = Span(0,125)!
    async let recordingGap = writer.recordMacAudioGap(gap, reason: .noData)
    try await waitForTestEvent("gap write to encounter the locked catalog") {
        store.disk.waitingOnBusyDatabase(.remote)
    }
    try holder.close()
    let stop = try await recordingGap
    #expect(stop == nil)
    #expect(try await writer.waitForCheckpoint(.remote) == 125)
    #expect(try await writer.accept([21,22,23], channel: .remote, startUS: 125) == .accepted)
    #expect(try await writer.waitForCheckpoint(.remote) == 250)
    _ = try await writer.accept([1,2,3,4,5,6], channel: .mic, startUS: 0)
    let saved = try await writer.waitForClose(endUS: 250)
    #expect(saved.outcome == .saved)
    #expect(saved.tracks[1].audioGaps == [AudioGap(span: gap, kind: .macNoData)])
    #expect(try await store.samples(writer.id, channel: .remote, range: Span(125,250)!) == [21,22,23])
}

@Test func busyPartDefersWhileCatalogQueueIsHeld() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock)
    let writer = try await store.createRecording()
    let holder = try await lockCatalog(f)
    #expect(try await writer.accept([1, 2, 3], channel: .mic, startUS: 0) == .accepted)
    let checkpoint = Task { await writer.checkpoint(.mic) }
    try await clock.waitForArm(.part(.mic))
    try await waitForTestEvent("microphone BEGIN IMMEDIATE to encounter the lock") {
        store.disk.waitingOnBusyDatabase(.mic)
    }

    // asyncRead submits synchronously, so the hold is queued behind BEGIN before its deadline expires.
    let release = DispatchSemaphore(value: 0)
    let holding = OSAllocatedUnfairLock(initialState: false)
    store.disk.db.asyncRead { result in
        guard case .success = result else { return }
        holding.withLock { $0 = true }
        release.wait()
    }
    do {
        defer { release.signal() }
        clock.advance(by: .seconds(3))
        let marker = writer.directory.appending(path: "Quarantine/mic-0-125-loss-databaseBusy")
        try await waitForTestEvent("busy part to reach quarantine while the catalog queue is held") {
            holding.withLock { $0 } && FileManager.default.fileExists(atPath: marker.path)
        }
        let confirmed = try await withTestWatchdog("busy writer to finish before its four-second deadline") {
            await checkpoint.value
        }
        #expect(confirmed == 0)
        try holder.close()
    }
    #expect(try await writer.accept([41, 42, 43], channel: .mic, startUS: 125) == .accepted)
    #expect(try await writer.waitForCheckpoint(.mic) == 250)
    _ = try await writer.waitForClose(endUS: 250)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: clock)
    let saved = try await reopened.recording(writer.id)
    #expect(saved.positions.first?.stop == nil)
    #expect(saved.tracks.first?.audioGaps == [AudioGap(span: Span(0, 125)!, kind: .loss, reason: .databaseBusy)])
    #expect(try await reopened.samples(writer.id, channel: .mic, range: Span(125, 250)!) == [41, 42, 43])
}

@Test(arguments: [false, true], [false, true])
func sourceRetirementOrdersBusyPartPublication(fileFirst: Bool, busyRetirement: Bool) async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let databaseClock = TestRecordingClock()
    let paused = OSAllocatedUnfairLock(initialState: false)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: databaseClock) { ch, point in
        if ch == .mic && point == (fileFirst ? .afterDeferredGap : .beforeDeferredGap) {
            paused.withLock { $0 = true }
            release.wait()
        }
    }
    let writer = try await store.createRecording()
    let holder = try await lockCatalog(f)
    _ = try await writer.accept([11, 12, 13], channel: .mic, startUS: 0)
    let checkpoint = Task { await writer.checkpoint(.mic) }
    try await clock.waitForArm(.part(.mic))
    try await waitForTestEvent("microphone part to enter the busy handler") {
        store.disk.waitingOnBusyDatabase(.mic)
    }
    databaseClock.advance(by: .seconds(3))
    try await waitForTestEvent("busy part to reach its publication barrier") { paused.withLock { $0 } }
    if !busyRetirement { try holder.close() }
    _ = try await writer.recordGap(Span(125, 250)!, channel: .mic, kind: .loss, reason: .noPackets)
    let stop = try await writer.sourceLost(.mic, atUS: 375)
    clock.advance(by: .seconds(4))
    if busyRetirement {
        try await databaseClock.waitForArm(.database(.mic), count: 2)
        databaseClock.advance(by: .seconds(3))
        let marker = writer.directory.appending(path: "PendingGaps/mic-125-375-loss-noPackets")
        try await waitForTestEvent("retirement fallback to persist the source loss") {
            FileManager.default.fileExists(atPath: marker.path)
        }
        try holder.close()
    }
    try await waitForTestEvent("admission stop to commit before releasing the busy writer") {
        try await store.recording(writer.id).positions.first?.stop == stop
    }
    release.signal()
    let quarantine = writer.directory.appending(path: "Quarantine")
    try await waitForTestEvent("busy microphone part to reach quarantine") {
        (try? FileManager.default.contentsOfDirectory(atPath: quarantine.path).isEmpty) == false
    }
    let filename = try #require(FileManager.default.contentsOfDirectory(atPath: quarantine.path).only)
    if fileFirst {
        #expect(filename == "mic-0-125-loss-databaseBusy")
    } else {
        #expect(UUID(uuidString: filename) != nil)
    }
    let pending = try store.disk.deferredGaps(writer.id, .mic).compactMap { $0.marker?.lastPathComponent }
    let fallbackFiles = fileFirst ? ["mic-125-375-loss-noPackets"] :
        ["mic-0-125-loss-diskDelay", "mic-125-375-loss-noPackets"]
    #expect(pending == (busyRetirement ? fallbackFiles : []))
    _ = try await withTestWatchdog("retired writer checkpoint to return") { await checkpoint.value }
    _ = try await writer.waitForClose(endUS: 375)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: clock)
    let saved = try await reopened.recording(writer.id)
    #expect(saved.positions.first?.stop == stop)
    #expect(saved.tracks.first?.parts.isEmpty == true)
    #expect(saved.tracks.first?.audioGaps == [
        AudioGap(span: Span(0, 125)!, kind: .loss, reason: fileFirst ? .databaseBusy : .diskDelay),
        AudioGap(span: Span(125, 375)!, kind: .loss, reason: .noPackets)])
}

@Test func expiredExplicitGapKeepsTheNextPartForTheBusyCatalog() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock, databaseClock: TestRecordingClock())
    let writer = try await store.createRecording()
    let holder = try await lockCatalog(f)
    let gap = Span(0,125)!

    let recordingGap = Task { try await writer.recordMacAudioGap(gap, reason: .noData) }
    try await clock.waitForArm(.part(.remote))
    try await waitForTestEvent("gap writer to encounter the busy database") {
        store.disk.waitingOnBusyDatabase(.remote)
    }
    clock.advance(by: .seconds(4))
    try await withTestWatchdog("expired writer to release the gap checkpoint") {
        let stop = try await recordingGap.value
        #expect(stop == nil)
        #expect(await writer.checkpoint(.remote) == 0)
    }
    #expect(try await writer.accept([21,22,23], channel: .remote, startUS: 125) == .accepted)
    try holder.close()

    try await waitForTestEvent("the gap and the next part to finish after unlocking") {
        try await writer.waitForCheckpoint(.remote) == 250
    }
    _ = try await writer.accept([1,2,3,4,5,6], channel: .mic, startUS: 0)
    let saved = try await writer.waitForClose(endUS: 250)
    #expect(saved.tracks[1].audioGaps == [AudioGap(span: gap, kind: .macNoData)])
    #expect(try await store.samples(saved.id, channel: .remote, range: Span(125,250)!) == [21,22,23])
}

@Test func fiveSecondSQLiteLockPreservesQueuedMarkerAndAttributesBothLosses() async throws {
    let f = Fixture()
    defer { f.remove() }
    let sealed = AsyncStream<Void>.makeStream()
    let locked = DispatchSemaphore(value: 0)
    defer { locked.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock(),
                                           databaseClock: SuspendingClock()) { channel, point in
        if channel == .mic && point == .afterRename {
            sealed.continuation.yield(())
            locked.wait()
            locked.signal()
        }
    }
    let writer = try await store.createRecording()
    let other = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
    let second = [Int16](repeating: 21, count: 24_000)
    #expect(try await writer.accept(second, channel: .mic, startUS: 0) == .accepted)
    try await withTestWatchdog("sealed microphone part to reach registration") {
        for await _ in sealed.stream { break }
    }
    let unlock = Task {
        try await other.writeWithoutTransaction { db in
            try db.inTransaction(.immediate) {
                locked.signal()
                Thread.sleep(forTimeInterval: 5)
                return .commit
            }
        }
    }
    try await waitForTestEvent("microphone writer to encounter the five-second lock") {
        store.disk.waitingOnBusyDatabase(.mic)
    }
    #expect(try await writer.accept(second, channel: .mic, startUS: 1_000_000) == .accepted)
    // A busy catalog delays the backlog without dropping it.
    #expect(try await writer.accept(second, channel: .mic, startUS: 2_000_000) == .accepted)
    try await unlock.value
    _ = try await writer.waitForCheckpoint(.mic)
    #expect(try await writer.accept([31,32,33], channel: .mic, startUS: 3_000_000) == .accepted)
    let saved = try await writer.waitForClose(endUS: 3_000_125)
    #expect(saved.tracks[0].audioGaps == [AudioGap(span: Span(0,1_000_000)!, kind: .loss, reason: .databaseBusy)])
    #expect(try await store.samples(saved.id, channel: .mic, range: Span(1_000_000,3_000_000)!) == second + second)
    #expect(try await store.samples(saved.id, channel: .mic, range: Span(3_000_000,3_000_125)!) == [31,32,33])
}

@Test(arguments: [false, true])
func wavImportRejectsDroppedBufferAndCloseExtendsLossUntilStopOrDeviceLoss(lost: Bool) async throws {
    let f = Fixture()
    defer { f.remove() }
    let gate = DispatchSemaphore(value: 0)
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal { gate.wait(); gate.signal() }
    }
    let writer = try await store.createRecording()
    _ = try await writer.accept([19,20,21], channel: .remote, startUS: 0)
    _ = try await writer.waitForCheckpoint(.remote)
    defer { gate.signal(); gate.signal() }
    let source = try #require(try await store.recording(writer.id).tracks[1].parts.first)
    let block = [Int16](repeating: 7, count: 24_000)
    for i in 0..<31 { _ = try await writer.accept(block, channel: .mic, startUS: Int64(i) * 1_000_000) }
    let refusal = try await withTestWatchdog("WAV import to reject the buffer while the writer is held") {
        do {
            _ = try await store.importWAV(source.file, into: writer, channel: .mic, startUS: 31_000_000)
            return Result<Void, Error>.success(())
        } catch { return .failure(error) }
    }
    #expect(throws: MeetingAudioError.unavailable) { try refusal.get() }
    if lost { _ = try await writer.sourceLost(.mic, atUS: 31_100_000) }
    gate.signal()
    gate.signal()
    let saved = try await writer.waitForClose(endUS: 32_000_000)
    let end: Int64 = lost ? 31_100_000 : 32_000_000
    var expected = [AudioGap(span: Span(31_000_000,end)!, kind: .loss, reason: .overflow)]
    if lost { expected.append(AudioGap(span: Span(end,32_000_000)!, kind: .loss)) }
    #expect(saved.tracks[0].audioGaps == expected)
    #expect((saved.positions[0].stop != nil) == lost && saved.outcome == .partial)
}

@Test func expiredPartKeepsAdmittingAudioAroundAnOverlap() async throws {
    let f = Fixture()
    defer { f.remove() }
    let gate = DispatchSemaphore(value: 0)
    let entered = AsyncStream<Void>.makeStream()
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { ch, point in
        if ch == .remote && point == .beforeSeal {
            entered.continuation.yield(())
            gate.wait()
            gate.signal()
        }
    }
    defer { gate.signal() }
    let writer = try await store.createRecording()
    _ = try await writer.accept(Array(repeating: 11, count: 12_000), channel: .remote, startUS: 0)
    try await withTestWatchdog("remote writer to enter beforeSeal") {
        for await _ in entered.stream { break }
    }
    try await clock.waitForArm(.part(.remote))
    clock.advance(by: .seconds(4))
    try await withTestWatchdog("overlap to return while the remote part is held") {
        try await writer.recordMacOverlapLoss(Span(0,125)!)
    }
    #expect(try await writer.accept([12,13,14], channel: .remote, startUS: 500_000) == .accepted)
    gate.signal()
    try await waitForTestEvent("remote audio after the expired write to reach disk") {
        try await writer.waitForCheckpoint(.remote) == 500_125
    }
    #expect(try await writer.accept([31,32,33], channel: .remote, startUS: 500_125) == .accepted)
    let saved = try await writer.waitForClose(endUS: 500_250)
    #expect(saved.tracks[1].audioGaps == [AudioGap(span: Span(0,125)!, kind: .loss)])
    #expect(try await store.samples(saved.id, channel: .remote, range: Span(500_000,500_250)!) == [12,13,14,31,32,33])
}

@Test(arguments: [true, false])
func deferredOverlapAcrossQuarantinedPartReplaysForLiveWriterAndRecovery(reopen: Bool) async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    let expected = [AudioGap(span: Span(125,250)!, kind: .loss),
                    AudioGap(span: Span(250,500)!, kind: .loss, reason: .databaseBusy)]
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock(), databaseClock: SuspendingClock())
        let writer = try await store.createRecording()
        _ = try await writer.accept([11,12,13,14,15,16], channel: .remote, startUS: 0)
        #expect(try await writer.waitForCheckpoint(.remote) == 250)
        id = writer.id
        let other = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
        let locked = AsyncStream<Void>.makeStream()
        let unlock = DispatchSemaphore(value: 0)
        let transaction = Task {
            try await other.writeWithoutTransaction { db in
                try db.inTransaction(.immediate) {
                    locked.continuation.yield(())
                    unlock.wait()
                    return .commit
                }
            }
        }
        defer { unlock.signal() }
        try await withTestWatchdog("second connection to acquire the database") {
            for await _ in locked.stream { break }
        }
        _ = try await writer.accept([21,22,23,24,25,26], channel: .remote, startUS: 250)
        #expect(try await writer.waitForCheckpoint(.remote) == 250)
        let meeting = writer.directory
        try await waitForTestEvent("busy part to reach quarantine") {
            FileManager.default.fileExists(atPath: meeting.appending(path: "Quarantine/remote-250-500-loss-databaseBusy").path)
        }
        try await withTestWatchdog("overlap checkpoint while SQLite is held") {
            try await writer.recordMacOverlapLoss(Span(125,375)!)
        }
        try await waitForTestEvent("overlap to be deferred before unlocking SQLite") {
            FileManager.default.fileExists(atPath: meeting.appending(path: "PendingGaps/remote-125-375-overlap-none").path)
        }
        unlock.signal()
        try await transaction.value
        if !reopen {
            #expect(try await writer.accept([31,32,33], channel: .remote, startUS: 500) == .accepted)
            #expect(try await writer.waitForClose(endUS: 625).tracks[1].audioGaps == expected)
            #expect(try await store.samples(writer.id, channel: .remote, range: Span(500,625)!) == [31,32,33])
        }
    }
    // An unfinished write can outlive the lexical scope owning the recording.
    let lease = try FileHandle(forReadingFrom: f.root.appending(path: "meetings.lock"))
    defer { try? lease.close() }
    try await waitForTestEvent("previous writer to release the catalog") {
        if flock(lease.fileDescriptor, LOCK_EX | LOCK_NB) == 0 {
            flock(lease.fileDescriptor, LOCK_UN)
            return true
        }
        guard errno == EWOULDBLOCK else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return false
    }
    let recovered = try await MeetingStore.open(in: f.dir)
    #expect(try await recovered.recording(id).tracks[1].audioGaps == expected)
    #expect(try await recovered.samples(id, channel: .remote, range: Span(125,250)!) == [14,15,16])
}

@Test func sourceLossRetiresLateWriterBeforeStop() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let entered = AsyncStream<Void>.makeStream()
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { channel, point in
        if channel == .mic && point == .beforeSeal {
            entered.continuation.yield(())
            release.wait()
        }
    }
    let recorder = try await store.createRecording()
    _ = try await recorder.accept([11, 12, 13], channel: .mic, startUS: 0)
    _ = try await recorder.recordGap(Span(125, 250)!, channel: .mic, kind: .loss, reason: .noPackets)
    try await withTestWatchdog("microphone part to reach the seal barrier") {
        for await _ in entered.stream { break }
    }
    let stop = try await recorder.sourceLost(.mic, atUS: 375)
    try await clock.waitForArm(.part(.mic))
    clock.advance(by: .seconds(4))
    try await waitForTestEvent("source loss stop to commit while the writer is held") {
        try await store.recording(recorder.id).positions.first?.stop == stop
    }

    let expected = [AudioGap(span: Span(0, 125)!, kind: .loss, reason: .diskDelay),
                    AudioGap(span: Span(125, 375)!, kind: .loss, reason: .noPackets)]
    release.signal()
    let quarantine = store.disk.folder(recorder.id).appending(path: "Quarantine")
    try await waitForTestEvent("retired microphone part to reach quarantine before Stop") {
        (try? FileManager.default.contentsOfDirectory(atPath: quarantine.path).count) == 1
    }
    let active = try await store.recording(recorder.id)
    let saved = try await recorder.waitForClose(endUS: 375)
    #expect(active.outcome == .recording)
    #expect(saved.outcome == .partial)
    for recording in [active, saved] {
        #expect(recording.tracks.first?.parts.isEmpty == true)
        #expect(recording.tracks.first?.audioGaps == expected)
        #expect(recording.positions.first?.confirmedUS == 375)
        #expect(recording.positions.first?.stop == stop)
    }
}

@Test func writerFailureBeforeSourceLossKeepsOriginalStop() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock()) { ch, point in
        if ch == .mic && point == .beforeSeal { throw POSIXError(.EIO) }
    }
    let recorder = try await store.createRecording()
    _ = try await recorder.accept([11, 12, 13], channel: .mic, startUS: 0)
    #expect(try await recorder.waitForCheckpoint(.mic) == 0)
    try await waitForTestEvent("disk error to persist its own admission stop") {
        try await store.recording(recorder.id).positions.first?.stop != nil
    }
    let before = try await store.recording(recorder.id)
    let stop = try #require(before.positions.first?.stop)
    #expect(stop.confirmedUS == 0 && stop.notifiedUS == 125 && stop.stoppedUS == 125)
    #expect(try await recorder.sourceLost(.mic, atUS: 375) == stop)
    let after = try await store.recording(recorder.id)
    #expect(after.positions.first?.stop == stop && after.positions.first?.confirmedUS == 0)
    #expect(after.tracks.first?.audioGaps.isEmpty == true && after.tracks.first?.parts.isEmpty == true)
    let saved = try await recorder.waitForClose(endUS: 375)
    #expect(saved.outcome == .partial && saved.positions.first?.stop == stop)
    #expect(saved.tracks.first?.audioGaps == [AudioGap(span: Span(0, 375)!, kind: .loss)])
}

@Test func closePersistsSourceStopIfItsSeparateWriteWasAlsoBusy() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { ch, point in
        if ch == .mic && point == .beforeSeal {
            release.wait()
            throw POSIXError(.EIO)
        }
    }
    let recorder = try await store.createRecording()
    _ = try await recorder.accept([1, 2, 3], channel: .mic, startUS: 0)
    _ = try await recorder.recordGap(Span(125, 250)!, channel: .mic, kind: .loss, reason: .noPackets)
    let stop = try await recorder.sourceLost(.mic, atUS: 375)
    var config = Configuration()
    config.allowsUnsafeTransactions = true
    let holder = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path, configuration: config)
    try await holder.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }
    release.signal()
    try await clock.waitForArm(.database(.mic))
    clock.advance(by: .seconds(3))
    try await clock.waitForArm(.database(nil))
    clock.advance(by: .seconds(3))
    // The snapshot joins the catalog queue behind the failed metadata write.
    let active = try await store.recording(recorder.id)
    #expect(active.positions.first?.stop == nil && active.positions.first?.confirmedUS == 0)
    let markers = store.disk.folder(recorder.id).appending(path: "PendingGaps")
    #expect(try FileManager.default.contentsOfDirectory(atPath: markers.path).sorted() ==
            ["mic-0-125-loss-none", "mic-125-375-loss-noPackets"])
    try holder.close()
    let saved = try await recorder.waitForClose(endUS: 375)
    #expect(saved.positions.first?.stop == stop && saved.outcome == .partial)
    #expect(saved.tracks.first?.audioGaps == [AudioGap(span: Span(0, 125)!, kind: .loss),
                                             AudioGap(span: Span(125, 375)!, kind: .loss, reason: .noPackets)])
    #expect(try FileManager.default.contentsOfDirectory(atPath: markers.path).isEmpty)
}

@Test func sourceRetirementKeepsQueuedOverlapThroughStop() async throws {
    let f = Fixture()
    defer { f.remove() }
    let clock = TestRecordingClock()
    let seals = OSAllocatedUnfairLock(initialState: 0)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: clock) { channel, point in
        if channel == .remote && point == .beforeSeal {
            seals.withLock { $0 += 1 }
            release.wait()
        }
    }
    let writer = try await store.createRecording()
    _ = try await writer.accept([11, 12, 13], channel: .remote, startUS: 0)
    let prefix = Task { try await writer.waitForCheckpoint(.remote) }
    try await clock.waitForArm(.part(.remote))
    release.signal()
    #expect(try await prefix.value == 125)
    _ = try await writer.accept([Int16](repeating: 21, count: 12_000), channel: .remote, startUS: 125)
    try await waitForTestEvent("remote writer to reach the seal barrier") { seals.withLock { $0 == 2 } }
    try await clock.waitForArm(.part(.remote), count: 2)
    let overlap = Span(41, 83)!
    let mark = Task { try await writer.recordMacOverlapLoss(overlap) }
    try await clock.waitForArm(.checkpoint(.remote), count: 2)
    let gap = Task { try await writer.recordGap(Span(500_125, 500_250)!, channel: .remote, kind: .loss, reason: .noPackets) }
    try await clock.waitForArm(.checkpoint(.remote), count: 3)
    let stop = try await writer.sourceLost(.remote, atUS: 500_375)
    clock.advance(by: .seconds(4))
    try await waitForTestEvent("remote stop to commit before releasing the part") {
        try await store.recording(writer.id).positions.first { $0.channel == .remote }?.stop == stop
    }
    release.signal()
    try await mark.value
    _ = try await gap.value
    let quarantine = writer.directory.appending(path: "Quarantine")
    try await waitForTestEvent("late remote part to reach quarantine before Stop") {
        (try? FileManager.default.contentsOfDirectory(atPath: quarantine.path).count) == 1
    }
    let saved = try await writer.waitForClose(endUS: 500_375)
    try await store.close()
    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: clock)
    for meeting in [saved, try await reopened.recording(writer.id)] {
        #expect(meeting.outcome == .partial)
        #expect(meeting.positions.first { $0.channel == .remote }?.stop == stop)
        #expect(meeting.tracks.first { $0.channel == .remote }?.audioGaps == [
            AudioGap(span: overlap, kind: .loss),
            AudioGap(span: Span(125, 500_125)!, kind: .loss, reason: .diskDelay),
            AudioGap(span: Span(500_125, 500_375)!, kind: .loss, reason: .noPackets)])
    }
    try await reopened.close()
}

@Test func deviceMigrationKeepsTheV11MeetingAndItsPreMigrationCopy() async throws {
    let seed = Fixture(), f = Fixture()
    defer { seed.remove(); f.remove() }
    let store = try await MeetingStore.open(in: seed.dir)
    try await store.close()
    let fm = FileManager.default
    let backups = try fm.contentsOfDirectory(at: seed.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let v11 = try #require(backups.first { $0.lastPathComponent.hasPrefix("before-12-") })
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true)
    let path = f.root.appending(path: "recordings.sqlite")
    try fm.copyItem(at: v11, to: path)
    let meeting = UUID().uuidString
    let previous = try DatabaseQueue(path: path.path)
    try await previous.write { db in
        try db.execute(sql: "INSERT INTO meetings VALUES (?, 'saved')", arguments: [meeting])
    }
    try previous.close()

    let migrated = try await MeetingStore.open(in: f.dir)
    let copies = try fm.contentsOfDirectory(at: f.root.appending(path: "Backups"), includingPropertiesForKeys: nil)
    let copyURL = try #require(copies.first { $0.lastPathComponent.hasPrefix("before-12-") })
    let copy = try DatabaseQueue(path: copyURL.path)
    let v12 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-13-") }).path)
    let v13 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-14-") }).path)
    let v14 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-15-") }).path)
    let v15 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-16-") }).path)
    let v16 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-17-") }).path)
    let v17 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-18-") }).path)
    let v23 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-24-") }).path)
    let v24 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-25-") }).path)
    let v25 = try DatabaseQueue(path: #require(copies.first { $0.lastPathComponent.hasPrefix("before-26-") }).path)
    for (queue, version) in [(copy, 11), (v12, 12), (v13, 13), (v14, 14), (v15, 15), (v16, 16), (v17, 17), (v23, 23), (v24, 24), (v25, 25), (migrated.disk.db, 26)] {
        try await queue.read { db throws -> Void in
            #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == version)
            #expect(try String.fetchOne(db, sql: "SELECT outcome FROM meetings WHERE id=?", arguments: [meeting]) == "saved")
            #expect(try db.tableExists("deletedMeetings") == (version >= 16))
            #expect(try db.tableExists("cutPieces") == (version >= 19))
            #expect(try db.tableExists("voiceFingerprints") == (version >= 20 && queue === migrated.disk.db))
            #expect(try db.tableExists("voiceNames") == (version >= 21))
            #expect(try db.tableExists("voiceRejections") == (version >= 22))
            #expect(try db.tableExists("packedAudio") == (version >= 24))
            #expect(try db.tableExists("splitJournal") == (version >= 18))
            #expect(try db.tableExists("recordingJoins") == (version >= 17))
            #expect(try db.tableExists("meetingDevices") == (version >= 12))
            #expect(try db.tableExists("echoParts") == (version >= 14))
            #expect(try db.columns(in: "people").contains { $0.name == "externalID" } == (version >= 15))
            #expect(try db.columns(in: "assignments").contains { $0.name == "editedAt" } == (version >= 25))
            if version >= 22 {
                #expect(try db.columns(in: "voiceRejections").contains { $0.name == "editedAt" } == (version >= 25))
            }
            #expect(try db.tableExists("meetingTimeline") == (version >= 26))
            #expect(try db.tableExists("cut_packedAudio") == (version >= 26))
        }
    }
    #expect(try await migrated.disk.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM meetingDevices") } == 0)
    try copy.close()
    try v12.close()
    try v13.close()
    try v14.close()
    try v15.close()
    try v16.close()
    try v17.close()
    try v23.close()
    try v24.close()
    try v25.close()
    try await migrated.close()
}

/// Leaves both recordings `recording` with one registered part per track, as after a power loss.
private func interruptTwoRecordings(_ f: Fixture) async throws -> (intact: UUID, damaged: UUID) {
    weak var leakedDisk: MeetingDatabase?
    let ids: (intact: UUID, damaged: UUID)
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        leakedDisk = store.disk
        let intact = try await store.createRecording()
        let damaged = try await store.createRecording()
        for (writer, sample) in [(intact, Int16(10)), (damaged, 40)] {
            for ch in [Channel.mic, .remote] {
                _ = try await writer.accept([sample, sample + 1, sample + 2], channel: ch, startUS: 0)
                #expect(try await writer.waitForCheckpoint(ch) == 125)
            }
        }
        try await waitForTestEvent("both interrupted recordings to register their parts") {
            for id in [intact.id, damaged.id] {
                if try await store.recording(id).tracks.contains(where: { $0.parts.isEmpty }) { return false }
            }
            return true
        }
        ids = (intact.id, damaged.id)
    }
    try await waitForTestEvent("interrupted store to release its database") {
        leakedDisk == nil
    }
    return ids
}

private func expectNewRecordingSaves(_ store: MeetingStore) async throws {
    let writer = try await store.createRecording()
    for ch in [Channel.mic, .remote] { _ = try await writer.accept([7, 8, 9], channel: ch, startUS: 0) }
    #expect(try await writer.waitForClose(endUS: 125).outcome == .saved)
    #expect(try await store.samples(writer.id, channel: .remote, range: Span(0, 125)!) == [7, 8, 9])
}

@Test func interruptedRecordingWithoutItsFolderStillOpensTheLibrary() async throws {
    let f = Fixture()
    defer { f.remove() }
    let (intact, damaged) = try await interruptTwoRecordings(f)
    let fm = FileManager.default
    let folder = f.root.appending(path: "Meetings").appending(path: damaged.uuidString)
    try fm.removeItem(at: folder)

    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    let recovered = Dictionary(uniqueKeysWithValues: reopened.takeRecoveredRecordings().map { ($0.id, $0) })
    #expect(Set(recovered.keys) == [intact, damaged])
    let full = try #require(recovered[intact])
    #expect(full.outcome == .partial && full.tracks.allSatisfy { $0.parts.count == 1 })
    for ch in [Channel.mic, .remote] {
        #expect(try await reopened.samples(intact, channel: ch, range: Span(0, 125)!) == [10, 11, 12])
    }
    // No new files: the catalog keeps its rows, recovery creates nothing on disk.
    let empty = try #require(recovered[damaged])
    #expect(empty.outcome == .partial && empty.tracks.allSatisfy { $0.parts.count == 1 })
    #expect(!fm.fileExists(atPath: folder.path))
    // Processing reads silence and keeps the part rows in case the folder returns.
    #expect(try await reopened.samples(damaged, channel: .mic, range: Span(0, 125)!) == [0, 0, 0])
    #expect(try await reopened.recording(damaged).tracks.allSatisfy { $0.parts.count == 1 && $0.audioGaps.isEmpty })
    try await expectNewRecordingSaves(reopened)
    try await reopened.close()
    let again = try await MeetingStore.open(in: f.dir)
    #expect(again.takeRecoveredRecordings().isEmpty)
    #expect(try await again.recording(damaged).tracks.allSatisfy { $0.parts.count == 1 })
    try await again.close()
}

@Test func interruptedRecordingWithUnreadableFolderIsSkippedAndKept() async throws {
    let f = Fixture()
    let fm = FileManager.default
    let (intact, damaged) = try await interruptTwoRecordings(f)
    let folder = f.root.appending(path: "Meetings").appending(path: damaged.uuidString)
    let before = try fm.subpathsOfDirectory(atPath: folder.path).sorted()
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
    defer {
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        f.remove()
    }

    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    #expect(reopened.takeRecoveredRecordings().map(\.id) == [intact])
    #expect(try await reopened.closedMeetingIDs() == [intact])
    let kept = try await reopened.recording(damaged)
    #expect(kept.outcome == .recording && kept.tracks.allSatisfy { $0.parts.count == 1 })
    try await expectNewRecordingSaves(reopened)
    try await reopened.close()

    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    #expect(try fm.subpathsOfDirectory(atPath: folder.path).sorted() == before)
    // Once the folder reads again, the next open recovers the audio from before the crash.
    let again = try await MeetingStore.open(in: f.dir)
    let recovered = try #require(again.takeRecoveredRecordings().only)
    #expect(recovered.id == damaged && recovered.outcome == .partial)
    #expect(try await again.samples(damaged, channel: .mic, range: Span(0, 125)!) == [40, 41, 42])
    try await again.close()
}

@Test func databaseErrorDuringRecoveryStillClosesTheLibrary() async throws {
    let f = Fixture()
    defer { f.remove() }
    let (intact, damaged) = try await interruptTwoRecordings(f)
    let path = f.root.appending(path: "recordings.sqlite").path
    do {
        let queue = try DatabaseQueue(path: path)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER abort_recovery BEFORE UPDATE OF outcome ON meetings
                BEGIN SELECT RAISE(ABORT, 'synthetic database failure'); END;
                """)
        }
        try queue.close()
    }
    await #expect(throws: MeetingAudioError.unavailable) {
        try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    }

    do {
        let queue = try DatabaseQueue(path: path)
        try await queue.write { try $0.execute(sql: "DROP TRIGGER abort_recovery") }
        try queue.close()
    }
    let reopened = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
    #expect(Set(reopened.takeRecoveredRecordings().map(\.id)) == [intact, damaged])
    try await reopened.close()
}

@Test func catalogIntegrityErrorDuringRecoveryStillClosesTheLibrary() async throws {
    let f = Fixture()
    defer { f.remove() }
    let id: UUID
    do {
        let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())
        id = try await store.createRecording().id
    }
    let queue = try DatabaseQueue(path: f.root.appending(path: "recordings.sqlite").path)
    try await queue.write { try $0.execute(sql: "DELETE FROM tracks WHERE meeting=? AND channel='remote'", arguments: [id.uuidString]) }
    try queue.close()
    await #expect(throws: MeetingAudioError.unavailable) { try await MeetingStore.open(in: f.dir) }
}

@Test func sealingCannotOverwriteAudioWithoutMatchingRepairDigest() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = try PartFile.seal(samples: [1, 2], channel: .mic, number: 0, start: 0,
                                  directory: folder, probe: { _, _ in })
    #expect(throws: MeetingAudioError.unavailable) {
        try PartFile.seal(samples: [3, 4], channel: .mic, number: 0, start: 0,
                          directory: folder, probe: { _, _ in })
    }
    #expect(throws: MeetingAudioError.invalidWAV) {
        try PartFile.seal(samples: [3, 4], channel: .mic, number: 0, start: 0,
                          directory: folder, repairing: saved.sha256, probe: { _, _ in })
    }
    #expect(try PartFile.inspect(saved.file, channel: .mic).sha256 == saved.sha256)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [saved.file.lastPathComponent])
}

@Test func recordingSpeakerBaselineReadsPeopleAndVisibleRunVoiceNames() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())

    let writer = try await store.createRecording()
    _ = try await writer.accept([100, -200, 300], channel: .remote, startUS: 0)
    _ = try await writer.waitForClose(endUS: 125)
    let recordingID = writer.id

    let run1 = try await store.analysisRun(for: recordingID)
    let mayaID = UUID().uuidString
    let samID = UUID().uuidString
    let trialOnlyID = UUID().uuidString
    let publishedTrialID = UUID().uuidString
    let unpublishedTrialRunID = UUID().uuidString
    let publishedTrialRunID = UUID().uuidString

    try await store.disk.db.write { db in
        try db.execute(sql: """
            INSERT INTO people(id, meeting, name, externalID) VALUES (?, ?, ?, ?);
            INSERT INTO people(id, meeting, name, externalID) VALUES (?, ?, ?, NULL);
            INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 1, ?);
            INSERT INTO runs(id, meeting, stoppedAt, status, kind, mode, publication)
            VALUES (?, ?, 1, 'complete', 'trial', 'offline', NULL);
            INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?);
            """, arguments: [
                UUID().uuidString, recordingID.uuidString, "Maya Sato", mayaID,
                UUID().uuidString, recordingID.uuidString, "Unlinked Guest",
                run1.key.runID.uuidString, samID,
                unpublishedTrialRunID, recordingID.uuidString,
                unpublishedTrialRunID, trialOnlyID
            ])
    }

    let firstBaseline = try await store.recordingSpeakerBaseline(for: recordingID)
    #expect(firstBaseline.names == [mayaID: "Maya Sato"])
    #expect(firstBaseline.voiceNameIDs == [samID])

    // Publishing a newer run supersedes publication = 1; visibleRuns must only return the latest published run.
    try await store.disk.db.write { db in
        try db.execute(sql: """
            INSERT INTO runs(id, meeting, stoppedAt, status, kind, mode, publication)
            VALUES (?, ?, 2, 'complete', 'trial', 'offline', 2);
            INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 3, ?);
            """, arguments: [
                publishedTrialRunID, recordingID.uuidString,
                publishedTrialRunID, publishedTrialID
            ])
    }

    let updatedBaseline = try await store.recordingSpeakerBaseline(for: recordingID)
    #expect(updatedBaseline.names == [mayaID: "Maya Sato"])
    #expect(updatedBaseline.voiceNameIDs == [publishedTrialID])

    // An absent recording cleanly returns an empty baseline without throwing.
    let absentBaseline = try await store.recordingSpeakerBaseline(for: UUID())
    #expect(absentBaseline.names.isEmpty)
    #expect(absentBaseline.voiceNameIDs.isEmpty)
    try await store.close()
}

@Test func matchesLegacyV24RecordingFingerprintsDistinguishesSchemaUpgradeFromChangedRecording() async throws {
    let f = Fixture()
    defer { f.remove() }
    let store = try await MeetingStore.open(in: f.dir, deadlineClock: TestRecordingClock())

    let writer = try await store.createRecording()
    _ = try await writer.accept([100, -200, 300], channel: .remote, startUS: 0)
    _ = try await writer.waitForClose(endUS: 125)
    let recordingID = writer.id

    let run = try await store.analysisRun(for: recordingID)
    let mayaID = UUID().uuidString
    let samID = UUID().uuidString
    try await store.disk.db.write { db in
        try db.execute(sql: """
            UPDATE runs SET status = 'complete', nextStep = 5 WHERE id = ?;
            INSERT INTO people(id, meeting, name, externalID) VALUES ('p1', ?, 'Maya Sato', ?);
            INSERT INTO assignments(id, run, voice, turn, person, transferred, editedAt, writer)
            VALUES (1, ?, 1, NULL, 'p1', 0, 12345, 'mac-a');
            INSERT INTO voiceNames(run, voice, externalID) VALUES (?, 2, ?);
            """, arguments: [
                run.key.runID.uuidString,
                recordingID.uuidString, mayaID,
                run.key.runID.uuidString,
                run.key.runID.uuidString, samID
            ])
    }

    let snapshot = try await store.exportSyncRecording(recordingID)
    let modernFP = try await store.recordingFingerprints(for: snapshot)
    let legacyFP = try await store.disk.db.read { db in
        try MeetingDatabase.legacyV24Fingerprints(for: snapshot, in: db)
    }

    // Modern v26 hashes include meetingTimeline, voiceFingerprints, and assignment edit stamps, so they differ from v24.
    #expect(modernFP.contentSHA256 != legacyFP.contentSHA256)
    #expect(modernFP.assignmentsSHA256 != legacyFP.assignmentsSHA256)

    // Matching the same snapshot against its v24 hashes succeeds even if voiceFingerprints are added later.
    #expect(try await store.matchesLegacyV24RecordingFingerprints(
        snapshot,
        contentSHA256: legacyFP.contentSHA256,
        assignmentsSHA256: legacyFP.assignmentsSHA256
    ))

    // Changing speaker assignments produces a genuine mismatch so crash-retry detection still fires.
    try await store.disk.db.write { db in
        try db.execute(sql: """
            INSERT INTO people(id, meeting, name, externalID) VALUES ('p2', ?, 'Owen Lee', ?);
            INSERT INTO assignments(id, run, voice, turn, person, transferred, editedAt, writer)
            VALUES (2, ?, 2, NULL, 'p2', 0, 12346, 'mac-a');
            """, arguments: [recordingID.uuidString, UUID().uuidString, run.key.runID.uuidString])
    }
    let changedSnapshot = try await store.exportSyncRecording(recordingID)
    #expect(!(try await store.matchesLegacyV24RecordingFingerprints(
        changedSnapshot,
        contentSHA256: legacyFP.contentSHA256,
        assignmentsSHA256: legacyFP.assignmentsSHA256
    )))
    try await store.close()
}
