import XCTest
import SwiftUI
import AppKit
import WhisprCapture
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

@MainActor final class MeetViewStartupTests: XCTestCase {
    func testStartupOpensHomeWithExpandedAndCollapsibleSidebar() async throws {
        let cases: [(signedIn: Bool, storedNote: Bool, access: CalendarAccess)] = [
            (false, true, .notDetermined), (true, false, .notDetermined),
            (false, false, .notDetermined), (false, false, .fullAccess)
        ]
        for entry in cases {
            let (model, calendars, navigation, window, _) = try await startView(signedIn: entry.signedIn, storedNote: entry.storedNote, access: entry.access)
            defer { MeetUITestHelpers.tearDownWindow(window) }
            XCTAssertEqual(navigation.route, .home)
            XCTAssertFalse(navigation.isCollapsed)
            navigation.toggleOnHome(); XCTAssertTrue(navigation.isCollapsed)
            navigation.toggleOnHome(); XCTAssertFalse(navigation.isCollapsed)
            guard !entry.signedIn && !entry.storedNote else { continue }
            let view = MeetView(model: model, calendars: calendars, navigation: navigation)
            let shell = try MeetUITestHelpers.renderedText(view.frame(width: MeetWindowDimensions.minimumWidth, height: MeetWindowDimensions.minimumHeight))
            let home = try MeetUITestHelpers.renderedText(HomeScreen(model: model, calendars: calendars).frame(width: 700, height: 600))
            XCTAssertTrue(shell.contains("Meetings") && shell.contains("Settings") && !shell.contains("Welcome to Meet"))
            XCTAssertTrue(home.contains("No meetings yet") && !home.contains("Connect Plaud"))
            XCTAssertEqual(home.contains("Allow access"), entry.access == .notDetermined)
            XCTAssertEqual(home.contains("No upcoming meetings"), entry.access == .fullAccess)
            if entry.access == .notDetermined {
                for (name, w, h) in [("home-empty-960x640", MeetWindowDimensions.minimumWidth, MeetWindowDimensions.minimumHeight),
                                     ("home-empty-1280x820", MeetWindowDimensions.width, MeetWindowDimensions.height)] {
                    try MeetUITestHelpers.capture(view, name: name, width: w, height: h, renderDirEnv: "MEET_STARTUP_RENDER_DIR", defaultDirName: "startup-renders")
                }
            }
        }
    }

    func testDeletingLastMeetingWithoutPlaudStaysOnHomeAndNewRecordingStartsCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MeetDatabase(url: nil), callStore = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(root: root, preferences: .init(defaults: UserDefaults(suiteName: "test-startup-" + UUID().uuidString)!),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let devices = RecordingDevices(microphones: [.init(id: 8, uid: "f", name: "F")], outputs: [], microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(database: store, settings: settings, request: { devices }) { _, s, id in
            let w = try await s.createRecording(id: id)
            for ch in [Channel.mic, .remote] { _ = try await w.accept(Array(repeating: 90, count: 2400), channel: ch, startUS: 0) }
            return StartupFixtureCall(writer: w)
        }
        let work = Task { await controller.run(store: callStore, queue: ProcessingQueue(store: callStore, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })) }
        defer { work.cancel() }
        await waitUntil { controller.canRequestRecording }

        let (model, calendars, navigation, window, host) = try await startView(signedIn: false, storedNote: true, access: .notDetermined, store: store, recordings: controller)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        try await store.delete(try XCTUnwrap(try store.note(try XCTUnwrap(model.notes.first?.id))))
        await model.waitForNotes { $0.isEmpty }
        await MeetUITestHelpers.settle(host)
        XCTAssertEqual(navigation.route, .home); XCTAssertFalse(navigation.isCollapsed)
        let home = try MeetUITestHelpers.renderedText(HomeScreen(model: model, calendars: calendars).frame(width: 700, height: 600))
        let shell = try MeetUITestHelpers.renderedText(MeetView(model: model, calendars: calendars, navigation: navigation)
            .frame(width: MeetWindowDimensions.minimumWidth, height: MeetWindowDimensions.minimumHeight))
        XCTAssertTrue(home.contains("No meetings yet") && home.contains("New recording") && !home.contains("Welcome to Meet"))
        XCTAssertTrue(shell.contains("New recording"))
        if let button = MeetUITestHelpers.accessible(host, { $0.accessibilityLabel() == "New recording" || $0.accessibilityTitle() == "New recording" }) {
            XCTAssertTrue(button.accessibilityPerformPress())
        } else {
            model.record()
        }
        await waitUntil { controller.activeID != nil && !controller.busy }
        XCTAssertNotNil(controller.activeID)
        _ = await controller.stop()
        try await callStore.close()
    }

    private func startView(signedIn: Bool, storedNote: Bool, access: CalendarAccess, store: MeetDatabase? = nil,
                           recordings: MeetingRecording? = nil) async throws -> (MeetModel, CalendarModel, SidebarCoordinator, NSWindow, NSHostingView<AnyView>) {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00")), source = ImportSource([[]])
        await source.setAuth(signedIn ? .signedIn : .notSignedIn)
        let db = try store ?? MeetDatabase(url: nil)
        let model = MeetModel(source: source, databaseResult: .success(db), preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now }, recordings: recordings)
        let calendars = CalendarModel(source: FakeCalendarSource(access: access),
                                      preferences: CalendarPreferences(defaults: UserDefaults(suiteName: "test-startup-cal-" + UUID().uuidString)!),
                                      clock: FakeCalendarClock(now))
        await calendars.refresh(); await model.start()
        if storedNote {
            _ = try db.save(recording: syntheticRecord("restored-note", "2026-11-04T09:00:00"), transcript: "Saved synthetic transcript.")
            await model.waitForNotes { $0.count == 1 }
        }
        let navigation = SidebarCoordinator(route: .home) { false }
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: AnyView(MeetView(model: model, calendars: calendars, navigation: navigation)
            .environment(\.meetNativeControls, false)), width: MeetWindowDimensions.width, height: MeetWindowDimensions.height)
        await MeetUITestHelpers.settle(host)
        return (model, calendars, navigation, window, host)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
}

private actor StartupFixtureCall: MeetingCapture {
    private let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() {}; func resume() {}
    func meter() -> RecordingMeter { .init(elapsedUS: 100_000, paused: false, level: 0.42, warning: nil) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 100_000) }
}
