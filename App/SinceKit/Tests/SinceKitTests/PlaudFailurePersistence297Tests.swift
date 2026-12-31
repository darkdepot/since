import XCTest
import SwiftUI
@testable import MeetKit

@MainActor final class PlaudFailurePersistence297Tests: XCTestCase {
    private let now = calendarDate("2026-12-23T12:00:00Z")

    private func suite() -> UserDefaults { UserDefaults(suiteName: "test-plaud-failure-" + UUID().uuidString)! }

    private func renderFlat<V: View>(_ view: V) throws -> String {
        try renderedScreenText(
            view.environment(\.meetNativeControls, false)
                .environment(\.meetPreviewState, .normal)
                .environment(\.colorScheme, .light)
        ).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    // MARK: Import without connection records no Plaud failure and keeps the calm hint

    func testImportWithoutConnectionRecordsNoFailureAndKeepsDisabledImportHint() async throws {
        let disabledHint = "Connect Plaud to import older recordings."
        for error in [PlaudError.notSignedIn, .toolMissing, .nodeMissing] {
            let defaults = suite()
            let first = now.addingTimeInterval(-86_400)
            let source = ImportSource([[]])
            await source.setAuth(.notSignedIn)
            await source.setFailure(error)
            let db = try MeetDatabase(url: nil)
            let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
            preferences.plaudEnabled = true
            let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
            let calendars = CalendarModel.preview()

            await model.performImport(from: first, through: now)

            XCTAssertNil(model.importMessage, "Unconnected import must not set dead import message for \(error)")
            XCTAssertEqual(model.plaudSyncState, .notConnected, "State must remain .notConnected for \(error)")
            XCTAssertNil(model.plaudFailure, "Must not record sync failure for \(error)")
            XCTAssertNil(preferences.plaudFailure, "Must not persist sync failure for \(error)")
            XCTAssertNil(model.syncError, "Must not set syncError for \(error)")
            XCTAssertNil(MeetSyncSources(model: model, calendars: calendars).issue, "Sidebar must stay calm for \(error)")
            let button = MeetMeetingsSyncButton(model: model)
            XCTAssertFalse(button.hasError, "Sync button must not show error dot for \(error)")
            XCTAssertEqual(button.accessibilityValue, "")

            let plaudText = try renderFlat(PlaudScreen(model: model).frame(width: 700, height: 700))
            XCTAssertTrue(plaudText.contains(disabledHint), "Import card must keep hint under disabled Import button for \(error): \(plaudText)")
        }
    }

    // MARK: Startup does not erase a real persisted failure before success

    func testFirstSignInNetworkFailureSurvivesRelaunchAndNotSignedInStartupUntilSyncSucceeds() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)

        let failingSignIn = SignInFailureSource(signInError: .network, auth: .notSignedIn)
        let firstPrefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        firstPrefs.plaudEnabled = true
        let firstLaunch = MeetModel(source: failingSignIn, database: db,
                                    preferences: firstPrefs,
                                    timeZone: .gmt, now: { self.now })
        await firstLaunch.connect()

        let expectedFailure = try XCTUnwrap(firstLaunch.plaudFailure)
        XCTAssertEqual(expectedFailure.message, PlaudError.network.localizedDescription)
        XCTAssertEqual(firstLaunch.plaudSyncState, .failed(expectedFailure))
        XCTAssertEqual(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure, expectedFailure)

        // Relaunch on the same defaults where authentication() reports .notSignedIn.
        let relaunchSource = ImportSource([[]])
        await relaunchSource.setAuth(.notSignedIn)
        let relaunched = MeetModel(source: relaunchSource, database: db,
                                   preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                   timeZone: .gmt, now: { self.now })
        await relaunched.start()

        XCTAssertEqual(relaunched.plaudFailure, expectedFailure, "Startup with .notSignedIn must not erase real failure")
        XCTAssertEqual(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure, expectedFailure)
        XCTAssertEqual(relaunched.plaudSyncState, .failed(expectedFailure))
        XCTAssertEqual(relaunched.syncError, PlaudError.network.localizedDescription)

