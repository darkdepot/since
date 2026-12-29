import XCTest
import Darwin
import PDFKit
import SwiftUI
@testable import MeetKit

/// Sync lives with the app, not the window; the agent channel answers
/// "starting" while Meet launches and a failed channel is reported as such;
/// calendar and Plaud failures survive a relaunch.
@MainActor final class SyncLifecycle311Tests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")

    private func eventually(_ timeout: Int = 400, _ condition: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<timeout { if await condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        let met = await condition()
        XCTAssertTrue(met)
    }
    private func suite() -> UserDefaults { UserDefaults(suiteName: "test-sync-lifecycle-" + UUID().uuidString)! }

    // MARK: App-scoped timers

    func testBackgroundWorkSyncsAndReconcilesWithoutAnyWindow() async throws {
        let db = try MeetDatabase(url: nil)
        let clock = FakeCalendarClock(now)
        let event = meetingEvent("Window closed", now.addingTimeInterval(-7200))
        let calendarSource = MeetingTestSource([event])
        let calendars = CalendarModel(source: calendarSource, preferences: CalendarPreferences(defaults: suite()), clock: clock)
        let record = try syntheticRecord("closed-window", "2026-11-10T09:00:00")
        let plaud = ImportSource([[record]])
        await plaud.setTranscript(record.id, [syntheticTranscript()])
        let model = MeetModel(source: plaud, database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86_400)),
                              timeZone: .gmt, now: { self.now })
        XCTAssertFalse(model.runsInBackground)
        // No MeetView exists: the app session alone starts the work.
        model.startBackgroundWork(calendars: calendars, general: GeneralSettingsModel.preview())
        XCTAssertTrue(model.runsInBackground)
        await eventually { await !calendarSource.reads.isEmpty }
        await eventually { await !plaud.requests.isEmpty }
        await eventually { model.notes.first?.transcriptStatus == .ready }
        await eventually { model.feedItems.contains { $0.meeting?.title == "Window closed" } }
        // A window's own run() steps aside instead of starting a second loop.
        let returned = expectation(description: "view run returns at once")
        Task { await model.run(); await calendars.run(); returned.fulfill() }
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertNotNil(calendars.preferences.lastReconcile)
    }

    // MARK: Calendar failure persistence

    func testReconcileFailureIsShownKeptAcrossRelaunchAndClearedByTryAgain() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let source = MeetingTestSource([meetingEvent("Standup", now.addingTimeInterval(-3600))])
        await source.setFailure(true)
        let clock = FakeCalendarClock(now)
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: clock)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86_400)),
                              timeZone: .gmt, now: { self.now })
        model.configureMeetings(calendars)
        await model.reconcileMeetings(startup: true)
        let failure = try XCTUnwrap(calendars.reconcileFailure)
        XCTAssertEqual(failure.date, now)
        XCTAssertFalse(failure.message.isEmpty)
        XCTAssertEqual(MeetSyncSources(model: model, calendars: calendars).issue, .calendar)

        // Relaunch: a new CalendarModel on the same defaults still knows the failure.
        let relaunched = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: clock)
        XCTAssertEqual(relaunched.reconcileFailure, failure)

        await source.setFailure(false)
        await calendars.retryReconcile?()
        XCTAssertNil(calendars.reconcileFailure)
        XCTAssertNil(CalendarPreferences(defaults: defaults).reconcileFailure)
        XCTAssertNil(MeetSyncSources(model: model, calendars: calendars).issue)
    }

    func testCancellingImportDuringReconcileDoesNotRecordOrEraseCalendarFailure() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = now.addingTimeInterval(-30 * 86_400)
        var currentNow = now
        let calendarSource = MeetingTestSource([meetingEvent("Standup", now.addingTimeInterval(-3600))])
        let clock = FakeCalendarClock(now)
        let calendars = CalendarModel(source: calendarSource, preferences: CalendarPreferences(defaults: defaults), clock: clock)
        let plaud = ImportSource([[]])
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.hasConnected = true
        let model = MeetModel(source: plaud, database: db, preferences: prefs, timeZone: .gmt, now: { currentNow })
        model.configureMeetings(calendars)

        // 1) No prior calendar failure: cancelling import while reconcile is in flight leaves no calendar failure.
        await calendarSource.pauseRead()
        model.importPeriod(from: first, through: now)
        await eventually { await calendarSource.paused }
        model.cancelImport()
        await calendarSource.releaseRead()
        await eventually { !model.busy }
        XCTAssertNil(calendars.reconcileFailure, "Cancelled reconcile must not record a calendar failure")
        XCTAssertNil(CalendarPreferences(defaults: defaults).reconcileFailure)
        XCTAssertNil(calendars.preferences.lastReconcile)
        XCTAssertNil(MeetSyncSources(model: model, calendars: calendars).issue)

        // 2) Record a real prior success date and a real prior failure.
        let lastGood = now.addingTimeInterval(60)
        currentNow = lastGood
        await model.reconcileMeetings()
        XCTAssertEqual(calendars.preferences.lastReconcile, lastGood)
        XCTAssertNil(calendars.reconcileFailure)

        let priorFailureDate = now.addingTimeInterval(120)
        currentNow = priorFailureDate
        await calendarSource.setFailure(true)
        await model.reconcileMeetings()
        let priorFailure = try XCTUnwrap(calendars.reconcileFailure)
        XCTAssertEqual(priorFailure.date, priorFailureDate)

        // 3) Cancelling import while reconcile runs preserves the prior failure message/date and lastReconcile.
        currentNow = now.addingTimeInterval(300)
        await calendarSource.setFailure(false)
        await calendarSource.pauseRead()
        model.importPeriod(from: first, through: now)
        await eventually { await calendarSource.paused }
        model.cancelImport()
        await calendarSource.releaseRead()
        await eventually { !model.busy }
        XCTAssertEqual(calendars.reconcileFailure, priorFailure, "Cancelled reconcile must keep prior failure unchanged")
        XCTAssertEqual(CalendarPreferences(defaults: defaults).reconcileFailure, priorFailure)
        XCTAssertEqual(calendars.preferences.lastReconcile, lastGood, "Cancelled reconcile must not change lastReconcile")

        // 4) Non-CancellationError thrown inside an already-cancelled task is also treated as cancelled.
        currentNow = now.addingTimeInterval(400)
        await calendarSource.setFailure(true)
        let cancelledTask = Task { await model.reconcileMeetings() }
        cancelledTask.cancel()
        await cancelledTask.value
        XCTAssertEqual(calendars.reconcileFailure, priorFailure)
        XCTAssertEqual(calendars.preferences.lastReconcile, lastGood)

        // 5) Subsequent uncancelled successful reconcile clears the prior failure.
        let recoveredDate = now.addingTimeInterval(500)
        currentNow = recoveredDate
        await calendarSource.setFailure(false)
        await model.reconcileMeetings()
        XCTAssertNil(calendars.reconcileFailure)
        XCTAssertEqual(calendars.preferences.lastReconcile, recoveredDate)
    }

    func testSecondCallerWaitingOnCancelledReconcileDoesNotRecordFailure() async throws {
        for failOnResume in [false, true] {
            let db = try MeetDatabase(url: nil)
            let defaults = suite()
            let calendarSource = MeetingTestSource([meetingEvent("Standup", now.addingTimeInterval(-3600))])
            let calendars = CalendarModel(source: calendarSource, preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
            let model = MeetModel(source: ImportSource([[]]), database: db,
                                  preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86_400)),
                                  timeZone: .gmt, now: { self.now })
            model.configureMeetings(calendars)

            await calendarSource.pauseRead()
            let first = Task { await model.reconcileMeetings() }
            await eventually { await calendarSource.paused }

            // Second uncancelled caller joins the same in-flight reconciliation pass.
            let second = Task { await model.reconcileMeetings() }
            try await Task.sleep(for: .milliseconds(25))

            if failOnResume { await calendarSource.setFailure(true) }
            first.cancel()
            await calendarSource.releaseRead()
            await first.value
            await second.value

            XCTAssertNil(calendars.reconcileFailure, "Waiter on cancelled reconcile must not record failure (failOnResume=\(failOnResume))")
            XCTAssertNil(CalendarPreferences(defaults: defaults).reconcileFailure)
            XCTAssertNil(calendars.preferences.lastReconcile)
        }
    }

    // MARK: Plaud failure persistence

    func testPlaudFailureAndUnreadableRecordingsSurviveRelaunchUntilASuccess() async throws {
        let db = try MeetDatabase(url: nil)
        let defaults = suite()
        let first = calendarDate("2026-11-01T00:00:00Z")
        let good = try syntheticRecord("plaud-good", "2026-11-09T09:00:00")
        let bad = try syntheticRecord("plaud-bad", "2026-11-09T11:00:00", title: "Unreadable one")
        let source = ImportSource([[bad, good]])
        await source.setTranscript(good.id, [syntheticTranscript()])
        await source.failTranscript(bad.id, .unreadableTranscript)
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        prefs.plaudEnabled = true
        let model = MeetModel(source: source, database: db, preferences: prefs,
                              timeZone: .gmt, now: { self.now })
        await model.sync(manual: true)
        XCTAssertEqual(model.unreadableRecordings.map(\.id), [bad.id])
        XCTAssertNil(model.plaudFailure, "A recording-scoped failure lets the sync complete")
        await source.setFailure(.network)
        await model.sync(manual: true)
        let failure = try XCTUnwrap(model.plaudFailure)
        XCTAssertEqual(failure.message, PlaudError.network.localizedDescription)
        XCTAssertEqual(MeetSyncSources(model: model, calendars: CalendarModel.preview()).issue, .plaud)

        // Relaunch on the same defaults: the failure and the unreadable recording are still listed.
        let relaunched = MeetModel(source: source, database: db, preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                   timeZone: .gmt, now: { self.now })
        XCTAssertEqual(relaunched.plaudFailure, failure)
        XCTAssertEqual(relaunched.syncError, failure.message)
        XCTAssertEqual(relaunched.unreadableRecordings.map(\.id), [bad.id])
        XCTAssertEqual(relaunched.unreadableReasons[bad.id], .unreadableTranscript)
        XCTAssertTrue(PlaudScreen(model: relaunched).failureDescription(relaunched.unreadableRecordings[0]).contains("Unreadable one"))

        // The next good sync retries the kept recording and clears both.
        await source.setFailure(nil)
        await source.clearTranscriptFailure(bad.id)
        await source.setTranscript(bad.id, [syntheticTranscript("Readable now.")])
        await relaunched.sync(manual: true)
        XCTAssertNil(relaunched.plaudFailure)
        XCTAssertTrue(relaunched.unreadableRecordings.isEmpty)
        let reread = DefaultsFeedPreferences(defaults: defaults, now: first)
        XCTAssertNil(reread.plaudFailure)
        XCTAssertTrue(reread.unreadableRecordings.isEmpty)
    }

    func testStoredUnreadableKeepsEveryRecordingScopedReason() throws {
        let record = try syntheticRecord("reason", "2026-11-09T11:00:00")
        for error in [PlaudError.unreadableTranscript, .incompleteTranscript, .timeout, .processFailed, .outputTooLarge, .recordingNotFound] {
            let stored = StoredUnreadableRecording(record, reason: error)
            let decoded = try JSONDecoder().decode(StoredUnreadableRecording.self, from: JSONEncoder().encode(stored))
            XCTAssertEqual(decoded.error, error)
            XCTAssertEqual(decoded.recording, record)
        }
    }

    // MARK: Settings and sidebar

    func testSettingsAndSidebarShowABrokenSourceQuietly() async throws {
        let db = try MeetDatabase(url: nil)
        let source = MeetingTestSource([])
        await source.setFailure(true)
        let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: suite()), clock: FakeCalendarClock(now))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
        let sources = MeetSyncSources(model: model, calendars: calendars)
        let healthy = try renderedText(MeetAppSidebar(settings: .constant(false), section: .constant(.general), syncIssue: sources.issue).frame(height: 700))
        XCTAssertFalse(healthy.contains("error") || healthy.contains("offline"), healthy)
        model.configureMeetings(calendars)
        await model.reconcileMeetings()
        let sidebar = try renderedText(MeetAppSidebar(settings: .constant(false), section: .constant(.general),
                                                      syncIssue: MeetSyncSources(model: model, calendars: calendars).issue).frame(height: 700))
        XCTAssertTrue(sidebar.contains("Calendar error"), sidebar)
        let general = try renderedText(GeneralScreen(model: GeneralSettingsModel.preview(),
                                                     sync: MeetSyncSources(model: model, calendars: calendars)).frame(width: 700))
        for text in ["Sync", "Calendar", "Failed ", "Try again", "Plaud"] { XCTAssertTrue(general.contains(text), text + " in " + general) }
    }

    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false).environment(\.meetPreviewState, .normal)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }
}

