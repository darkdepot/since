import WhisprCapture
import XCTest
@testable import MeetKit

final class CallHintTests: XCTestCase {
    private let start = SuspendingClock.Instant.now
    private let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
    private let zoom = MicrophoneApplication(bundleID: "us.zoom.xos", name: "Zoom")

    func testSevenSecondsToAppearOneSecondDropDoesNotBlinkEightSecondsToLeave() throws {
        var tracker = CallHintTracker()
        for s in 0...6 {
            tracker.read(.applications([telegram]), at: start + .seconds(s))
            XCTAssertTrue(tracker.hints.isEmpty)
            XCTAssertNil(tracker.manualApplication)
        }
        tracker.read(.applications([telegram]), at: start + .seconds(7))
        let hint = try XCTUnwrap(tracker.hints.first)
        XCTAssertEqual(hint.application, telegram)
        XCTAssertEqual(tracker.manualApplication, telegram)
        tracker.read(.applications([]), at: start + .seconds(8))
        XCTAssertEqual(tracker.hints, [hint])
        XCTAssertNil(tracker.manualApplication)
        tracker.read(.applications([telegram]), at: start + .seconds(9))
        XCTAssertEqual(tracker.hints, [hint])
        XCTAssertNil(tracker.manualApplication)
        tracker.read(.applications([zoom]), at: start + .seconds(10))
        tracker.read(.applications([zoom]), at: start + .seconds(17))
        XCTAssertEqual(tracker.hints.map(\.application), [telegram, zoom])
        XCTAssertEqual(tracker.manualApplication, zoom)
        tracker.read(.applications([zoom]), at: start + .seconds(18))
        XCTAssertEqual(tracker.hints.map(\.application), [zoom])
    }

    func testUnavailablePausesBothTimersAndCannotNameAManualRecording() {
        var tracker = CallHintTracker()
        tracker.read(.unavailable, at: start)
        tracker.read(.applications([telegram]), at: start + .seconds(10))
        tracker.read(.applications([telegram]), at: start + .seconds(16))
        tracker.read(.unavailable, at: start + .seconds(17))
        tracker.read(.unavailable, at: start + .seconds(47))
        tracker.read(.applications([telegram]), at: start + .seconds(48))
        XCTAssertTrue(tracker.hints.isEmpty)
        tracker.read(.applications([telegram]), at: start + .seconds(49))
        XCTAssertEqual(tracker.manualApplication, telegram)
        tracker.read(.unavailable, at: start + .seconds(50))
        XCTAssertNil(tracker.manualApplication)
        tracker.read(.applications([]), at: start + .seconds(51))
        tracker.read(.applications([]), at: start + .seconds(55))
        tracker.read(.unavailable, at: start + .seconds(56))
        tracker.read(.applications([]), at: start + .seconds(86))
        tracker.read(.applications([]), at: start + .seconds(89))
        XCTAssertEqual(tracker.hints.map(\.application), [telegram])
        tracker.read(.applications([]), at: start + .seconds(90))
        XCTAssertTrue(tracker.hints.isEmpty)
    }

    func testUnknownTimeDoesNotTurnDistinctArrivalsIntoATie() {
        var tracker = CallHintTracker()
        tracker.read(.applications([zoom]), at: start)
        tracker.read(.unavailable, at: start + .seconds(1))
        tracker.read(.applications([zoom, telegram]), at: start + .seconds(30))
        tracker.read(.applications([zoom, telegram]), at: start + .seconds(37))
        XCTAssertEqual(tracker.manualApplication, zoom)
    }

    func testCallAppsAreOfferedAfterTwoSecondsOthersAfterSeven() throws {
        let apps = ["com.hnc.Discord": "Discord", "us.zoom.xos": "Zoom", "com.microsoft.teams2": "Microsoft Teams",
                    "com.apple.FaceTime": "FaceTime", "Cisco-Systems.Spark": "Webex"]
        for (id, name) in apps {
            let app = MicrophoneApplication(bundleID: id, name: name)
            var tracker = CallHintTracker()
            tracker.read(.applications([app]), at: start)
            tracker.read(.applications([app]), at: start + .seconds(1))
            XCTAssertTrue(tracker.hints.isEmpty, name)
            tracker.read(.applications([app]), at: start + .seconds(2))
            XCTAssertEqual(tracker.hints.map(\.application), [app], name)
        }
        var tracker = CallHintTracker()
        tracker.read(.applications([telegram]), at: start)
        tracker.read(.applications([telegram]), at: start + .seconds(6))
        XCTAssertTrue(tracker.hints.isEmpty)
        tracker.read(.applications([telegram]), at: start + .seconds(7))
        XCTAssertEqual(tracker.hints.map(\.application), [telegram])
    }