        let calendars = CalendarModel.preview()
        let sources = MeetSyncSources(model: relaunched, calendars: calendars)
        XCTAssertEqual(sources.issue, .plaud)
        let generalText = try renderFlat(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700))
        XCTAssertTrue(generalText.contains("Last sync failed ") && generalText.contains(PlaudError.network.localizedDescription),
                      "Settings › General › Sync must display the persisted failure: \(generalText)")
        let button = MeetMeetingsSyncButton(model: relaunched)
        XCTAssertTrue(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "Sync failed: \(PlaudError.network.localizedDescription)")

        // Successful sync clears the failure everywhere.
        await relaunchSource.setAuth(.signedIn)
        await relaunched.sync(manual: true)
        XCTAssertNil(relaunched.plaudFailure)
        XCTAssertNil(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure)
        XCTAssertEqual(relaunched.plaudSyncState, .ready)
        XCTAssertNil(relaunched.syncError)
        XCTAssertNil(MeetSyncSources(model: relaunched, calendars: calendars).issue)
        XCTAssertFalse(MeetMeetingsSyncButton(model: relaunched).hasError)
    }

    // MARK: Expired or lost sign-in on a previously connected Mac records sync failure at startup

    func testStartupExpiredAuthenticationOnPreviouslyConnectedMacRecordsFailureImmediately() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)
        let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
        preferences.hasConnected = true

        let source = ImportSource([[]])
        await source.setAuth(.expired)
        let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
        let calendars = CalendarModel.preview()

        await model.start()

        let expectedMessage = PlaudError.authenticationExpired.localizedDescription
        XCTAssertEqual(expectedMessage, "Sign in to Plaud again.")
        let failure = try XCTUnwrap(model.plaudFailure)
        XCTAssertEqual(failure.message, expectedMessage)
        XCTAssertEqual(model.plaudSyncState, .failed(failure))
        XCTAssertEqual(preferences.plaudFailure, failure)
        XCTAssertEqual(model.syncError, expectedMessage)
        XCTAssertEqual(model.authentication, .expired)

        let sources = MeetSyncSources(model: model, calendars: calendars)
        XCTAssertEqual(sources.issue, .plaud)
        let button = MeetMeetingsSyncButton(model: model)
        XCTAssertTrue(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "Sync failed: \(expectedMessage)")
        XCTAssertEqual(button.tooltip, "Sync now\n\(expectedMessage)")

        let plaudText = try renderFlat(PlaudScreen(model: model).frame(width: 700, height: 700))
        XCTAssertTrue(plaudText.contains("Sign in to Plaud again"), "Settings › Plaud must keep Sign in to Plaud again: \(plaudText)")
        let generalText = try renderFlat(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700))
        XCTAssertTrue(generalText.contains("Last sync failed ") && generalText.contains(expectedMessage),
                      "Settings › General › Sync must show expired sign-in failure: \(generalText)")
    }

    func testStartupNotSignedInOnPreviouslyConnectedMacMatchesSyncFailureMessage() async throws {
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)

        // Reference: what sync() records when Plaud reports .notSignedIn on a previously connected Mac.
        let syncDefaults = suite()
        let syncPrefs = DefaultsFeedPreferences(defaults: syncDefaults, now: first)
        syncPrefs.hasConnected = true
        let syncSource = ImportSource([[]])
        await syncSource.setFailure(.notSignedIn)
        let syncModel = MeetModel(source: syncSource, database: db, preferences: syncPrefs, timeZone: .gmt, now: { self.now })
        await syncModel.sync(manual: true)
        let syncFailureMessage = try XCTUnwrap(syncModel.plaudFailure?.message)

        // Under test: start() when authentication() returns .notSignedIn on a previously connected Mac.
        let startDefaults = suite()
        let startPrefs = DefaultsFeedPreferences(defaults: startDefaults, now: first)
        startPrefs.hasConnected = true
        let startSource = ImportSource([[]])
        await startSource.setAuth(.notSignedIn)
        let startModel = MeetModel(source: startSource, database: db, preferences: startPrefs, timeZone: .gmt, now: { self.now })
        await startModel.start()

        let startFailure = try XCTUnwrap(startModel.plaudFailure)
        XCTAssertEqual(startFailure.message, syncFailureMessage)
        XCTAssertEqual(startModel.plaudSyncState, .failed(startFailure))
        XCTAssertEqual(startPrefs.plaudFailure, startFailure)
        XCTAssertEqual(startModel.syncError, syncFailureMessage)
        XCTAssertEqual(startModel.authentication, .expired)
        XCTAssertEqual(MeetSyncSources(model: startModel, calendars: CalendarModel.preview()).issue, .plaud)
        let button = MeetMeetingsSyncButton(model: startModel)
        XCTAssertTrue(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "Sync failed: \(syncFailureMessage)")
    }

    // MARK: Cancelling import preserves prior failure everywhere (or stays clean without one)

    func testCancellingImportPreservesExistingFailureAcrossAllWindowSurfaces() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)
        let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
        preferences.hasConnected = true

        let source = CancellableImportSource()
        let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
        let calendars = CalendarModel.preview()

        // First create a real persisted failure.
        await source.setMode(.fail(.network))
        await model.sync(manual: true)
        let failure = try XCTUnwrap(model.plaudFailure)
        XCTAssertEqual(model.plaudSyncState, .failed(failure))

        // Start period import and cancel it via PlaudError.cancelled and via CancellationError.
        for cancelMode in [CancellableImportSource.Mode.cancelWithPlaudError, .cancelWithTaskCancellation] {
            await source.setMode(cancelMode)
            if cancelMode == .cancelWithTaskCancellation {
                model.importPeriod(from: first, through: now)
                await source.waitUntilEntered()
                model.cancelImport()
                await waitUntil { !model.busy }
            } else {
                await model.performImport(from: first, through: now)
            }

            XCTAssertEqual(model.importMessage, "Import cancelled. Saved meetings are kept.")
            XCTAssertEqual(model.plaudFailure, failure)
            XCTAssertEqual(preferences.plaudFailure, failure)
            XCTAssertEqual(model.plaudSyncState, .failed(failure))
            XCTAssertEqual(model.syncError, failure.message)

            let plaudScreen = PlaudScreen(model: model)
            XCTAssertEqual(plaudScreen.connectionStatus, .failed)
            XCTAssertTrue(plaudScreen.statusDetail.contains(failure.message))
            let sources = MeetSyncSources(model: model, calendars: calendars)
            XCTAssertEqual(sources.issue, .plaud)
            let generalText = try renderFlat(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700))
            XCTAssertTrue(generalText.contains("Last sync failed ") && generalText.contains(failure.message))
            let button = MeetMeetingsSyncButton(model: model)
            XCTAssertTrue(button.hasError)
            XCTAssertEqual(button.accessibilityValue, "Sync failed: \(failure.message)")
            XCTAssertEqual(button.tooltip, "Sync now\n\(failure.message)")
        }
    }

    func testCancellingImportWithoutPriorFailureShowsNoFailureAnywhere() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)
        let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
        preferences.hasConnected = true

        let source = CancellableImportSource()
        let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
        let calendars = CalendarModel.preview()

        await source.setMode(.cancelWithPlaudError)
        await model.performImport(from: first, through: now)

        XCTAssertEqual(model.importMessage, "Import cancelled. Saved meetings are kept.")
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(preferences.plaudFailure)
        XCTAssertEqual(model.plaudSyncState, .ready)
        XCTAssertNil(model.syncError)
        XCTAssertNotEqual(PlaudScreen(model: model).connectionStatus, .failed)
        let sources = MeetSyncSources(model: model, calendars: calendars)
        XCTAssertNil(sources.issue)
        let button = MeetMeetingsSyncButton(model: model)
        XCTAssertFalse(button.hasError)
        XCTAssertEqual(button.accessibilityValue, "")
    }

    // MARK: Fresh Mac without connection stays calm across relaunch

    func testUnconnectedMacWithNoActionsStaysCalmAcrossRelaunch() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let db = try MeetDatabase(url: nil)
        let source = ImportSource([[]])
        await source.setAuth(.notSignedIn)
        let calendars = CalendarModel.preview()

        let firstPrefs = DefaultsFeedPreferences(defaults: defaults, now: first)
        firstPrefs.plaudEnabled = true
        let firstLaunch = MeetModel(source: source, database: db,
                                    preferences: firstPrefs,
                                    timeZone: .gmt, now: { self.now })
        await firstLaunch.start()

        let relaunched = MeetModel(source: source, database: db,
                                   preferences: DefaultsFeedPreferences(defaults: defaults, now: first),
                                   timeZone: .gmt, now: { self.now })
        await relaunched.start()

        for model in [firstLaunch, relaunched] {
            XCTAssertEqual(model.plaudSyncState, .notConnected)
            XCTAssertNil(model.plaudFailure)
            XCTAssertNil(model.syncError)
            XCTAssertNil(model.importMessage)
            XCTAssertNotEqual(PlaudScreen(model: model).connectionStatus, .failed)
            let sources = MeetSyncSources(model: model, calendars: calendars)
            XCTAssertNil(sources.issue)
            let button = MeetMeetingsSyncButton(model: model)
            XCTAssertFalse(button.hasError)
            XCTAssertEqual(button.accessibilityValue, "")
            let generalText = try renderFlat(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700))
            XCTAssertTrue(generalText.contains("Sign in to Plaud in Settings › Integrations."))
            XCTAssertFalse(generalText.contains("Failed ") || generalText.contains("Last sync failed "))
        }
        XCTAssertNil(DefaultsFeedPreferences(defaults: defaults, now: first).plaudFailure)
    }

    func testDatabaseUnavailableDoesNotRecordPlaudSyncFailure() async throws {
        let defaults = suite()
        let first = now.addingTimeInterval(-86_400)
        let preferences = DefaultsFeedPreferences(defaults: defaults, now: first)
        preferences.hasConnected = true
        let dbError = NSError(domain: "PlaudFailurePersistenceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Synthetic database open failure"])
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .failure(dbError), preferences: preferences, timeZone: .gmt, now: { self.now })

        await model.sync(manual: true)
        XCTAssertEqual(model.syncError, dbError.localizedDescription)
        XCTAssertNil(model.plaudFailure)
        XCTAssertNil(preferences.plaudFailure)
        XCTAssertEqual(model.plaudSyncState, .ready)
        XCTAssertNil(MeetSyncSources(model: model, calendars: CalendarModel.preview()).issue)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }
}