/// Starting and failed channel states through a real socket. Client calls run off the main actor: the
/// app side answers on it.
@MainActor final class AgentConnection311Tests: XCTestCase {
    private func directory(_ prefix: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(prefix + UUID().uuidString.prefix(8))
    }
    private func code(_ directory: URL) async -> String? {
        await Task.detached { () -> String? in
            do { return try AgentSocketClient(directory: directory).request(["operation": "ping"])["ok"] as? Bool == true ? "ok" : "not ok" }
            catch let error as AgentChannelError { return error.code }
            catch { return "other" }
        }.value
    }

    func testChannelAnswersStartingUntilTheAppServesThenSucceeds() async throws {
        let dir = directory("c-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lease = try AgentInstanceLock(directory: dir)
        let connection = AgentConnection(lease: lease)
        defer { connection.stop() }
        XCTAssertEqual(connection.state, .starting)
        XCTAssertEqual(AgentInstanceLock.published(in: dir), .starting)
        let early = await code(dir)
        XCTAssertEqual(early, "since_starting")
        connection.serve { _ in AgentChannel.pingResponse }
        XCTAssertEqual(connection.state, .ready)
        XCTAssertEqual(AgentInstanceLock.published(in: dir), .ready)
        let ready = await code(dir)
        XCTAssertEqual(ready, "ok")
    }

    func testStaleSocketWhileStartingIsNotOpenMeet() async throws {
        let dir = directory("b-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lease = try AgentInstanceLock(directory: dir)
        // The last run's agent.sock is still on disk; nobody listens on it yet.
        let path = dir.appendingPathComponent("agent.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        close(fd)
        let before = await code(dir)
        XCTAssertEqual(before, "open_since", "Nothing published yet: the lock alone does not claim a running app")
        lease.publish(.starting)
        let starting = await code(dir)
        XCTAssertEqual(starting, "since_starting")
        XCTAssertTrue(AgentChannelError.starting("Meet Dev").message.hasPrefix("Meet Dev is starting. Retry in a few seconds"))
    }

    func testFailedStartIsReportedToTheHelperAndToSettingsAndRetries() async throws {
        let dir = directory("f-")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lease = try AgentInstanceLock(directory: dir)
        // A stale, unremovable agent.sock (a folder in its place) breaks the bind.
        let blocker = dir.appendingPathComponent("agent.sock")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        let connection = AgentConnection(lease: lease)
        defer { connection.stop() }
        let reason = try XCTUnwrap(connection.failure)
        XCTAssertTrue(reason.contains("agent.sock"), reason)
        XCTAssertEqual(AgentInstanceLock.published(in: dir), .failed(reason))
        let error = await Task.detached { () -> AgentChannelError? in
            do { _ = try AgentSocketClient(directory: dir).request(["operation": "ping"]); return nil }
            catch { return error as? AgentChannelError }
        }.value
        // A folder where agent.sock belongs: the helper names the failed channel, never "open Meet".
        XCTAssertEqual(error?.code, "agent_unavailable")

        // Settings › General shows it, with Try again; once the path is free the retry serves.
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        XCTAssertEqual(MeetSyncSources(model: model, calendars: CalendarModel.preview(), agent: connection).issue, .agent)
        try FileManager.default.removeItem(at: blocker)
        connection.serve { _ in AgentChannel.pingResponse }
        XCTAssertNotNil(connection.failure, "serve never hides a failed start")
        connection.retry()
        XCTAssertEqual(connection.state, .ready)
        let ok = await code(dir)
        XCTAssertEqual(ok, "ok")
        XCTAssertNil(MeetSyncSources(model: model, calendars: CalendarModel.preview(), agent: connection).issue)
    }

    func testPathTooLongFailsWithAgentUnavailable() async throws {
        let base = directory("l-")
        let dir = base.appendingPathComponent(String(repeating: "x", count: 90))
        defer { try? FileManager.default.removeItem(at: base) }
        let lease = try AgentInstanceLock(directory: dir)
        let connection = AgentConnection(lease: lease)
        XCTAssertNotNil(connection.failure)
        let result = await code(dir)
        XCTAssertEqual(result, "agent_unavailable")
        let message = await Task.detached { () -> String in
            do { _ = try AgentSocketClient(directory: dir).request(["operation": "ping"]); return "" }
            catch { return error.localizedDescription }
        }.value
        XCTAssertTrue(message.contains("is running, but its agent connection is not available"), message)
        XCTAssertTrue(message.contains("Settings › General"), message)
    }

    func testDeadOrForeignProcessInTheLockReadsAsClosed() async throws {
        let dir = directory("d-")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = dir.appendingPathComponent("agent.lock")
        // A pid no process has.
        try Data(#"{"pid":2147483000,"path":"/Applications/Meet.app/Contents/MacOS/Meet","state":"starting"}"#.utf8).write(to: lock)
        XCTAssertNil(AgentInstanceLock.published(in: dir))
        var closed = await code(dir)
        XCTAssertEqual(closed, "open_since")
        // A live pid of another program (a reused pid) is not Meet either.
        try Data(#"{"pid":\#(getpid()),"path":"/Applications/Other.app/Contents/MacOS/Other","state":"starting"}"#.utf8).write(to: lock)
        XCTAssertNil(AgentInstanceLock.published(in: dir))
        closed = await code(dir)
        XCTAssertEqual(closed, "open_since")
    }
}
