#if DEBUG
import XCTest
import SinceAnalysis
import SinceCore
import SinceMeetings
@testable import SinceKit

final class RecordingProbeTests: XCTestCase {
    func testStopErrorDoesNotReplaceCaptureFailure() async {
        let cases: [(RecordingProbe.Failure, String)] = [
            (.cancelled, "error=cancelled"), (.timedOut, "error=timedOut"),
            (.microphoneUnavailable, "error=microphoneUnavailable"),
            (.macAudioUnavailable, "error=macAudioUnavailable")
        ]
        for (failure, expected) in cases {
            var stops = 0
            var lines: [String] = []
            do {
                try await RecordingProbe.stopAfterFailure(failure, label: "call1", stop: {
                    stops += 1
                    throw MeetingAudioError.closeTimedOut
                }, emit: { lines.append($0) })
            } catch {
                lines.append(RecordingProbe.errorLine(error))
            }
            XCTAssertEqual(stops, 1)
            XCTAssertEqual(lines, [expected])
        }
    }

    func testCancelledCaptureReportsBothTracksEvenWhenRecordingIsIncomplete() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root))
        let recorder = try await store.createRecording()
        let gap = try XCTUnwrap(Span(0, 10_000))
        _ = try await recorder.recordGap(gap, channel: .mic, kind: .loss, reason: .overflow)
        _ = try await recorder.recordMacAudioGap(gap, reason: .accessDenied)
        var lines: [String] = []
        do {
            try await RecordingProbe.stopAfterFailure(RecordingProbe.Failure.cancelled, label: "call2", stop: {
                try await recorder.close(endUS: gap.endUS)
            }, emit: { lines.append($0) })
        } catch {
            lines.append(RecordingProbe.errorLine(error))
        }
        XCTAssertEqual(lines.last, "error=cancelled")
        XCTAssertEqual(lines.dropLast().sorted(), [
            "call2 channel=mic samples=0 gaps=1 gapUS=10000 losses=1 lossUS=10000",
            "call2 channel=remote samples=0 gaps=1 gapUS=10000 losses=0 lossUS=0"
        ])
        try await store.close()
    }

    func testFirstProcessingReturnsItsCompletionTimeWithoutCancel() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root))
        let probe = RecordingProbe(directory: root, store: store, queue: ProcessingQueue(store: store, kit: ModelKit(root: root)))
        let end = try await withThrowingTaskGroup(of: Int64.self) { group in
            group.addTask { 300 }
            return try await probe.waitForFirst(&group)
        }
        XCTAssertEqual(end, 300)
        try await store.close()
    }

    func testCancelWhileWaitingAfterSecondStopInterruptsFirstProcessing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root))
        let probe = RecordingProbe(directory: root, store: store, queue: ProcessingQueue(store: store, kit: ModelKit(root: root)))
        do {
            try await withThrowingTaskGroup(of: Int64.self) { group in
                group.addTask {
                    try await Task.sleep(for: .milliseconds(50))
                    try Data().write(to: root.appending(path: "cancel"))
                    try await Task.sleep(for: .seconds(2))
                    XCTFail("First analysis ran to completion despite cancel")
                    return 300
                }
                _ = try await probe.waitForFirst(&group)
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(RecordingProbe.errorLine(error), "error=cancelled")
        }
        try await store.close()
    }

    func testOnlyDevCanUseAnIsolatedProbeDirectory() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appending(path: "Since Dev")
        let id = UUID()
        for bundle: String? in [nil, "io.darkdepot.since", "io.darkdepot.since.dev.other"] {
            XCTAssertThrowsError(try RecordingProbe.directory(for: id, bundleID: bundle, data: data))
        }
        let bundle = "io.darkdepot.since.dev"
        XCTAssertThrowsError(try RecordingProbe.directory(for: id, bundleID: bundle, data: root.appending(path: "Since")))
        let directory = try RecordingProbe.directory(for: id, bundleID: bundle, data: data)
        XCTAssertEqual(directory.path, data.appending(path: "Recordings/Probes/\(id)").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: data.appending(path: "Recordings"), withDestinationURL: root)
        XCTAssertThrowsError(try RecordingProbe.directory(for: id, bundleID: bundle, data: data))
    }

    func testReferenceRefusesLinksBeforeOpeningTheStore() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertThrowsError(try RecordingProbe.checkReferenceDirectory(root))
        try Data().write(to: root.appending(path: "params.json"))
        try Data().write(to: root.appending(path: EngineDirectory.databaseFileName))
        XCTAssertNoThrow(try RecordingProbe.checkReferenceDirectory(root))
        try fm.createSymbolicLink(at: root.appending(path: "Meetings"), withDestinationURL: root)
        XCTAssertThrowsError(try RecordingProbe.checkReferenceDirectory(root))
    }

    func testOverlapIsBoundedByBothClocksAndRequiresARunningFirstAnalysis() {
        let second = RecordingProbe.Capture(id: UUID(), readyUS: 100, stopUS: 300, duringProcessing: true)
        XCTAssertEqual(second.overlapUS(until: 90), 0)
        XCTAssertEqual(second.overlapUS(until: 170), 70)
        XCTAssertEqual(second.overlapUS(until: 310), 200)
        let idle = RecordingProbe.Capture(id: UUID(), readyUS: 100, stopUS: 300, duringProcessing: false)
        XCTAssertEqual(idle.overlapUS(until: 310), 0)
    }

    func testGapReportIncludesEdgesAndSeparatesActualLoss() {
        let track = AudioTrack(channel: .remote, parts: [], audioGaps: [
            AudioGap(span: Span(0, 21)!, kind: .startEdge),
            AudioGap(span: Span(500, 3_500)!, kind: .loss, reason: .overflow),
            AudioGap(span: Span(6_000, 6_007)!, kind: .stopEdge)
        ])
        let metrics = RecordingProbe.TrackMetrics(track)
        XCTAssertEqual(metrics.gaps, 3)
        XCTAssertEqual(metrics.gapUS, 3_028)
        XCTAssertEqual(metrics.losses, 1)
        XCTAssertEqual(metrics.lossUS, 3_000)
    }

    func testReplayKeepsChannelsOffsetsAndSamplesInANewRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root))
        let probe = RecordingProbe(directory: root, store: store, queue: ProcessingQueue(store: store, kit: ModelKit(root: root)))
        let recorder = try await store.createRecording()
        let leading = try XCTUnwrap(Span(0, 10_000))
        let trailing = try XCTUnwrap(Span(20_000, 30_000))
        _ = try await recorder.recordGap(leading, channel: .remote, kind: .startEdge)
        _ = try await recorder.accept(Array(repeating: 5, count: 240), channel: .remote, startUS: leading.endUS)
        _ = try await recorder.recordGap(trailing, channel: .remote, kind: .stopEdge)
        _ = try await recorder.accept(Array(repeating: 7, count: 720), channel: .mic, startUS: 0)
        let original = try await recorder.close(endUS: 30_000)
        let copy = try await probe.importReference(original)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNoThrow(try RecordingProbe.report(copy, label: "fixture"))
        let span = try XCTUnwrap(Span(0, 30_000))
        let mic = try await store.samples(copy.id, channel: .mic, range: span)
        let remote = try await store.samples(copy.id, channel: .remote, range: span)
        XCTAssertEqual(mic, Array(repeating: 7, count: 720))
        XCTAssertEqual(remote, Array(repeating: 0, count: 240) + Array(repeating: 5, count: 240) + Array(repeating: 0, count: 240))
        XCTAssertEqual(copy.tracks.first { $0.channel == .remote }?.gaps, [leading, trailing])
        let missing = try await store.createRecording()
        _ = try await missing.recordMacAudioGap(span, reason: .accessDenied)
        _ = try await missing.accept(mic, channel: .mic, startUS: 0)
        let denied = try await missing.close(endUS: span.endUS)
        XCTAssertThrowsError(try RecordingProbe.report(denied, label: "denied")) {
            XCTAssertEqual($0 as? RecordingProbe.Failure, .macAudioUnavailable)
        }
        try await store.close()
    }

    func testLoadReportEmitsReasonBreakdownAndTrackEndForPartialRecordings() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: EngineDirectory(root: root))
        let recorder = try await store.createRecording()
        let gap = try XCTUnwrap(Span(0, 500_000))
        _ = try await recorder.recordGap(gap, channel: .mic, kind: .loss, reason: .diskDelay)
        _ = try await recorder.accept(Array(repeating: 9, count: 12_000), channel: .mic, startUS: gap.endUS)
        _ = try await recorder.accept(Array(repeating: 4, count: 24_000), channel: .remote, startUS: 0)
        let saved = try await recorder.close(endUS: 1_000_000)
        var lines: [String] = []
        RecordingProbe.reportLoad(saved, label: "loadLive", emit: { lines.append($0) })
        XCTAssertEqual(lines.first, "loadLive recordingOutcome=partial")
        XCTAssertTrue(lines.contains { $0.contains("channel=mic") && $0.contains("endUS=1000000") && $0.contains("reasons=loss/diskDelay:1") })
        XCTAssertTrue(lines.contains { $0.contains("channel=remote") && $0.contains("endUS=1000000") && $0.contains("reasons=none") })
        try await store.close()
    }

    func testLoadProbeSelectsBlackHoleEvenWhenAnotherMicrophoneIsFirst() throws {
        let headset = RecordingDevices.Device(id: 10, uid: "USBHeadset_UID", name: "USB Headset")
        let blackHole = RecordingDevices.Device(id: 58, uid: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let withBlackHole = RecordingDevices(
            microphones: [headset, blackHole],
            outputs: [],
            microphoneAccess: .allowed,
            macAccess: 0
        )
        XCTAssertEqual(try RecordingProbe.selectBlackHoleMicrophone(in: withBlackHole), blackHole)

        let withoutBlackHole = RecordingDevices(
            microphones: [headset],
            outputs: [],
            microphoneAccess: .allowed,
            macAccess: 0
        )
        XCTAssertThrowsError(try RecordingProbe.selectBlackHoleMicrophone(in: withoutBlackHole)) {
            XCTAssertEqual($0 as? RecordingProbe.Failure, .microphoneUnavailable)
        }
    }
}
#endif
