import XCTest
import SwiftUI
import WhisprCapture
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

@MainActor final class PlaudNotConnected287Tests: XCTestCase {
    private let now = calendarDate("2026-12-23T10:00:00Z")

    private func suite() -> UserDefaults { UserDefaults(suiteName: "test-plaud-not-connected-" + UUID().uuidString)! }

    func testNeverConnectedNotSignedInAndToolMissingDoNotRecordFailureAndStayCalmAcrossRelaunch() async throws {
        for error in [PlaudError.notSignedIn, .toolMissing, .nodeMissing] {
            let defaults = suite()
            let first = now.addingTimeInterval(-86_400)
            let source = ImportSource([[]])
            await source.setAuth(.notSignedIn)
            await source.setFailure(error)
            let db = try MeetDatabase(url: nil)
            let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
            preferences.plaudEnabled = true
            XCTAssertFalse(preferences.hasConnected)
            let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
            let calendars = CalendarModel.preview()

            await model.sync(manual: true)

            XCTAssertEqual(model.plaudSyncState, .notConnected, "Never-connected \(error) must enter .notConnected state")
            XCTAssertNil(model.plaudFailure, "Never-connected \(error) must not record a Plaud failure")
            XCTAssertNil(preferences.plaudFailure, "Never-connected \(error) must not persist a Plaud failure")
            XCTAssertNil(model.syncError, "Never-connected \(error) must not set syncError")
            XCTAssertEqual(model.authentication, .notSignedIn)
            let sources = MeetSyncSources(model: model, calendars: calendars)
            XCTAssertNil(sources.issue, "Sidebar must not show Plaud error for never-connected \(error)")
            let button = MeetMeetingsSyncButton(model: model)
            XCTAssertFalse(button.hasError, "Sync button must not show error dot for never-connected \(error)")
            XCTAssertEqual(button.accessibilityLabel, "Sync now")
            XCTAssertEqual(button.accessibilityValue, "", "VoiceOver value must be empty for never-connected \(error)")
            XCTAssertEqual(button.tooltip, "Sync now")

            for scheme in [ColorScheme.light, .dark] {
                let sidebar = try renderedScreenText(
                    MeetAppSidebar(settings: .constant(false), section: .constant(.general), syncIssue: sources.issue)
                        .environment(\.meetNativeControls, false).environment(\.meetPreviewState, .normal)
                        .environment(\.colorScheme, scheme).frame(height: 700)
                )
                XCTAssertFalse(sidebar.contains("Plaud error"), "Sidebar showed Plaud error in \(scheme): \(sidebar)")
                let general = try renderedScreenText(
                    GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources)
                        .environment(\.meetNativeControls, false).environment(\.meetPreviewState, .normal)
                        .environment(\.colorScheme, scheme).frame(width: 700)
                )
                XCTAssertTrue(general.contains("Sign in to Plaud in Settings › Integrations."), "Missing calm Plaud hint in \(scheme): \(general)")
                XCTAssertFalse(general.contains("Failed ") || general.contains("Last sync failed "), "Settings › General must stay calm in \(scheme): \(general)")
            }

            // Relaunch with the same defaults: still no error.
            let relaunched = MeetModel(source: source, database: db,
                                       preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                       timeZone: .gmt, now: { self.now })
            XCTAssertEqual(relaunched.plaudSyncState, .notConnected)
            XCTAssertNil(relaunched.plaudFailure)
            XCTAssertNil(relaunched.syncError)
            XCTAssertNil(MeetSyncSources(model: relaunched, calendars: calendars).issue)
            let relaunchedButton = MeetMeetingsSyncButton(model: relaunched)
            XCTAssertFalse(relaunchedButton.hasError)
            XCTAssertEqual(relaunchedButton.accessibilityValue, "")
        }
    }

    func testStartupAuthToolMissingWithoutPriorConnectionIsNotRecordedAsFailure() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let source = ThrowingAuthSource(error: .toolMissing)
        let db = try MeetDatabase(url: nil)
        let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
        preferences.plaudEnabled = true
        let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })

        await model.start()

        XCTAssertEqual(model.plaudSyncState, .notConnected)
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(preferences.plaudFailure)
        XCTAssertNil(model.syncError)
        XCTAssertEqual(model.authentication, .notSignedIn)
        XCTAssertNil(MeetSyncSources(model: model, calendars: CalendarModel.preview()).issue)
        let button = MeetMeetingsSyncButton(model: model)
        XCTAssertFalse(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "")
    }

    func testStalePersistedNotConnectedFailureClearsOnRelaunchAndConnectFailureStaysOutOfSidebarAndButton() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let seeded = DefaultsFeedPreferences(defaults: defaults, now: first)
        seeded.plaudEnabled = true
        seeded.plaudFailure = SyncFailure(message: PlaudError.notSignedIn.localizedDescription, date: first)
        let source = ThrowingAuthSource(error: .toolMissing)
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: source, database: db,
                              preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                              timeZone: .gmt, now: { self.now })
        XCTAssertEqual(model.plaudSyncState, .notConnected)
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure)
        XCTAssertNil(model.syncError)

        // Explicit Connect Plaud failure surfaces syncError for Settings › Plaud / First Launch,
        // without turning into a sidebar error or Meetings sync button dot.
        await model.connect()
        XCTAssertEqual(model.plaudSyncState, .notConnected)
        XCTAssertEqual(model.syncError, PlaudError.toolMissing.localizedDescription)
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure)
        XCTAssertNil(MeetSyncSources(model: model, calendars: CalendarModel.preview()).issue)
        let button = MeetMeetingsSyncButton(model: model)
        XCTAssertFalse(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "")
    }

    func testPreviouslyConnectedFailuresKeepBadgeDotAndVoiceOverPrefixAcrossRelaunch() async throws {
        for error in [PlaudError.network, .authenticationExpired, .rateLimited, .toolMissing] {
            let defaults = suite()
            let first = now.addingTimeInterval(-86_400)
            let source = ImportSource([[]])
            await source.setFailure(error)
            let db = try MeetDatabase(url: nil)
            let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
            preferences.hasConnected = true
            let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
            let calendars = CalendarModel.preview()

            await model.sync(manual: true)

            let failure = try XCTUnwrap(model.plaudFailure, "Previously connected \(error) must record a Plaud failure")
            XCTAssertEqual(model.plaudSyncState, .failed(failure))
            XCTAssertEqual(failure.message, error.localizedDescription)
            XCTAssertEqual(preferences.plaudFailure, failure)
            let sources = MeetSyncSources(model: model, calendars: calendars)
            XCTAssertEqual(sources.issue, .plaud)
            let button = MeetMeetingsSyncButton(model: model)
            XCTAssertTrue(button.hasError)
            XCTAssertEqual(button.accessibilityLabel, "Sync now")
            XCTAssertEqual(button.accessibilityValue, "Sync failed: \(error.localizedDescription)")
            XCTAssertEqual(button.tooltip, "Sync now\n\(error.localizedDescription)")

            for scheme in [ColorScheme.light, .dark] {
                let sidebar = try renderedScreenText(
                    MeetAppSidebar(settings: .constant(false), section: .constant(.general), syncIssue: sources.issue)
                        .environment(\.meetNativeControls, false).environment(\.meetPreviewState, .normal)
                        .environment(\.colorScheme, scheme).frame(height: 700)
                )
                XCTAssertTrue(sidebar.contains("Plaud error"), "Sidebar missing Plaud error in \(scheme): \(sidebar)")
                let general = try renderedScreenText(
                    GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources)
                        .environment(\.meetNativeControls, false).environment(\.meetPreviewState, .normal)
                        .environment(\.colorScheme, scheme).frame(width: 700)
                )
                XCTAssertTrue(general.contains("Last sync failed ") && general.contains("Try again"), "Settings › General missing failure in \(scheme): \(general)")
            }

            // Relaunch keeps the recorded failure until a successful sync.
            let relaunched = MeetModel(source: source, database: db,
                                       preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                       timeZone: .gmt, now: { self.now })
            XCTAssertEqual(relaunched.plaudFailure, failure)
            XCTAssertEqual(MeetSyncSources(model: relaunched, calendars: calendars).issue, .plaud)
            let relaunchedButton = MeetMeetingsSyncButton(model: relaunched)
            XCTAssertTrue(relaunchedButton.hasError)
            XCTAssertEqual(relaunchedButton.accessibilityLabel, "Sync now")
            XCTAssertEqual(relaunchedButton.accessibilityValue, "Sync failed: \(error.localizedDescription)")

            // Successful retry clears the failure everywhere.
            await source.setFailure(nil)
            await relaunched.sync(manual: true)
            XCTAssertEqual(relaunched.plaudSyncState, .ready)
            XCTAssertNil(relaunched.plaudFailure)
            XCTAssertNil(MeetSyncSources(model: relaunched, calendars: calendars).issue)
            XCTAssertFalse(relaunchedButton.hasError)
            XCTAssertEqual(relaunchedButton.accessibilityValue, "")
        }
    }

    func testEmptyMeetingsListShowsNewCopyAndRecordingButtonMatchingRecordingAvailability() async throws {
        let db = try MeetDatabase(url: nil)
        let withoutRecording = MeetModel(source: ImportSource([[]]), database: db,
                                         preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
        await waitUntil { withoutRecording.feedLoaded }

        for scheme in [ColorScheme.light, .dark] {
            let text = try renderedScreenText(
                HomeScreen(model: withoutRecording)
                    .environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                    .frame(width: 900, height: 600)
            )
            let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            XCTAssertTrue(flat.contains("No meetings yet"), "Missing title in \(scheme): \(text)")
            XCTAssertTrue(flat.contains("Start a recording or connect Plaud — meetings will appear here."), "Missing detail in \(scheme): \(text)")
            XCTAssertFalse(flat.contains("New recording"), "Button must be hidden when recording is unavailable in \(scheme): \(text)")
            XCTAssertFalse(flat.contains("No notes yet"), "Old empty copy must not appear: \(text)")
        }

        // With recording available on this Mac: button is shown when idle, hidden while recording is active.
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(root: root, preferences: .init(defaults: suite()),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let devices = RecordingDevices(microphones: [.init(id: 8, uid: "fixture", name: "Fixture")], outputs: [],
                                       microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(database: db, settings: settings, request: { devices }) { _, store, id in
            let recorder = try await store.createRecording(id: id)
            for channel in [Channel.mic, .remote] {
                _ = try await recorder.accept(Array(repeating: 90, count: 2400), channel: channel, startUS: 0)
            }
            return EmptyStateFixtureCall(writer: recorder)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        defer { work.cancel() }
        await waitUntil { controller.canRequestRecording }

        let withRecording = MeetModel(source: ImportSource([[]]), databaseResult: .success(db),
                                      preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now },
                                      recordings: controller)
        await waitUntil { withRecording.feedLoaded }

        for scheme in [ColorScheme.light, .dark] {
            let text = try renderedScreenText(
                HomeScreen(model: withRecording)
                    .environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                    .frame(width: 900, height: 600)
            )
            let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            XCTAssertTrue(flat.contains("No meetings yet"), "Missing title in \(scheme): \(text)")
            XCTAssertTrue(flat.contains("Start a recording or connect Plaud — meetings will appear here."), "Missing detail in \(scheme): \(text)")
            XCTAssertTrue(flat.contains("New recording"), "Button must appear when recording is available in \(scheme): \(text)")
        }

        // While recording cannot be requested (e.g., busy/active), button hides to match the header.
        withRecording.record()
        await waitUntil { !controller.canRequestRecording }
        let whileBusy = try renderedScreenText(
            HomeScreen(model: withRecording)
                .environment(\.meetNativeControls, false)
                .frame(width: 900, height: 600)
        )
        XCTAssertFalse(whileBusy.contains("New recording"), "Button must hide when canRequestRecording is false")
        await waitUntil { controller.activeID != nil && !controller.busy }
        _ = await controller.stop()
        try await store.close()
    }

    func testEmptyMeetingsButtonUsesSameRecordingActionAndConditionAsHeader() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let home = try String(contentsOf: sources.appendingPathComponent("Screens/HomeScreen.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("model.recordings?.canRequestRecording == true ? \"New recording\" : nil"))
        XCTAssertTrue(home.contains("action: { model.record() }"))
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }
}

private actor ThrowingAuthSource: PlaudSource {
    let error: PlaudError
    init(error: PlaudError) { self.error = error }
    func authentication() async throws -> PlaudAuthentication { throw error }
    func signIn() async throws { throw error }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage { throw error }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage { throw error }
}

private actor EmptyStateFixtureCall: MeetingCapture {
    private let writer: MeetingRecorder
    private var paused = false
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() { paused = true }
    func resume() { paused = false }
    func meter() -> RecordingMeter { .init(elapsedUS: 100_000, paused: paused, level: paused ? 0 : 0.42, warning: nil) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 100_000) }
}