    func testMutedAppStaysSilentWhileItHoldsTheMicrophoneAndANewHoldIsANewCall() throws {
        var tracker = CallHintTracker()
        tracker.read(.applications([zoom]), at: start)
        tracker.read(.applications([zoom]), at: start + .seconds(2))
        let first = try XCTUnwrap(tracker.hints.first)
        tracker.mute(zoom)
        XCTAssertTrue(tracker.hints.isEmpty)
        for s in [3, 60, 600] { tracker.read(.applications([zoom]), at: start + .seconds(s)) }
        XCTAssertTrue(tracker.hints.isEmpty)
        tracker.read(.applications([]), at: start + .seconds(601))
        tracker.read(.applications([zoom]), at: start + .seconds(602))
        tracker.read(.applications([zoom]), at: start + .seconds(604))
        let next = try XCTUnwrap(tracker.hints.first)
        XCTAssertNotEqual(next, first)
        // An app that already let go is not muted: its next hold is offered.
        tracker.read(.applications([]), at: start + .seconds(605))
        tracker.mute(zoom)
        tracker.read(.applications([zoom]), at: start + .seconds(606))
        tracker.read(.applications([zoom]), at: start + .seconds(608))
        XCTAssertEqual(tracker.hints.map(\.application), [zoom])
    }

    func testSimultaneousHoldersUseNameAndAnInterruptedShortHoldRestarts() {
        let zoom = MicrophoneApplication(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")
        var tracker = CallHintTracker()
        tracker.read(.applications([zoom]), at: start)
        tracker.read(.applications([]), at: start + .seconds(6))
        tracker.read(.applications([zoom, telegram]), at: start + .seconds(7))
        tracker.read(.applications([zoom, telegram]), at: start + .seconds(13))
        XCTAssertNil(tracker.manualApplication)
        XCTAssertTrue(tracker.hints.isEmpty)
        tracker.read(.applications([zoom, telegram]), at: start + .seconds(14))
        XCTAssertEqual(tracker.manualApplication, telegram)
    }

    func testVoiceInABrowserTabUsesItsBrowserButDesktopAssistantsAndDictationAreExcluded() {
        for (id, name, expected) in [
            ("com.google.Chrome", "Chrome", "Chrome call"),
            ("company.thebrowser.dia", "Dia", "Dia call"),
            ("test.other.browser", "Other", "Other call"),
            ("com.electron.wispr-flow", "Wispr Flow", nil),
            ("com.anthropic.claudefordesktop", "Claude", nil),
            ("com.openai.chat", "ChatGPT", nil),
            ("com.openai.codex", "Codex", nil)
        ] {
            let app = MicrophoneApplication(bundleID: id, name: name)
            let resolver = MicrophoneApplicationResolver(apps: [10: app], responsible: { _ in 10 }, parent: { _ in nil })
            let helper = AudioProcessActivity(pid: 11, parentPID: 1, bundleID: "test.voice.helper", isRunningInput: true)
            let apps = resolver.applications(using: [helper], ownPID: -1)
            var tracker = CallHintTracker()
            tracker.read(.applications(apps), at: start)
            tracker.read(.applications(apps), at: start + .seconds(7))
            XCTAssertEqual(tracker.hints.first.map { RecordingNote.callTitle($0.application.name) }, expected, name)
            XCTAssertEqual(tracker.manualApplication, expected == nil ? nil : app, name)
        }
    }

    func testOutputOnlyApplicationsNeverOfferHintsOrBecomeManualApplication() {
        let discord = MicrophoneApplication(bundleID: "com.hnc.Discord", name: "Discord")
        let chrome = MicrophoneApplication(bundleID: "com.google.Chrome", name: "Google Chrome")
        var tracker = CallHintTracker()
        for s in 0...15 {
            tracker.read(.applications([], output: [discord, zoom, chrome, telegram]), at: start + .seconds(s))
            XCTAssertTrue(tracker.hints.isEmpty)
            XCTAssertNil(tracker.manualApplication)
        }
    }
}
