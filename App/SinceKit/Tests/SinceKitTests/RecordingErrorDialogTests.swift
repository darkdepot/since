import AppKit
import GRDB
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprAnalysis
@testable import WhisprMeetings
@testable import MeetKit

@MainActor final class RecordingErrorDialogTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func recordingSettings() -> RecordingSettings {
        let preferences = RecordingPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        return RecordingSettings(root: root, preferences: preferences,
                                 models: SpeechModels(inspect: { [] }, prepare: { _ in }))
    }

    private func makeModel(db: MeetDatabase, controller: MeetingRecording) async -> MeetModel {
        let now = Date()
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(now), now: { now }, recordings: controller)
        await model.start()
        return model
    }

    private func waitFor(_ check: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while try !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(try check())
    }

    func testRecordingErrorDialogAppearsInMeetWindowWithoutSystemAlertOrRetry() async throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let model = await makeModel(db: db, controller: controller)
        let message = "Recording library unavailable"
        controller.problem = message

        for scheme in [ColorScheme.light, .dark] {
            let text = try renderedScreenText(
                MeetView(model: model)
                    .environment(\.meetNativeControls, false)
                    .environment(\.colorScheme, scheme)
                    .frame(width: 960, height: 640)
            )
            XCTAssertTrue(text.contains("Recording"), text)
            XCTAssertTrue(text.contains(message), text)
            XCTAssertTrue(text.contains("Open recording settings"), text)
            XCTAssertTrue(text.contains("OK"), text)
            XCTAssertFalse(text.contains("Retry"), text)
            XCTAssertFalse(text.contains("Recording Settings"), text)
        }

        // Verify the legacy SwiftUI system .alert("Recording", ...) is gone from Meet screens.
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for relative in ["Sources/MeetKit/Screens/RecordingControls.swift", "Sources/MeetKit/MeetView.swift"] {
            let source = try String(contentsOf: packageRoot.appendingPathComponent(relative), encoding: .utf8)
            XCTAssertFalse(source.contains(".alert(\"Recording\""), "System alert must not be used in \(relative)")
        }
    }

    func testRecordingErrorDialogShowsRetryOnFailedUpdateAndRetries() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let id = UUID()
        let event = peopleEvent("Lake", Date(), participants: [])
        try await db.beginRecording(id, for: MeetMeeting(event: event), at: event.start)
        let writer = try await store.createRecording(id: id)
        _ = try await writer.accept(Array(repeating: 35, count: 2400), channel: .mic, startUS: 0)
        _ = try await writer.close(endUS: 100_000)
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER offline BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'offline'); END")
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in
            ([TimedWord(text: "Lake", span: Span(0, 80_000)!)], 0)
        }, diarize: { _, _, _ in [] })
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let task = Task { await controller.run(store: store, queue: queue) }
        defer { task.cancel() }

        try await waitFor { controller.failedUpdates.contains(id) && controller.problem != nil }
        let problem = try XCTUnwrap(controller.problem)
        let model = await makeModel(db: db, controller: controller)

        let text = try renderedScreenText(
            MeetView(model: model)
                .environment(\.meetNativeControls, false)
                .frame(width: 960, height: 640)
        )
        XCTAssertTrue(text.contains(problem), text)
        XCTAssertTrue(text.contains("Open recording settings"), text)
        XCTAssertTrue(text.contains("OK"), text)
        XCTAssertTrue(text.contains("Retry"), text)

        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER offline") }
        let dialog = RecordingErrorDialog(controller: controller, message: problem) {}
        let retry = try XCTUnwrap(dialog.retry)
        retry()
        XCTAssertNil(controller.problem)
        try await waitFor { try db.note(RecordingNote.id(id))?.transcriptStatus == .ready }
        XCTAssertTrue(controller.failedUpdates.isEmpty)

        let afterRetry = try renderedScreenText(
            MeetView(model: model)
                .environment(\.meetNativeControls, false)
                .frame(width: 960, height: 640)
        )
        XCTAssertFalse(afterRetry.contains("Open recording settings"), afterRetry)

        task.cancel()
        await task.value
        try await store.close()
    }

    func testRecordingErrorDialogShowsRetryOnFailedPersonForgetAndRetries() async throws {
        let db = try MeetDatabase(url: nil)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let speaker = try db.createSpeaker(named: "Cedar")
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER offline BEFORE DELETE ON databaseMarkers BEGIN SELECT RAISE(ABORT, 'offline'); END")
        }
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let task = Task { await controller.run(store: store) }
        defer { task.cancel() }
        try await waitFor { controller.canStart }

        try db.deletePerson(speaker.id)
        try await waitFor { controller.forgetFailed && controller.problem != nil }
        let problem = try XCTUnwrap(controller.problem)
        let model = await makeModel(db: db, controller: controller)

        let text = try renderedScreenText(
            MeetView(model: model)
                .environment(\.meetNativeControls, false)
                .frame(width: 960, height: 640)
        )
        XCTAssertTrue(text.contains(problem), text)
        XCTAssertTrue(text.contains("Retry"), text)
        XCTAssertTrue(text.contains("Open recording settings"), text)

        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER offline") }
        let dialog = RecordingErrorDialog(controller: controller, message: problem) {}
        let retry = try XCTUnwrap(dialog.retry)
        retry()
        XCTAssertNil(controller.problem)
        XCTAssertFalse(controller.forgetFailed)
        try await waitFor {
            try db.writer.read { try !MeetDatabase.hasMarker(MeetDatabase.forgetPrefix + speaker.id.uuidString, in: $0) }
        }

        task.cancel()
        await task.value
        try await store.close()
    }

    func testRecordingErrorDialogDismissAndOpenSettingsClearProblem() async throws {
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let model = await makeModel(db: db, controller: controller)

        // Dismiss clears the error without opening settings or retrying.
        let problem = "Only part of the recording was saved"
        controller.problem = problem
        var openedSettings = 0
        let dialog = RecordingErrorDialog(controller: controller, message: problem) { openedSettings += 1 }
        XCTAssertNil(dialog.retry)
        dialog.dismiss()
        XCTAssertNil(controller.problem)
        XCTAssertEqual(openedSettings, 0)

        let afterDismiss = try renderedScreenText(
            MeetView(model: model)
                .environment(\.meetNativeControls, false)
                .frame(width: 960, height: 640)
        )
        XCTAssertFalse(afterDismiss.contains("Open recording settings"), afterDismiss)
        XCTAssertFalse(afterDismiss.contains(problem), afterDismiss)

        // Open recording settings clears the error and opens settings.
        controller.problem = problem
        let settingsDialog = RecordingErrorDialog(controller: controller, message: problem) {
            openedSettings += 1
            _ = model.openSettings()
        }
        settingsDialog.openSettings()
        XCTAssertNil(controller.problem)
        XCTAssertEqual(openedSettings, 1)
        XCTAssertTrue(model.settingsPresented)
    }

    func testRecordingErrorDialogHiddenWhenWindowInactiveWhileCapsuleStaysVisible() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let controller = MeetingRecording(database: db, settings: recordingSettings())
        let model = await makeModel(db: db, controller: controller)
        model.updateRecordingPanel {}
        XCTAssertFalse(model.recordingPanel.showInWindow)

        let problem = "Only part of the recording was saved"
        controller.problem = problem
        let viewText = try renderedScreenText(
            MeetView(model: model)
                .environment(\.meetNativeControls, false)
                .frame(width: 960, height: 640)
        )
        XCTAssertTrue(viewText.contains(problem), viewText)
        XCTAssertFalse(viewText.contains("Open recording settings"), viewText)
    }
}
