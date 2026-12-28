import XCTest
@testable import MeetKit

final class CallEndDetectorTests: XCTestCase {
    private let start = SuspendingClock.Instant.now
    private let telegram = MicrophoneApplication(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
    private let other = MicrophoneApplication(bundleID: "test.other", name: "Other")
    private let whatsapp = MicrophoneApplication(bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp")

    func testKeepRequiresSevenConsecutiveSecondsBeforeSwitchingCallApps() {
        var detector = CallEndDetector(start: start, application: telegram)
        detector.read(.applications([telegram]), at: start)
        detector.read(.applications([]), at: start + .seconds(1))
        detector.read(.applications([other]), at: start + .seconds(6))
        detector.read(.applications([other]), at: start + .seconds(9))
        XCTAssertNotNil(detector.question)
        detector.keep(at: start + .seconds(9))
        XCTAssertNil(detector.question)
        XCTAssertNil(detector.application)

        var shortHold = detector
        shortHold.read(.applications([]), at: start + .seconds(10))
        shortHold.read(.applications([]), at: start + .seconds(18))
        XCTAssertNil(shortHold.application)
        XCTAssertNil(shortHold.question)
        shortHold.meter(.init(), at: start + .seconds(549))
        XCTAssertEqual(shortHold.question?.reason, .silence)

        detector.read(.applications([other]), at: start + .seconds(12))
        XCTAssertNil(detector.application)
        detector.read(.applications([other]), at: start + .seconds(13))
        XCTAssertEqual(detector.application, other)
        XCTAssertNil(detector.question)
        let released = Date(timeIntervalSince1970: 1000)
        detector.read(.applications([]), at: start + .seconds(14), date: released)
        detector.read(.applications([]), at: start + .seconds(22))
        XCTAssertEqual(detector.question?.reason, .microphone(other, released: released))
    }

    func testKeepPreservesTheCallOverAnOlderHolderEvenDuringAnUnavailableRead() {
        for unavailable in [false, true] {
            var detector = CallEndDetector(start: start, application: telegram)
            detector.read(.applications([other]), at: start)
            detector.read(.applications([other, telegram]), at: start + .seconds(1))
            detector.meter(.init(), at: start + .seconds(540))
            XCTAssertEqual(detector.question?.reason, .silence)
            if unavailable { detector.read(.unavailable, at: start + .seconds(541)) }
            detector.keep(at: start + .seconds(542))
            XCTAssertEqual(detector.application, telegram)
            XCTAssertNil(detector.question)
            let date = Date(timeIntervalSince1970: 2000)
            detector.read(.applications([other]), at: start + .seconds(543), date: date)
            detector.read(.applications([other]), at: start + .seconds(551))
            XCTAssertEqual(detector.question?.reason, .microphone(telegram, released: date))
        }
    }

    func testFirstSevenSecondsAndEightOfReleaseEvenWithOtherAppThenOneReadCancels() throws {
        var detector = CallEndDetector(start: start)
        let date = Date(timeIntervalSince1970: 500)
        for s in 0...6 {
            detector.read(.applications(s == 0 ? [telegram] : [telegram, other]), at: start + .seconds(s))
            XCTAssertNil(detector.application)
        }
        detector.read(.applications([telegram, other]), at: start + .seconds(7))
        XCTAssertEqual(detector.application, telegram)
        detector.read(.applications([other]), at: start + .seconds(8), date: date)
        detector.read(.applications([other]), at: start + .seconds(15))
        XCTAssertNil(detector.question)
        detector.read(.applications([other]), at: start + .seconds(16))
        let question = try XCTUnwrap(detector.question)
        XCTAssertEqual(question.reason, .microphone(telegram, released: date))
        XCTAssertEqual(question.deadline, start + .seconds(76))
        for s in 16...20 { detector.meter(.init(level: 1), at: start + .seconds(s)) }
        XCTAssertEqual(question, detector.question)
        detector.read(.applications([telegram]), at: start + .seconds(21))
        XCTAssertNil(detector.question)
        detector.read(.applications([]), at: start + .seconds(22))
        detector.read(.applications([]), at: start + .seconds(30))
        XCTAssertNotNil(detector.question)
    }

    func testShortDropUnavailableReadAndKeepSwitchingToAnUnlistedApp() {
        var detector = CallEndDetector(start: start, application: whatsapp)
        detector.read(.applications([whatsapp]), at: start)
        detector.read(.applications([]), at: start + .seconds(1))
        detector.read(.applications([whatsapp]), at: start + .seconds(2))
        detector.read(.applications([other]), at: start + .seconds(9))
        detector.read(.applications([other]), at: start + .seconds(13))
        for s in 14...43 { detector.read(.unavailable, at: start + .seconds(s)) }
        detector.read(.applications([other]), at: start + .seconds(44))
        detector.read(.applications([other]), at: start + .seconds(47))
        XCTAssertNil(detector.question)
        detector.read(.applications([other]), at: start + .seconds(48))
        XCTAssertNotNil(detector.question)
        detector.keep(at: start + .seconds(49))
        XCTAssertNil(detector.application)
        detector.read(.applications([other]), at: start + .seconds(49))
        XCTAssertEqual(detector.application, other)
        XCTAssertNil(detector.question)
        detector.read(.applications([]), at: start + .seconds(50))
        detector.read(.applications([]), at: start + .seconds(58))
        XCTAssertNotNil(detector.question)
        detector.keep(at: start + .seconds(59))
        XCTAssertNil(detector.application)
        detector.read(.applications([]), at: start + .seconds(80))
        XCTAssertNil(detector.question)
    }
}

extension CallEndDetectorTests {
    func testResumeRestartsTheCountBeforeOrAtTheEndOfTheQuietWindow() {
        for resume in [539, 540] {
            var detector = CallEndDetector(start: start)
            detector.meter(.init(paused: true), at: start)
            for s in resume..<(resume + 540) {
                detector.meter(.init(), at: start + .seconds(s))
                XCTAssertNil(detector.question, "Asked \(s - resume) s after resume at \(resume)")
            }
            detector.meter(.init(), at: start + .seconds(resume + 540))
            XCTAssertEqual(detector.question?.reason, .silence)
        }
    }

    func testConversationAtTheObservedLowerBoundDoesNotTriggerDuringAQuietStretch() {
        var detector = CallEndDetector(start: start)
        // Synthetic worst-case placement of 67% audible seconds per window.
        for second in 0...3600 {
            let level = second % 540 < 362 ? 0.04 : 0.0
            detector.meter(.init(level: level), at: start + .seconds(second))
            if detector.question != nil { return XCTFail("Asked during conversation at \(second)") }
        }
    }

    func testUnseenHintAndUnavailableAcquisitionNeverCreateAMicrophoneQuestion() {
        var unconfirmed = CallEndDetector(start: start)
        unconfirmed.read(.applications([other]), at: start)
        unconfirmed.read(.unavailable, at: start + .seconds(1))
        unconfirmed.read(.applications([other]), at: start + .seconds(31))
        XCTAssertNil(unconfirmed.application)
        unconfirmed.read(.applications([]), at: start + .seconds(32))
        unconfirmed.read(.applications([other]), at: start + .seconds(33))
        unconfirmed.read(.applications([other]), at: start + .seconds(39))
        XCTAssertNil(unconfirmed.application)

        var detector = CallEndDetector(start: start, application: telegram)
        for s in 0...539 {
            detector.read(.applications([other]), at: start + .seconds(s))
            detector.meter(.init(level: s % 20 == 0 ? 1 : 0), at: start + .seconds(s))
            XCTAssertNil(detector.question)
        }
        detector.meter(.init(), at: start + .seconds(540))
        XCTAssertEqual(detector.question?.reason, .silence)
        XCTAssertEqual(detector.question?.deadline, start + .seconds(600))
    }

    func testShortNoisesAtMinusThirtyAllowTwentySevenSecondsAndTwentyEightHoldTheQuestion() {
        for noises in [27, 28] {
            var detector = CallEndDetector(start: start)
            for s in 0..<540 {
                let instant = start + .seconds(s)
                detector.meter(.init(level: 0.0316), at: instant)
                XCTAssertNil(detector.question)
                // Isolated loud samples spread over the nine minutes.
                if s % 19 == 0 && s / 19 < noises {
                    detector.meter(.init(level: pow(10, -1.5)), at: instant + .milliseconds(750))
                    detector.meter(.init(level: 0), at: instant + .milliseconds(875))
                }
            }
            detector.meter(.init(), at: start + .seconds(540))
            if noises == 27 {
                XCTAssertEqual(detector.question?.reason, .silence)
                XCTAssertEqual(detector.question?.deadline, start + .seconds(600))
            } else {
                XCTAssertNil(detector.question)
                // The first noise slides out of the window.
                detector.meter(.init(), at: start + .seconds(541))
                XCTAssertEqual(detector.question?.reason, .silence)
            }
        }
    }

    func testTwentyFiveMinutesOfTalkThenSilenceAsksInTheNinthMinuteAndStopsInTheTenth() throws {
        var detector = CallEndDetector(start: start)
        let silence = 1500
        for s in 0..<silence {
            detector.meter(.init(level: s % 3 == 2 ? 0 : 1), at: start + .seconds(s))
            XCTAssertNil(detector.question)
        }
        var asked: Int?
        for s in silence...(silence + 540) where asked == nil {
            detector.meter(.init(), at: start + .seconds(s))
            if detector.question != nil { asked = s - silence }
        }
        let quiet = try XCTUnwrap(asked)
        XCTAssertGreaterThanOrEqual(quiet, 480, "Asked after \(quiet) s of silence")
        let deadline = try XCTUnwrap(detector.question?.deadline)
        XCTAssertGreaterThanOrEqual(deadline, start + .seconds(silence + 540))
        XCTAssertLessThanOrEqual(deadline, start + .seconds(silence + 600))
    }

    func testTalkReturningInTheEighthMinuteOrSparseRemarksNeverAsk() {
        var returning = CallEndDetector(start: start)
        for s in 0...3000 {
            let talking = s < 1500 || s >= 1500 + 450
            returning.meter(.init(level: talking && s % 3 != 2 ? 1 : 0), at: start + .seconds(s))
            if returning.question != nil { return XCTFail("Asked after a pause at \(s)") }
        }
        var sparse = CallEndDetector(start: start)
        for s in 0...3600 {
            sparse.meter(.init(level: s % 60 < 5 ? 1 : 0), at: start + .seconds(s))
            if sparse.question != nil { return XCTFail("Asked during sparse remarks at \(s)") }
        }
    }

    func testThreeConsecutiveAudibleSecondsOrResumeResetTheFullWindow() {
        var detector = CallEndDetector(start: start)
        for s in 0...539 { detector.meter(.init(), at: start + .seconds(s)) }
        for s in 540...545 {
            detector.meter(.init(level: s == 542 ? 0 : 1), at: start + .seconds(s))
            XCTAssertEqual(detector.question?.reason, .silence)
        }
        detector.meter(.init(), at: start + .seconds(546))
        for s in 546...1085 {
            detector.meter(.init(paused: true, level: 1), at: start + .seconds(s))
            XCTAssertNil(detector.question)
        }
        detector.meter(.init(paused: true, level: 1), at: start + .seconds(1086))
        XCTAssertEqual(detector.question?.reason, .silence)
        detector.meter(.init(), at: start + .seconds(1086))
        XCTAssertNil(detector.question)
    }

    func testReleaseUpgradesSilenceWithoutExtendingTheDeadline() throws {
        var detector = CallEndDetector(start: start, application: telegram)
        detector.read(.applications([telegram]), at: start)
        detector.meter(.init(), at: start + .seconds(540))
        let question = try XCTUnwrap(detector.question)
        XCTAssertEqual(question.reason, .silence)
        detector.read(.applications([]), at: start + .seconds(542))
        detector.read(.applications([]), at: start + .seconds(550))
        detector.meter(.init(paused: true), at: start + .seconds(550))
        for s in 551...555 { detector.meter(.init(level: 1), at: start + .seconds(s)) }
        XCTAssertNotEqual(detector.question?.reason, .silence)
        XCTAssertEqual(detector.question?.id, question.id)
        XCTAssertEqual(detector.question?.deadline, start + .seconds(600))
        XCTAssertEqual(detector.question?.remaining(at: start + .seconds(558)), 42)
        XCTAssertEqual(detector.question?.remaining(at: start + .milliseconds(599_999)), 1)
        XCTAssertEqual(detector.question?.remaining(at: start + .seconds(600)), 0)
        detector.read(.applications([telegram]), at: start + .seconds(560))
        XCTAssertNil(detector.question)
    }
}
