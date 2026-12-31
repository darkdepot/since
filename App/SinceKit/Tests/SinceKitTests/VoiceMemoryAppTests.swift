import Foundation
import GRDB
import os
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

private actor MeetVoiceFixtureCall: MeetingCapture {
    let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() {}
    func resume() {}
    func meter() -> RecordingMeter { .init(elapsedUS: 100_000) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 100_000) }
}

@MainActor final class VoiceMemoryMeetTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func waitFor(_ check: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ok = try await check()
        XCTAssertTrue(ok)
    }

    func testWeSpeakerCCBYLicenseIsBundledWithRequiredAttribution() throws {
        let url = try XCTUnwrap(MeetIcon.bundle.url(forResource: "WeSpeaker-LICENSE", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        for required in ["WeSpeaker", "pyannote", "Fluid Inference", "https://creativecommons.org/licenses/by/4.0/", "Core ML"] {
            XCTAssertTrue(text.contains(required), "Missing \(required) in WeSpeaker-LICENSE.txt")
        }
    }

    func testMeetDevDownloadsVoiceModelWithoutPrepareAndNeverInterruptsRecording() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let startedDownload = expectation(description: "background voice download started")
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let installed = OSAllocatedUnfairLock(initialState: false)
        let models = SpeechModels(
            inspect: { [] },
            prepare: { _ in XCTFail("Prepare should not be triggered") },
            voiceNamingEnabled: true,
            voiceModelReady: { installed.withLock { $0 } },
            prepareVoiceModel: {
                startedDownload.fulfill()
                for await _ in hold {}
                installed.withLock { $0 = true }
            },
            voiceRetryDelay: .milliseconds(20)
        )
        let settings = RecordingSettings(
            root: root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: models,
            voiceNamingEnabled: true
        )
        let devices = RecordingDevices(microphones: [.init(id: 1, uid: "mic", name: "Mic")], outputs: [],
                                       microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(
            database: db,
            settings: settings,
            request: { devices },
            capture: { _, store, id in
                let writer = try await store.createRecording(id: id)
                for ch in [Channel.mic, .remote] {
                    _ = try await writer.accept(Array(repeating: 100, count: 2_400), channel: ch, startUS: 0)
                }
                return MeetVoiceFixtureCall(writer: writer)
            }
        )
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let runTask = Task { await controller.run(store: store, queue: queue) }
        defer { runTask.cancel() }
        try await waitFor { controller.canStart }
        await fulfillment(of: [startedDownload], timeout: 2)

        // Recording starts and stops cleanly while the background voice model download is still in flight.
        let meeting = MeetMeeting(event: meetingEvent("DevCall", Date()))
        let recordedID = await controller.start(meeting)
        XCTAssertNotNil(recordedID)
        let outcome = await controller.stop()
        XCTAssertEqual(outcome, .saved)

        release.finish()
        try await waitFor { models.voiceModelAvailable }
        runTask.cancel()
        await runTask.value
        try await store.close()
    }

    func testMCPResponsesNeverContainVoiceFingerprints() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let sec: Int64 = 1_000_000
        let totalUS: Int64 = 15 * sec
        let totalFrames = Int(totalUS * 3 / 125)
        let writer = try await store.createRecording()
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(repeating: 40, count: count), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(repeating: 2_000, count: count), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: totalUS)
        let queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in
                ([TimedWord(text: track.channel == .mic ? "Привет" : "Ответ", span: Span(0, 10 * sec)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 15 * sec)!)] },
            embedVoice: { _ in VoiceMatching.normalized([1, 0, 0.3141592]) }
        )
        try await queue.process(meeting: writer.id)
        let key = try await store.analysisRun(for: writer.id).key
        let person = try db.createSpeaker(named: "Вымышленная Аглая")
        try await store.assign(.new(person.displayName), to: .group(1), in: key, externalID: person.id.uuidString)
        try await queue.syncVoiceFingerprints()
        let stored = try await store.storedVoiceFingerprints()
        XCTAssertEqual(stored.count, 1)

        // Materialize the recording card in Meet and query every relevant MCP tool.
        try await db.attachRecording(writer.id, recoveredStart: Date())
        let review = try await store.review(key)
        let text = try await RecordingTranscript(review: review, names: [person.id: person.displayName]).text()
        try await db.updateRecording(writer.id, status: .ready, seconds: 15, text: text, revision: 1)

        let mcp = MeetMCPServer(database: db, now: { Date() }, timeZone: .gmt)
        let noteID = RecordingNote.id(writer.id).uuidString
        let responses: [[String: Any]] = [
            try mcp.call("list_meetings", [:]),
            try mcp.call("get_meeting", ["meeting": noteID]),
            try mcp.call("get_transcript", ["meeting": noteID]),
            try mcp.call("list_people", [:]),
            try mcp.call("get_person", ["person": person.id.uuidString]),
        ]
        let serialized = try responses.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }.joined(separator: "\n")
        for forbidden in ["voiceFingerprints", "inputHash", "0.314", "0,314", "314159", "wespeaker", stored[0].inputHash] {
            XCTAssertFalse(serialized.contains(forbidden), "Found \(forbidden) in MCP output")
        }
        try await store.close()
    }

    func testReleaseModeNeverDownloadsVoiceModelOrComputesFingerprints() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let sec: Int64 = 1_000_000
        let totalUS: Int64 = 15 * sec
        let totalFrames = Int(totalUS * 3 / 125)
        let writer = try await store.createRecording()
        var frame = 0
        while frame < totalFrames {
            let count = min(24_000, totalFrames - frame)
            let startUS = Int64(frame) * 125 / 3
            _ = try await writer.accept(Array(repeating: 40, count: count), channel: .mic, startUS: startUS)
            _ = try await writer.accept(Array(repeating: 2_000, count: count), channel: .remote, startUS: startUS)
            frame += count
        }
        _ = try await writer.close(endUS: totalUS)
        let embedCalls = OSAllocatedUnfairLock(initialState: 0)
        let downloadCalls = OSAllocatedUnfairLock(initialState: 0)
        let queue = ProcessingQueue(
            store: store,
            transcribe: { track, _ in
                ([TimedWord(text: track.channel == .mic ? "Привет" : "Ответ", span: Span(0, 10 * sec)!)], 0)
            },
            diarize: { _, _, _ in [Activity(group: 1, span: Span(0, 15 * sec)!)] },
            embedVoice: { _ in
                embedCalls.withLock { $0 += 1 }
                return VoiceMatching.normalized([1, 0, 0])
            }
        )
        try await queue.process(meeting: writer.id)
        let key = try await store.analysisRun(for: writer.id).key
        let person = try db.createSpeaker(named: "Вымышленный Борис")
        try await store.assign(.new(person.displayName), to: .group(1), in: key, externalID: person.id.uuidString)

        let models = SpeechModels(
            inspect: { [] },
            prepare: { _ in },
            voiceNamingEnabled: false,
            voiceModelReady: { false },
            prepareVoiceModel: { downloadCalls.withLock { $0 += 1 } },
            voiceRetryDelay: .milliseconds(10)
        )
        let settings = RecordingSettings(
            root: root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: models,
            voiceNamingEnabled: false
        )
        let controller = MeetingRecording(database: db, settings: settings)
        let runTask = Task { await controller.run(store: store, queue: queue) }
        defer { runTask.cancel() }
        try await waitFor { controller.canStart }
        try await Task.sleep(for: .milliseconds(120))
        runTask.cancel()
        await runTask.value

        XCTAssertEqual(downloadCalls.withLock { $0 }, 0)
        XCTAssertEqual(embedCalls.withLock { $0 }, 0)
        let fingerprints = try await store.storedVoiceFingerprints()
        XCTAssertTrue(fingerprints.isEmpty)
        try await store.close()
    }
}
