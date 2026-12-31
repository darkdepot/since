import AppKit
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

/// The level changes on every read, so each meter poll is a real update.
private actor LevelCall: MeetingCapture {
    let writer: MeetingRecorder
    private var paused = false
    private var reads = 0
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() { paused = true }
    func resume() { paused = false }
    func meter() -> RecordingMeter {
        reads += 1
        return .init(elapsedUS: 100_000, paused: paused, level: paused ? 0 : Double(reads % 9 + 1) / 10)
    }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 100_000) }
}

/// The transcript tab shows the pause of the meeting being recorded, and an
/// empty transcript from this Mac says nobody spoke instead of pointing at Plaud.
@MainActor final class RecordingPauseTranscriptTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        MeetRenderProbe.stop()
        super.tearDown()
    }

    private func waitFor(_ check: () throws -> Bool) async throws {
        for _ in 0..<400 where try !check() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(try check())
    }

    func testPauseShowsOnlyOnTheRecordingMeetingAndEmptyTranscriptsNameTheirSource() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let devices = RecordingDevices(microphones: [.init(id: 8, uid: "fixture", name: "Fixture")], outputs: [],
                                       microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(database: db, settings: settings, request: { devices }) { _, store, id in
            let recorder = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await recorder.accept(Array(repeating: 90, count: 2400), channel: channel, startUS: 0)
            }
            return LevelCall(writer: recorder)
        }
        // Recognition finishes with no words: a silent recording.
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        try await waitFor { controller.canStart }
        let plaud = try XCTUnwrap(db.save(recording: PlaudRecording(id: "plaud-337", name: "Plaud talk", start: Date().addingTimeInterval(-7200), duration: 60), transcript: nil, empty: .notTranscribed))
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        try await waitFor { model.feedLoaded }

        func record(_ name: String) async throws -> UUID {
            let event = meetingEvent(name, Date().addingTimeInterval(600))
            model.openUpcoming(event)
            try await waitFor { model.selectedNote?.meeting?.id == event.meetingID }
            model.record(MeetMeeting(event: event))
            try await waitFor { model.selectedNote?.recording?.transcriptStatus == .recording && !controller.busy }
            return try XCTUnwrap(model.selectedNote?.id)
        }
        func transcript(_ id: UUID) async throws -> String {
            model.selectedID = id
            model.selectedTab = .transcript
            // A finished note reads its transcript after the status arrives: wait for both.
            try await waitFor {
                guard model.selectedNote?.id == id, !model.transcriptLoading else { return false }
                return model.selectedNote?.recording?.transcriptStatus == .recording || model.selectedTranscript != .processing
            }
            let note = try XCTUnwrap(model.selectedNote)
            return try renderedScreenText(NoteScreen(model: model, note: note)
                .environment(\.meetNativeControls, false).frame(width: 700, height: 800))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        let silent = try await record("Silent")
        await controller.stop()
        try await waitFor { model.feedItems.first { $0.id == silent }?.recording?.transcriptStatus == .ready }
        let empty = try await transcript(silent)
        XCTAssertTrue(empty.contains("No speech") && empty.contains("Nobody spoke in this recording."), empty)
        XCTAssertFalse(empty.contains("Plaud"), empty)
        let imported = try await transcript(plaud.id)
        XCTAssertTrue(imported.contains("No transcript"), imported)
        XCTAssertTrue(imported.contains("Plaud has no transcript for this recording. If you transcribe it in Plaud, it will appear here after the next sync."), imported)

        let live = try await record("Live")
        let recording = try await transcript(live)
        XCTAssertTrue(recording.contains("Recording") && !recording.contains("Paused"), recording)

        // Level polls re-render only the pause reader, never the meeting page.
        let host = NSHostingView(rootView: NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
            .environment(\.meetNativeControls, false).frame(width: 700, height: 800))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 800)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let level = controller.progress.level
        MeetRenderProbe.start()
        // At least 600 ms of polls, longer until the meter has moved: a busy Mac polls late.
        for tick in 0..<6000 {
            host.layoutSubtreeIfNeeded()
            if tick >= 60, controller.progress.level != level { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let counts = MeetRenderProbe.stop()
        XCTAssertNotEqual(controller.progress.level, level, "the meter must have updated during the check")
        XCTAssertEqual(counts["NoteScreen", default: 0], 0, "\(counts)")

        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        let paused = try await transcript(live)
        XCTAssertTrue(paused.contains("Paused") && !paused.contains("Recording"), paused)
        let other = try await transcript(silent)
        XCTAssertFalse(other.contains("Paused"), other)
        XCTAssertTrue(other.contains("No speech"), other)

        await controller.togglePause()
        let resumed = try await transcript(live)
        XCTAssertTrue(resumed.contains("Recording") && !resumed.contains("Paused"), resumed)
        await controller.stop()
    }
}
