#if DEBUG
import Darwin
import Foundation
import GRDB
import os
import Testing
import WhisprCore
@testable import WhisprCapture
@testable import WhisprMeetings

/// A test drives one capture consumer at a time on a synthetic presentation clock.
private final class RoutedSource: RecordingSource, @unchecked Sendable {
    private let audio: SyntheticRecordingSource
    var meetingDeviceID: UInt32?
    var reason: MacRebuildReason?
    init(_ channel: Channel) {
        audio = SyntheticRecordingSource(channel, .silence)
        meetingDeviceID = channel == .mic ? 1 : 2
    }
    func meetingDevice() -> MeetingDevice? {
        switch meetingDeviceID {
        case 1: MeetingDevice(name: "Fixture microphone", connection: .usb, latencyUS: 1_500)
        case 2: MeetingDevice(name: "Fixture speaker", connection: .builtIn, latencyUS: 2_000)
        case 3: MeetingDevice(name: "Fixture speaker", connection: .bluetooth, latencyUS: 350_000)
        default: nil
        }
    }
    func routeChange() -> MacRebuildReason? {
        defer { reason = nil }
        return reason
    }
    func rebuild() async {}
    func finish() async {}
    func accessCode(at elapsedUS: Int64) -> Int? { 0 }
    func read(_ pcm: CapturePCM, clock: CaptureClock, access: CaptureClock?, now: Int64) throws {
        try audio.read(pcm, clock: clock, access: access, now: now)
    }
}

@Test(arguments: [false, true])
func recordingPersistsPhysicalDevicesAcrossRebuildsAndSurvivesMetadataFailure(rejectWrites: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    if rejectWrites {
        try await store.disk.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectDevice BEFORE INSERT ON meetingDevices
                BEGIN SELECT RAISE(FAIL, 'fixture'); END
                """)
        }
    }
    let recorder = try await store.createRecording()
    var clock = try CaptureClock(startUS: 9_000_000)
    let output = RoutedSource(.remote)
    let mic = try RecordingTrack(channel: .mic, recorder: recorder, source: RoutedSource(.mic), clock: clock)
    let mac = try RecordingTrack(channel: .remote, recorder: recorder, source: output, clock: clock)
    for elapsed in stride(from: Int64(0), through: 500_000, by: 50_000) {
        let now = clock.origin + elapsed
        switch elapsed {
        case 50_000: output.reason = .sampleRate
        case 100_000:
            try clock.pause(at: now)
        case 150_000:
            output.meetingDeviceID = 3
            output.reason = .defaultOutput
        case 200_000:
            output.meetingDeviceID = 2
            output.reason = .defaultOutput
        case 250_000:
            try clock.resume(at: now)
        case 400_000:
            output.meetingDeviceID = 3
            output.reason = .defaultOutput
        default: break
        }
        _ = try await mic.step(clock: clock, now: now)
        _ = try await mac.step(clock: clock, now: now)
    }
    let saved = try await recorder.waitForClose(endUS: 350_000)
    #expect(saved.outcome == .saved)
    let span = try #require(Span(0, 350_000))
    let samples = try await store.samples(saved.id, channel: .mic, range: span)
    #expect(samples.count == 8_400 && samples.allSatisfy { $0 == 8192 })

    let rows = try await store.disk.db.read { db in
        try String.fetchAll(db, sql: """
            SELECT role || ':' || startUS || ':' || name || ':' || connection || ':' || latencyUS
            FROM meetingDevices WHERE meeting=? ORDER BY role,startUS,rowid
            """, arguments: [saved.id.uuidString])
    }
    let expected = [
        "microphone:0:Fixture microphone:usb:1500",
        "output:0:Fixture speaker:builtIn:2000",
        "output:100000:Fixture speaker:bluetooth:350000",
        "output:100000:Fixture speaker:builtIn:2000",
        "output:250000:Fixture speaker:bluetooth:350000"
    ]
    #expect(rows == (rejectWrites ? [] : expected))
    try await store.close()
}
@Test func recordingWithoutDevicesReleasesCatalogImmediatelyWithoutDuplicatingLease() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = TestRecordingClock()
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: clock)
    let recording = try await store.createRecording()
    _ = try await recording.waitForClose(endUS: 0)
    try await store.close()
    let reopened = try await MeetingStore.open(in: LocalCallsDirectory(root: root), deadlineClock: TestRecordingClock())
    try await reopened.close()
    #expect(clock.earliestElapsedDeadline == nil)
}
@Test func deviceWriterConnectionUsesFullSynchronization() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try await MeetingStore.open(in: TestCatalog.directory(at: root), deadlineClock: TestRecordingClock())
    let catalog = try MeetingDeviceWriter.openCatalog(in: root)
    let modes = try await catalog.read { db in
        try ["synchronous", "fullfsync", "checkpoint_fullfsync"].map { try Int.fetchOne(db, sql: "PRAGMA " + $0) }
    }
    #expect(modes == [2, 1, 1])
    try catalog.close()
    try await store.close()
}
#endif