private actor SignInFailureSource: PlaudSource {
    let signInError: PlaudError
    let auth: PlaudAuthentication
    init(signInError: PlaudError, auth: PlaudAuthentication) {
        self.signInError = signInError; self.auth = auth
    }
    func authentication() async throws -> PlaudAuthentication { auth }
    func signIn() async throws { throw signInError }
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage { PlaudRecordingsPage(data: [], page: 1, pageSize: 20) }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage { .processing }
}

private actor CancellableImportSource: PlaudSource {
    enum Mode: Equatable { case fail(PlaudError), cancelWithPlaudError, cancelWithTaskCancellation }
    private var mode: Mode = .cancelWithPlaudError
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?

    func setMode(_ mode: Mode) { self.mode = mode; entered = false; enteredWaiter = nil }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }
    func authentication() async throws -> PlaudAuthentication { .signedIn }
    func signIn() async throws {}
    func recordings(_ request: PlaudListRequest) async throws -> PlaudRecordingsPage {
        switch mode {
        case .fail(let error):
            throw error
        case .cancelWithPlaudError:
            throw PlaudError.cancelled
        case .cancelWithTaskCancellation:
            entered = true
            enteredWaiter?.resume(); enteredWaiter = nil
            try await Task.sleep(for: .seconds(10))
            return PlaudRecordingsPage(data: [], page: 1, pageSize: 20)
        }
    }
    func transcript(recordingID: String, cursor: String?, limit: Int) async throws -> PlaudTranscriptPage { .processing }
}
