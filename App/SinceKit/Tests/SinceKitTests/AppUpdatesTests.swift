import XCTest
import SinceCapture
import SinceCore
@testable import SinceMeetings
@testable import SinceAnalysis
@testable import SinceKit

@MainActor final class AppUpdatesTests: XCTestCase {
    private var root: URL!

    /// Synthetic 32-byte base64 fixture (not a real cryptographic key).
    private var syntheticPublicKey: String {
        Data(repeating: 0x42, count: 32).base64EncodedString()
    }

    private let syntheticFeedURL = "https://updates.example.com/since/appcast.xml"

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AppUpdatesTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    private func appRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SinceKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SinceKit
            .deletingLastPathComponent() // Since
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for condition")
    }

    private func makeHarness(
        requestOverride: (() async -> RecordingDevices)? = nil
    ) async throws -> RecordingQuitTestHarness {
        let suite = "AppUpdatesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return try await RecordingQuitTestHarness.make(
            root: root,
            defaults: defaults,
            requestOverride: requestOverride
        )
    }

    // MARK: 1. Enablement rules (no feed, no key, Debug, unit testing, full config)

    func testConfigurationDisabledWithoutFeedURL() {
        let missing = AppUpdateConfiguration.resolve(
            infoDictionary: [AppUpdateConfiguration.publicEDKey: syntheticPublicKey],
            isDebug: false
        )
        XCTAssertNil(missing)

        for badFeed in ["", "   \n ", "$(SPARKLE_FEED_URL)", "http://updates.example.com/appcast.xml", "ftp://updates.example.com/appcast.xml", "https://", "https://updates.example.com/app cast.xml"] {
            let resolved = AppUpdateConfiguration.resolve(
                infoDictionary: [
                    AppUpdateConfiguration.feedURLKey: badFeed,
                    AppUpdateConfiguration.publicEDKey: syntheticPublicKey,
                ],
                isDebug: false
            )
            XCTAssertNil(resolved, "Expected feed '\(badFeed)' to disable updates")
        }
    }

    func testConfigurationDisabledWithoutValidPublicKey() {
        let missing = AppUpdateConfiguration.resolve(
            infoDictionary: [AppUpdateConfiguration.feedURLKey: syntheticFeedURL],
            isDebug: false
        )
        XCTAssertNil(missing)

        let shortKey = Data(repeating: 0x42, count: 16).base64EncodedString()
        let longKey = Data(repeating: 0x42, count: 33).base64EncodedString()
        for badKey in ["", "   ", "$(SPARKLE_PUBLIC_ED_KEY)", "not-valid-base64!!!", shortKey, longKey] {
            let resolved = AppUpdateConfiguration.resolve(
                infoDictionary: [
                    AppUpdateConfiguration.feedURLKey: syntheticFeedURL,
                    AppUpdateConfiguration.publicEDKey: badKey,
                ],
                isDebug: false
            )
            XCTAssertNil(resolved, "Expected key '\(badKey)' to disable updates")
        }
    }

    func testConfigurationAlwaysDisabledInDebugAndUnitTestsEvenWhenFullyConfigured() {
        let info: [String: Any] = [
            AppUpdateConfiguration.feedURLKey: syntheticFeedURL,
            AppUpdateConfiguration.publicEDKey: syntheticPublicKey,
        ]
        XCTAssertNil(AppUpdateConfiguration.resolve(infoDictionary: info, isDebug: true, isUnitTesting: false))
        XCTAssertNil(AppUpdateConfiguration.resolve(infoDictionary: info, isDebug: false, isUnitTesting: true))
        XCTAssertNil(AppUpdateConfiguration.resolve(infoDictionary: nil, isDebug: false, isUnitTesting: false))
    }

    func testConfigurationEnabledInReleaseWithValidHTTPSFeedAndPublicKey() throws {
        let info: [String: Any] = [
            AppUpdateConfiguration.feedURLKey: "  \(syntheticFeedURL)  \n",
            AppUpdateConfiguration.publicEDKey: "  \(syntheticPublicKey)  ",
        ]
        let config = try XCTUnwrap(AppUpdateConfiguration.resolve(infoDictionary: info, isDebug: false, isUnitTesting: false))
        XCTAssertEqual(config.feedURL.absoluteString, syntheticFeedURL)
        XCTAssertEqual(config.publicEDKey, syntheticPublicKey)
    }

    // MARK: 2. Relaunch postponement across idle, recording, pause, saving, save completion, and quit cancel

    func testNoRecordingProceedsImmediatelyWithoutPostponing() async throws {
        let h = try await makeHarness()
        defer { h.work.cancel() }

        var resumed = 0
        let postponed = h.model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumed += 1 }
        XCTAssertFalse(postponed)
        XCTAssertFalse(h.model.updateRelaunchCoordinator.hasPostponedRelaunch)
        XCTAssertEqual(resumed, 0)

        try await h.tearDown()
    }

    func testRecordingPauseSavingAndCompletionPostponeAndResumeOnce() async throws {
        let h = try await makeHarness()
        let (controller, model, calls) = (h.controller, h.model, h.calls)
        defer { h.work.cancel() }

        let id = await controller.start(CalendarMeeting(event: meetingEvent("Harbor", Date())))
        XCTAssertNotNil(id)
        let call = try XCTUnwrap(calls().last)

        // Active recording -> postponed.
        var resumedActive = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumedActive += 1 })
        XCTAssertTrue(model.updateRelaunchCoordinator.hasPostponedRelaunch)
        XCTAssertEqual(resumedActive, 0)

        // Paused recording -> still postponed, handler not invoked.
        await controller.togglePause()
        XCTAssertTrue(controller.progress.paused)
        var resumedPaused = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumedPaused += 1 })
        XCTAssertEqual(resumedActive, 0)
        XCTAssertEqual(resumedPaused, 0)

        // Saving in flight -> still postponed and NOT resumed until save completes.
        await call.holdNextStop()
        let stopTask = Task { await controller.stop() }
        for _ in 0..<200 {
            if await call.stopEntered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(controller.isStopping)
        var resumedSaving = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumedSaving += 1 })
        XCTAssertEqual(resumedSaving, 0)

        // End of saving -> resumes exactly once and clears pending handler.
        await call.releaseStop()
        _ = await stopTask.value
        XCTAssertNil(controller.activeID)
        XCTAssertFalse(controller.isStopping)
        XCTAssertEqual(resumedSaving, 1)
        XCTAssertFalse(model.updateRelaunchCoordinator.hasPostponedRelaunch)

        // Extra notifications must never double-invoke, and subsequent relaunch proceeds immediately.
        model.updateRelaunchCoordinator.recordingProtectionChanged()
        XCTAssertEqual(resumedSaving, 1)
        XCTAssertFalse(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumedSaving += 100 })
        XCTAssertEqual(resumedSaving, 1)

        try await h.tearDown()
    }

    func testFailedStopKeepsRelaunchPostponedUntilRetrySucceeds() async throws {
        let h = try await makeHarness()
        let (controller, model, calls) = (h.controller, h.model, h.calls)
        defer { h.work.cancel() }

        let id = await controller.start(CalendarMeeting(event: meetingEvent("Bay", Date())))
        XCTAssertNotNil(id)
        let call = try XCTUnwrap(calls().last)

        var resumed = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumed += 1 })

        await call.failNextStop()
        let failedOutcome = await controller.stop()
        XCTAssertNil(failedOutcome)
        XCTAssertNotNil(controller.activeID)
        XCTAssertFalse(controller.isStopping)
        XCTAssertEqual(resumed, 0, "Failed save must NOT trigger update relaunch")
        XCTAssertTrue(model.updateRelaunchCoordinator.hasPostponedRelaunch)

        // Retrying stop succeeds -> now the postponed relaunch fires.
        let savedOutcome = await controller.stop()
        XCTAssertEqual(savedOutcome, .saved)
        XCTAssertEqual(resumed, 1)
        XCTAssertFalse(model.updateRelaunchCoordinator.hasPostponedRelaunch)

        try await h.tearDown()
    }

    func testFailedRecordingStartResumesPostponedRelaunch() async throws {
        var releaseRequest: CheckedContinuation<RecordingDevices, Never>?
        let denied = RecordingDevices(microphones: [], outputs: [], microphoneAccess: .denied, macAccess: 0)
        let h = try await makeHarness {
            await withCheckedContinuation { releaseRequest = $0 }
        }
        let (controller, model) = (h.controller, h.model)
        defer { h.work.cancel() }

        let startTask = Task { await controller.start(CalendarMeeting(event: meetingEvent("Creek", Date()))) }
        try await waitUntil { controller.busy && releaseRequest != nil }

        var resumed = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumed += 1 })
        XCTAssertEqual(resumed, 0)

        releaseRequest?.resume(returning: denied)
        let started = await startTask.value
        XCTAssertNil(started)
        XCTAssertFalse(controller.busy)
        XCTAssertEqual(resumed, 1)

        try await h.tearDown()
    }

    func testCancellingQuitDuringRecordingPreservesRecordingAndDoesNotBreakNextUpdateAttempt() async throws {
        let h = try await makeHarness()
        let (controller, model, presenter) = (h.controller, h.model, h.presenter)
        defer { h.work.cancel() }

        let id = await controller.start(CalendarMeeting(event: meetingEvent("Fjord", Date())))
        XCTAssertNotNil(id)

        // Case A: Sparkle postpones relaunch, user also tries to quit and cancels ->
        // recording stays active and postponed relaunch still fires once stop saves.
        var resumed = 0
        XCTAssertTrue(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumed += 1 })

        var quitReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { quitReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 1)
        presenter.tapCancel()
        XCTAssertEqual(quitReplies, [false])
        XCTAssertEqual(controller.activeID, id)
        XCTAssertEqual(resumed, 0)
        XCTAssertTrue(model.updateRelaunchCoordinator.hasPostponedRelaunch)

        // Case B: Another direct quit attempt (e.g. a Sparkle restart path that bypassed
        // shouldPostponeRelaunch) is still intercepted by quit protection; cancelling it
        // leaves the coordinator clean for the next update attempt.
        var directQuitReplies: [Bool] = []
        XCTAssertEqual(model.requestTermination { directQuitReplies.append($0) }, .terminateLater)
        XCTAssertEqual(presenter.presentCount, 2)
        presenter.tapCancel()
        XCTAssertEqual(directQuitReplies, [false])
        XCTAssertEqual(model.quitCoordinator.state, .idle)

        // Stopping and saving now resumes the postponed update cleanly, and a subsequent
        // update relaunch / termination succeeds without blockage.
        _ = await controller.stop()
        XCTAssertEqual(resumed, 1)
        XCTAssertFalse(model.updateRelaunchCoordinator.shouldPostponeRelaunch { resumed += 10 })
        XCTAssertEqual(model.requestTermination { _ in }, .terminateNow)

        try await h.tearDown()
    }

    func testAbortedUpdateCycleClearsStalePostponedHandler() {
        var protected = true
        let coordinator = AppUpdateRelaunchCoordinator(isRecordingProtected: { protected })

        var staleResumed = 0
        XCTAssertTrue(coordinator.shouldPostponeRelaunch { staleResumed += 1 })
        coordinator.updateCycleFinished()
        XCTAssertFalse(coordinator.hasPostponedRelaunch)

        protected = false
        coordinator.recordingProtectionChanged()
        XCTAssertEqual(staleResumed, 0, "Aborted cycle handler must not fire after recording ends")

        // Next update cycle works normally when recording starts again.
        protected = true
        var nextResumed = 0
        XCTAssertTrue(coordinator.shouldPostponeRelaunch { nextResumed += 1 })
        protected = false
        coordinator.recordingProtectionChanged()
        XCTAssertEqual(nextResumed, 1)
    }

    // MARK: 3. Info.plist, Base.xcconfig, Xcode project, and THIRD_PARTY_NOTICES contracts

    func testBuildSettingsInfoPlistAndProjectPinSparkleWithoutSecrets() throws {
        let root = appRoot()

        let plistData = try Data(contentsOf: root.appendingPathComponent("SinceApp/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)")
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)")
        XCTAssertEqual(plist[AppUpdateConfiguration.feedURLKey] as? String, "$(SPARKLE_FEED_URL)")
        XCTAssertEqual(plist[AppUpdateConfiguration.publicEDKey] as? String, "$(SPARKLE_PUBLIC_ED_KEY)")
        XCTAssertEqual(plist[AppUpdateConfiguration.enableAutomaticChecksKey] as? Bool, true)
        XCTAssertEqual(plist[AppUpdateConfiguration.automaticallyUpdateKey] as? Bool, true)
        XCTAssertEqual(plist[AppUpdateConfiguration.enableSystemProfilingKey] as? Bool, false)

        let xcconfig = try String(contentsOf: root.appendingPathComponent("Config/Base.xcconfig"), encoding: .utf8)
        let settings = Dictionary(uniqueKeysWithValues: xcconfig.components(separatedBy: .newlines).compactMap { line -> (String, String)? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("//"), let eq = trimmed.firstIndex(of: "=") else { return nil }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            return (key, value)
        })
        XCTAssertFalse((settings["MARKETING_VERSION"] ?? "").isEmpty, "Base.xcconfig must define MARKETING_VERSION")
        XCTAssertGreaterThan(Int(settings["CURRENT_PROJECT_VERSION"] ?? "") ?? 0, 0, "Base.xcconfig must define a positive integer CURRENT_PROJECT_VERSION")
        XCTAssertEqual(settings["SPARKLE_FEED_URL"], "")
        XCTAssertEqual(settings["SPARKLE_PUBLIC_ED_KEY"], "")

        let pbxproj = try String(contentsOf: root.appendingPathComponent("Since.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(pbxproj.contains(#"repositoryURL = "https://github.com/sparkle-project/Sparkle";"#))
        XCTAssertTrue(pbxproj.contains("kind = exactVersion;"))
        XCTAssertTrue(pbxproj.contains("version = 2.11.1;"))
        XCTAssertTrue(pbxproj.contains("productName = Sparkle;"))
        // since-mcp target must not link Sparkle.
        XCTAssertTrue(pbxproj.contains("packageProductDependencies = (B00000000000000000000071);"))

        let noticesURL = try XCTUnwrap(DSIcon.bundle.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt"))
        let notices = try String(contentsOf: noticesURL, encoding: .utf8)
        for required in [
            "Package:  sparkle",
            "Version:  2.11.1",
            "https://github.com/sparkle-project/Sparkle",
            "Andy Matuschak",
            "EXTERNAL LICENSES",
            "Colin Percival",
            "Yuta Mori",
            "Orson Peters",
            "Mark Hamlin",
        ] {
            XCTAssertTrue(notices.contains(required), "Missing Sparkle notice '\(required)' in THIRD_PARTY_NOTICES.txt")
        }
    }
}
