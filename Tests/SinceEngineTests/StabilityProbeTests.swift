import Foundation
import Testing
import os
@testable import SinceCapture
import SinceCore
import SinceMeetings

private final class JournalSource: RecordingSource, Sendable {
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    func accessCode(at elapsedUS: Int64) -> Int? { 0 }
    func otherOutputPlaying(at elapsedUS: Int64) -> Bool? { false }
    func routeChange() -> MacRebuildReason? { nil }
    func rebuild() async {}
    func finish() async {}
    func probeDevice() -> ProbeDeviceMetrics {
        ProbeDeviceMetrics(bufferFrames: 256, rate: 48_000, transport: 7, fingerprint: 19)
    }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        if fails { throw RecordingFailure.sourceLost }
        pcm.observedPacket?(now - 450)
    }
}

enum ActivityExit: CaseIterable { case stop, failure, cancel }

@Test(arguments: ActivityExit.allCases)
func callRecordingOwnsOneActivity(until exit: ActivityExit) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let lock = try RecordingLock.acquire(in: root)
    let counts = OSAllocatedUnfairLock(initialState: [0, 0])
    let began = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    #expect(counts.withLock { $0 } == [0, 0])
    let executor = TestBlockingExecutor("activity-exit")
    let start = Task(executorPreference: executor) {
        try await CallRecording.begin(recorder: recorder, lock: lock, mic: JournalSource(fails: exit == .failure),
            mac: JournalSource(fails: exit == .failure), leadUS: exit == .cancel ? 100_000 : 0, activity: {
                counts.withLock { $0[0] += 1 }
                began.continuation.yield(())
                if exit == .cancel { release.wait() }
                return RecordingActivity { counts.withLock { $0[1] += 1 } }
            })
    }
    try await withTestWatchdog("recording to acquire its activity") {
        for await _ in began.stream { break }
    }
    if exit == .cancel {
        start.cancel()
        release.signal()
        await #expect(throws: CancellationError.self) {
            try await withTestWatchdog("cancelled recording start to finish") { try await start.value }
        }
    } else {
        let session = try await start.value
        if exit == .failure {
            try await waitForTestEvent("recording failure to release activity") {
                counts.withLock { $0[1] > 0 }
            }
            #expect(counts.withLock { $0 } == [1, 1])
        } else {
            #expect(counts.withLock { $0 } == [1, 0])
            try await session.pause()
            #expect(counts.withLock { $0 } == [1, 0])
        }
        _ = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
        _ = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
    }
    #expect(counts.withLock { $0 } == [1, 1])
}

private func completeJournalRows(in file: URL) throws -> [[String: Int64]] {
    let bytes = try Data(contentsOf: file)
    guard let end = bytes.lastIndex(of: 10) else { return [] }
    return try bytes[..<end].split(separator: 10).map {
        try JSONDecoder().decode([String: Int64].self, from: $0)
    }
}

private func samplesWithBothSourcesGrowing(in rows: some Collection<[String: Int64]>) -> [[String: Int64]] {
    var previousMic: Int64 = 0
    var previousMac: Int64 = 0
    return rows.filter { row in
        guard let mic = row["micPackets"], let mac = row["macPackets"] else { return false }
        let grew = mic > previousMic && mac > previousMac
        previousMic = mic
        previousMac = mac
        return grew
    }
}

