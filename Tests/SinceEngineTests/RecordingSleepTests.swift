import Foundation
import os
import Testing
@testable import WhisprCapture
import WhisprCore
import WhisprMeetings

/// Suspend both consumers between reads without occupying a thread of the cooperative pool.
private actor SleepPolls {
    private var held = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var bothWaiting: Bool { waiters.count == 2 }

    func wait() async throws {
        if held { await withCheckedContinuation { waiters.append($0) } }
        try await Task.sleep(for: .milliseconds(4))
    }

    func release() {
        held = false
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private final class SleepInput: RecordingSource, @unchecked Sendable {
    struct Packet {
        let start: Int64
        let value: Float
        var latency: Int64 = 0
        var overflow = false
    }

    private let packets = OSAllocatedUnfairLock(initialState: [Packet]())

    private let latestEnd = OSAllocatedUnfairLock<Int64?>(initialState: nil)

    func enqueue(_ packet: Packet) {
        if !packet.overflow {
            let end = packet.start + 10_000 + packet.latency
            latestEnd.withLock { $0 = max($0 ?? end, end) }
        }
        packets.withLock { $0.append(packet) }
    }
    var latestPresentationEndUS: Int64? { latestEnd.withLock { $0 } }

    func accessCode(at elapsedUS: Int64) -> Int? { 0 }
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? { true }
    func routeChange() -> MacRebuildReason? { nil }
    func rebuild() async {}
    func finish() async throws {}
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        let ready = packets.withLock { queue in
            let due = queue.prefix { $0.start + 10_000 <= now }
            queue.removeFirst(due.count)
            return Array(due)
        }
        for packet in ready {
            if packet.overflow {
                pcm.noteOverflow(at: packet.start, until: packet.start + 10_000)
            } else {
                try [Float](repeating: packet.value, count: 240).withUnsafeBufferPointer {
                    try pcm.accept($0, channels: 1, start: packet.start, end: packet.start + 10_000,
                                   latency: packet.latency, clock: clock, access: access)
                }
            }
        }
        try pcm.present(through: now, clock: clock, access: access)
    }
}

@Suite(.serialized)
struct RecordingSleepTests {
    enum Scenario: CaseIterable {
        case returned, live, silentMac, silentMic, missingWake, staleWake, shortEdge, twoSeconds
        case overflow, approximateWake, paused
    }

    @Test(arguments: Scenario.allCases)
    func sleepRecordingPersistsBothTimelines(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
        let recorder = try await store.createRecording()
        let mic = SleepInput(), mac = SleepInput()
        let origin: Int64 = 10_000_000
        let slept: Int64 = 600_000_000
        let wake = origin + 20_000
        let fallback = [Scenario.missingWake, .staleWake, .approximateWake].contains(scenario)
        let lastPoll = scenario == .approximateWake ? wake : origin
        let now = OSAllocatedUnfairLock(initialState: RecordingTime.Sample(absoluteUS: origin, continuousUS: origin))
        let polls = SleepPolls()
        let time = RecordingTime(sample: {
            now.withLock { sample in
                let value = sample
                if value.absoluteUS == origin { sample = .init(absoluteUS: lastPoll, continuousUS: lastPoll) }
                return value
            }
        }, wakeUS: { scenario == .staleWake ? lastPoll : fallback ? nil : wake }, waitForNextRead: { try await polls.wait() })

        // Both packets already in the Mac presentation queue mature after the first poll.
        mac.enqueue(.init(start: origin - 20_000, value: 0.125, latency: 20_000))
        mac.enqueue(.init(start: origin - 10_000, value: 0.25, latency: 20_000))
        mic.enqueue(.init(start: origin, value: 0.125))
        if lastPoll == wake { mic.enqueue(.init(start: origin + 10_000, value: 0.25)) }
        let call = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
            mic: mic, mac: mac, time: time, observeDrainDeadline: { _, _ in
                if scenario == .approximateWake {
                    // Received after detection but still inside the final drain.
                    mic.enqueue(.init(start: wake + 520_000, value: 0.5))
                }
                now.withLock { $0 = .init(absoluteUS: $0.absoluteUS + 250_000, continuousUS: $0.continuousUS + 250_000) }
                Task { await polls.release() }
            })
        defer { Task { await polls.release() } }
        try await waitForTestEvent("both consumers to finish the last pre-sleep read") { await polls.bothWaiting }
        if lastPoll < wake {
            mic.enqueue(.init(start: origin + 10_000, value: 0.25, overflow: scenario == .overflow))
        }
        let afterWake: Int64
        switch scenario {
        case .silentMac: afterWake = 2_010_000
        case .silentMic, .missingWake, .staleWake: afterWake = 3_000_000
        case .twoSeconds: afterWake = 2_000_000
        case .approximateWake: afterWake = 530_000
        default: afterWake = 20_000
        }
        if scenario == .paused {
            now.withLock { $0 = .init(absoluteUS: wake, continuousUS: wake) }
            try await call.pause()
        }
        if [.returned, .live, .overflow].contains(scenario) {
            mic.enqueue(.init(start: wake + 10_000, value: 0.5))
            mac.enqueue(.init(start: wake + 10_000, value: 0.5))
        }
        if scenario == .silentMac {
            mic.enqueue(.init(start: wake + 1_990_000, value: 0.5))
            mic.enqueue(.init(start: wake + 2_000_000, value: 0.5))
        }
        if scenario == .approximateWake { mac.enqueue(.init(start: wake + 500_000, value: 0.5)) }
        now.withLock { $0 = .init(absoluteUS: wake + afterWake, continuousUS: wake + afterWake + slept) }
        if scenario == .paused { try await call.resume() }
        if scenario == .live {
            await polls.release()
            try await waitForTestEvent("both consumers to resume before Stop") {
                let progress = await call.snapshot()
                return progress.micLevel > 0.45 && progress.macLevel > 0.45 && progress.elapsedUS == 600_040_000
            }
        }
        let saved = try await withTestWatchdog("Stop to drain both devices after wake") { try await call.stop() }
        let boundary: Int64 = scenario == .approximateWake ? 530_000 : 20_000
        let expectedSleep = AudioGap(span: Span(boundary, boundary + slept)!, kind: .sleep)
        let micTrack = try #require(saved.tracks.first { $0.channel == .mic })
        let macTrack = try #require(saved.tracks.first { $0.channel == .remote })
        for track in saved.tracks {
            #expect(track.audioGaps.filter { $0.kind == .sleep } == (scenario == .paused ? [] : [expectedSleep]))
            if scenario != .overflow || track.channel != .mic {
                let marker = try await store.samples(saved.id, channel: track.channel, range: Span(10_000, 20_000)!)
                #expect(marker == Array(repeating: 8192, count: 240))
            }
        }
        let end = scenario == .paused ? 20_000 : 20_000 + slept + afterWake
        #expect(await call.snapshot().elapsedUS == end)
        switch scenario {
        case .silentMic, .missingWake, .staleWake, .twoSeconds:
            #expect(saved.outcome == .partial)
            #expect(micTrack.audioGaps.last == AudioGap(span: Span(20_000 + slept, end)!, kind: .loss, reason: .noPackets))
        case .shortEdge:
            #expect(saved.outcome == .saved)
            #expect(micTrack.audioGaps.last == AudioGap(span: Span(20_000 + slept, end)!, kind: .wakeEdge))
        case .silentMac:
            #expect(saved.outcome == .saved)
            #expect(macTrack.audioGaps.last == AudioGap(span: Span(20_000 + slept, end)!, kind: .macNoData))
        case .overflow:
            #expect(saved.outcome == .partial)
            #expect(micTrack.audioGaps == [
                AudioGap(span: Span(10_000, 20_000)!, kind: .loss, reason: .overflow),
                expectedSleep,
                AudioGap(span: Span(600_020_000, 600_030_000)!, kind: .wakeEdge)
            ])
        case .approximateWake:
            #expect(saved.outcome == .saved)
            #expect(micTrack.audioGaps.last == AudioGap(span: Span(boundary + slept, boundary + slept + 10_000)!, kind: .wakeEdge))
            let marker = try await store.samples(saved.id, channel: .remote, range: Span(boundary - 10_000, boundary)!)
            #expect(marker == Array(repeating: 16384, count: 240))
        case .returned, .live:
            for track in saved.tracks {
                let marker = try await store.samples(saved.id, channel: track.channel, range: Span(600_030_000, 600_040_000)!)
                #expect(marker == Array(repeating: 16384, count: 240))
            }
            #expect(saved.outcome == .saved)
        case .paused: #expect(saved.outcome == .saved)
        }
        try await store.close()
    }
}