@Test func stabilityJournalRequiresIsolatedOptInAndSamplesBothConsumers() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "Since-Stability-" + UUID().uuidString)
    let root = folder.appending(path: EngineDirectory.rootName)
    defer { try? FileManager.default.removeItem(at: folder) }
    let enabled = ["SINCE_STABILITY_PROBE": "1"]
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let file = folder.appending(path: recorder.id.uuidString + ".jsonl")
    #expect(try StabilityJournal.directory(for: root, allowedRoot: root, environment: [:]) == nil)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(throws: CocoaError.self) {
        try StabilityJournal.directory(for: EngineDirectory.standardRoot, allowedRoot: EngineDirectory.standardRoot, environment: ["SINCE_STABILITY_PROBE": "1"])
    }
    #expect(throws: CocoaError.self) { try StabilityJournal.directory(for: root, allowedRoot: nil, environment: enabled) }
    #expect(throws: CocoaError.self) { try StabilityJournal.directory(for: root, allowedRoot: folder, environment: enabled) }
    let directory = try #require(try StabilityJournal.directory(for: root, allowedRoot: root, environment: enabled))
    let journal = try StabilityJournal.open(in: directory, meeting: recorder.id)
    let session = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: JournalSource(), mac: JournalSource(), probe: journal)
    try await waitForTestEvent("three journal samples with packets from both sources") {
        try samplesWithBothSourcesGrowing(in: completeJournalRows(in: file)).count >= 3
    }
    _ = try await withTestWatchdog("recording Stop to finish") { try await session.stop() }
    try await waitForTestEvent("journal stop row") {
        let bytes = try Data(contentsOf: file)
        guard bytes.last == 10, let last = bytes.split(separator: 10).last else { return false }
        return try JSONDecoder().decode([String: Int64].self, from: last)["stopUS"] != nil
    }
    let rows = try Data(contentsOf: file).split(separator: 10).map {
        try JSONDecoder().decode([String: Int64].self, from: $0)
    }
    #expect(rows.last?["stopUS"] != nil)
    #expect((rows.last?["worstWriteUS"] ?? -1) > 0)
    let ticks = rows.dropLast()
    try #require(ticks.count >= 3)
    let fields: Set<String> = ["hostUS", "originUS", "absoluteUS", "continuousUS", "wakeUS", "micPackets", "macPackets",
        "micPacketUS", "macPacketUS", "micBufferFrames", "macBufferFrames", "worstWriteUS", "micReadLagUS",
        "macReadLagUS", "micRate", "micTransport", "micFingerprint"]
    for row in ticks {
        #expect(Set(row.keys) == fields)
        #expect(row["micBufferFrames"] == 256 && row["macBufferFrames"] == 256)
        #expect(row["micRate"] == 48_000 && row["micTransport"] == 7 && row["micFingerprint"] == 19)
    }
    for (a, b) in zip(ticks, ticks.dropFirst()) {
        #expect(b["absoluteUS"]! - a["absoluteUS"]! >= 900_000)
        for prefix in ["mic", "mac"] {
            #expect(b[prefix + "Packets"]! >= a[prefix + "Packets"]!)
        }
    }
    let growing = samplesWithBothSourcesGrowing(in: ticks)
    try #require(growing.count >= 3)
    for row in growing {
        for prefix in ["mic", "mac"] {
            #expect(row[prefix + "PacketUS"]! > 0 && row[prefix + "ReadLagUS"]! >= 450)
        }
    }
    for (a, b) in zip(growing, growing.dropFirst()) {
        for prefix in ["mic", "mac"] {
            #expect(b[prefix + "Packets"]! > a[prefix + "Packets"]!)
        }
    }
    let firstBytes = try Data(contentsOf: file)
    let next = try await store.createRecording()
    let nextProbe = try StabilityJournal.open(in: directory, meeting: next.id)
    let retry = try await CallRecording.begin(recorder: next, lock: RecordingLock.acquire(in: root),
        mic: JournalSource(), mac: JournalSource(), probe: nextProbe)
    _ = try await withTestWatchdog("recording Stop to finish") { try await retry.stop() }
    #expect(try Data(contentsOf: file) == firstBytes)
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: next.id.uuidString + ".jsonl").path))

}

@Test func abandoningTheRecordingReleasesActivityAndSavesMeeting() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let recorder = try await store.createRecording()
    let ended = OSAllocatedUnfairLock(initialState: 0)
    var session: CallRecording? = try await CallRecording.begin(recorder: recorder, lock: RecordingLock.acquire(in: root),
        mic: JournalSource(), mac: JournalSource(), activity: { RecordingActivity { ended.withLock { $0 += 1 } } })
    #expect(session?.id == recorder.id && ended.withLock { $0 } == 0)
    session = nil
    try await waitForTestEvent("abandoned recording to be saved") {
        try await store.recording(recorder.id).outcome != .recording
    }
    #expect(ended.withLock { $0 } == 1)
    #expect(try await store.recording(recorder.id).outcome != .recording)
}
