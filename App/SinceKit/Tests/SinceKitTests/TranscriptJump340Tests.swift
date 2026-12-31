import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// «Said at the meeting» opens the transcript on the line. Every sampled frame is checked:
/// while the column shows, the line is in place; the blank wait never passes half a second.
@MainActor final class TranscriptJump340Tests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() { windows.forEach { $0.close() }; windows.removeAll(); super.tearDown() }
    private let now = calendarDate("2026-11-10T12:00:00Z")

    private struct Frame {
        let time: Double
        /// Elapsed time counting layout in full and capping inter-step pauses at `stallCap`.
        let activeTime: Double
        let y: CGFloat
        let top: CGFloat
        let shown: Bool
        let height: CGFloat
        var line: CGRect?
    }
    private static let stallCap = 0.02
    private var line: (() -> CGRect?)?

    func testLine150IsOnScreenInEveryVisibleFrameFromAClosedMeetingAndFromSummary() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("jump-150", "2026-11-10T08:00:00"), transcript: Self.lines(200)))
        _ = try await db.setSummary(id: note.id, markdown: String(repeating: "Long summary paragraph.\n\n", count: 120))
        for start in ["closed", "summary"] {
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
            if start == "summary" { model.selectedID = note.id; model.selectedTab = .summary }
            let host = host(JumpPageProbe(model: model))
            if start == "summary" {
                _ = await sample(host, tail: 0) { $0.shown && $0.height > 400 }
                let scroll = try XCTUnwrap(scrollViews(host).first)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
            }
            model.openMeeting(at: PromiseJump(cardID: note.id, utterance: 150))
            let frames = await sample(host) { $0.shown && $0.height > 0 && $0.y > $0.top + 1000 }
            let landed = try XCTUnwrap(frames.last)
            XCTAssertTrue(landed.shown, start)
            XCTAssertEqual(model.selectedTab, .transcript)
            // Line 150 of 200 sits a fifth down the window: about three quarters through the page.
            let place = (landed.y - landed.top + 0.2 * 598) / landed.height
            XCTAssertGreaterThan(place, 0.65, start); XCTAssertLessThan(place, 0.82, start)
            for frame in frames where frame.shown {
                XCTAssertEqual(frame.y, landed.y, accuracy: 1, "\(start): a visible frame at \(frame.time) s is not on line 150")
            }
            XCTAssertLessThan(try XCTUnwrap(frames.first { $0.shown }).activeTime, 0.5, start)

            // The same line again after scrolling away: it scrolls back.
            let scroll = try XCTUnwrap(scrollViews(host).first)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 200)); scroll.reflectScrolledClipView(scroll.contentView)
            model.openMeeting(at: PromiseJump(cardID: note.id, utterance: 150))
            let again = await sample(host) { $0.shown && $0.y - landed.top > 4000 }
            XCTAssertGreaterThan(try XCTUnwrap(again.last).y - landed.top, 4000, "\(start): a repeated jump scrolls again")

            // Ordinary tab changes still start at the top, with no blank frame.
            model.selectedTab = .summary
            let summary = await sample(host, tail: 0.1) { $0.shown && abs($0.y - $0.top) < 0.5 }
            XCTAssertTrue(summary.dropFirst().allSatisfy(\.shown), "\(start): no blank frame on a tab change")
            XCTAssertEqual(try XCTUnwrap(summary.last).y, try XCTUnwrap(summary.last).top, accuracy: 0.5)
            model.selectedTab = .transcript
            let transcript = await sample(host, tail: 0.2) { $0.shown && abs($0.y - $0.top) < 0.5 }
            XCTAssertTrue(transcript.dropFirst().allSatisfy(\.shown))
            XCTAssertEqual(try XCTUnwrap(transcript.last).y, try XCTUnwrap(transcript.last).top, accuracy: 0.5,
                           "\(start): coming back to Transcript later starts at the top")
            windows.forEach { $0.close() }; windows.removeAll()
        }
    }

    func testMissingLineOrAnchorOpensAtTheTopWithinHalfASecond() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("jump-missing", "2026-11-10T08:00:00"), transcript: Self.lines(200)))
        _ = try await db.setSummary(id: note.id, markdown: String(repeating: "Long summary paragraph.\n\n", count: 120))
        for utterance in [500, nil] as [Int?] {
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { self.now })
            model.selectedID = note.id; model.selectedTab = .summary
            let host = host(JumpPageProbe(model: model))
            _ = await sample(host, tail: 0) { $0.shown && $0.height > 400 }
            let scroll = try XCTUnwrap(scrollViews(host).first)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
            model.openMeeting(at: PromiseJump(cardID: note.id, utterance: utterance))
            let frames = await sample(host) { $0.shown && abs($0.y - $0.top) < 0.5 }
            let first = try XCTUnwrap(frames.first { $0.shown && abs($0.y - $0.top) < 0.5 }, "line \(String(describing: utterance))")
            XCTAssertLessThan(first.activeTime, 0.5)
            XCTAssertEqual(try XCTUnwrap(frames.last).y, try XCTUnwrap(frames.last).top, accuracy: 0.5)
            windows.forEach { $0.close() }; windows.removeAll()
        }
    }

    /// The recording's own transcript arrives later and replaces the plain rows.
    func testOwnTranscriptLoadedLateOpensOnTheLineAfterABlankWait() async throws {
        let state = JumpState()
        let host = host(JumpNoteProbe(state: state))
        line = { state.line }
        _ = await sample(host, tail: 0) { $0.shown && $0.height > 0 }
        let token = UUID()
        state.jump = MeetNoteJump(token: token, target: .waiting)
        let waiting = await sample(host, tail: 0.1) { !$0.shown }
        XCTAssertFalse(waiting.isEmpty)
        XCTAssertTrue(waiting.allSatisfy { !$0.shown }, "Blank while the own transcript loads")
        state.own = true
        state.jump = MeetNoteJump(token: token, target: .line(TranscriptScreenContent.rowID(150)))
        let frames = await sample(host) { $0.shown && $0.line != nil }
        let landed = try XCTUnwrap(frames.last)
        let firstShown = try XCTUnwrap(frames.first(where: \.shown))
        let waitActive = waiting.last?.activeTime ?? 0
        XCTAssertLessThan(waitActive + firstShown.activeTime, 0.5)
        XCTAssertGreaterThan(landed.y - landed.top, 1000)
        for frame in frames where frame.shown {
            let line = try XCTUnwrap(frame.line, "frame at \(frame.time) s: line 150 is not laid out")
            XCTAssertGreaterThanOrEqual(line.minY, MeetSize.topBar, "frame at \(frame.time) s"); XCTAssertLessThan(line.maxY, 640)
        }
        // About a fifth down the page under the bar, as before.
        XCTAssertEqual(try XCTUnwrap(landed.line).minY, MeetSize.topBar + 0.2 * (640 - MeetSize.topBar), accuracy: 30)
    }

    /// Slower than half a second: the page shows anyway, then the late transcript still lands on
    /// the line; a wait that never ends keeps the page shown.
    func testWaitEndsAfterHalfASecondAndALateTranscriptStillLands() async throws {
        XCTAssertEqual(MeetNoteJump.wait, .milliseconds(500))
        let state = JumpState()
        let host = host(JumpNoteProbe(state: state))
        line = { state.line }
        _ = await sample(host, tail: 0) { $0.shown && $0.height > 0 }
        let token = UUID()
        state.jump = MeetNoteJump(token: token, target: .waiting)
        let waiting = await sample(host) { $0.shown }
        let firstShown = try XCTUnwrap(waiting.first(where: \.shown))
        XCTAssertGreaterThan(firstShown.time, 0.45)
        XCTAssertLessThan(firstShown.activeTime, 0.6, "Never blank longer than half a second")
        XCTAssertTrue(waiting.drop { !$0.shown }.allSatisfy(\.shown))
        state.own = true
        state.jump = MeetNoteJump(token: token, target: .line(TranscriptScreenContent.rowID(150)))
        let landing = await sample(host) { $0.shown && $0.line != nil }
        XCTAssertTrue(landing.allSatisfy(\.shown))
        let line = try XCTUnwrap(landing.last?.line, "The late transcript lands on the line")
        XCTAssertGreaterThanOrEqual(line.minY, MeetSize.topBar); XCTAssertLessThan(line.maxY, 640)
    }

    /// Scrolled by hand after the wait ran out: the late transcript no longer moves the page.
    func testAHandScrollBeforeALateTranscriptKeepsThePage() async throws {
        let state = JumpState()
        let host = host(JumpNoteProbe(state: state))
        line = { state.line }
        _ = await sample(host, tail: 0) { $0.shown && $0.height > 0 }
        let token = UUID()
        state.jump = MeetNoteJump(token: token, target: .waiting)
        let revealed = await sample(host, tail: 0) { $0.shown }
        XCTAssertEqual(revealed.last?.shown, true)
        let scroll = try XCTUnwrap(scrollViews(host).first)
        for (phase, delta) in [(CGScrollPhase.began, -10), (.changed, -40), (.changed, -40), (.ended, 0)] as [(CGScrollPhase, Int32)] {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            event.location = CGPoint(x: 400, y: 300)
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
            try await Task.sleep(for: .milliseconds(16))
        }
        let byHand = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(byHand, -scroll.contentInsets.top + 20, "The hand scroll moved the page")
        let beforeHeight = try XCTUnwrap(scroll.documentView?.frame.height)
        XCTAssertGreaterThan(beforeHeight, 0)
        state.own = true
        state.jump = MeetNoteJump(token: token, target: .line(TranscriptScreenContent.rowID(150)))
        let frames = await sample(host, tail: 0.15) { $0.height > beforeHeight }
        let last = try XCTUnwrap(frames.last)
        XCTAssertGreaterThan(last.height, beforeHeight, "The recording's own transcript appeared")
        XCTAssertEqual(last.y, byHand, accuracy: 1, "The late transcript keeps the hand-scrolled place")
    }

    /// Left Transcript while the line was still loading: coming back later opens at the top and
    /// the late transcript does not pull the page to the old line.
    func testLeavingTranscriptDuringTheWaitDropsTheJump() async throws {
        let state = JumpState()
        let host = host(JumpNoteProbe(state: state))
        line = { state.line }
        let mounted = await sample(host, tail: 0) { $0.shown && $0.height > 0 }
        let beforeHeight = try XCTUnwrap(mounted.last).height
        let token = UUID()
        state.jump = MeetNoteJump(token: token, target: .waiting)
        let hidden = await sample(host, tail: 0) { !$0.shown }
        XCTAssertEqual(hidden.last?.shown, false)
        state.jump = nil
        let restored = await sample(host, tail: 0) { $0.shown }
        XCTAssertEqual(restored.last?.shown, true)
        state.own = true
        state.jump = MeetNoteJump(token: token, target: .line(TranscriptScreenContent.rowID(150)))
        let frames = await sample(host, tail: 0.15) { $0.height > beforeHeight }
        XCTAssertTrue(frames.allSatisfy(\.shown), "No blank wait when coming back")
        let last = try XCTUnwrap(frames.last)
        XCTAssertGreaterThan(last.height, beforeHeight, "The recording's own transcript appeared")
        XCTAssertEqual(last.y, last.top, accuracy: 0.5, "Coming back to Transcript starts at the top")
    }

    func testJumpTargetWaitsForTheTranscriptThatStays() {
        let plain = TranscriptUtterance.parse(Self.lines(200))
        let line = MeetNoteJump.Target.line(TranscriptScreenContent.rowID(150))
        XCTAssertEqual(NotePageScreen.jumpTarget(150, own: .none, loading: true, utterances: nil), .waiting)
        XCTAssertEqual(NotePageScreen.jumpTarget(150, own: .none, loading: false, utterances: plain), line)
        XCTAssertEqual(NotePageScreen.jumpTarget(500, own: .none, loading: false, utterances: plain), .top)
        XCTAssertEqual(NotePageScreen.jumpTarget(nil, own: .loading, loading: true, utterances: nil), .top)
        XCTAssertEqual(NotePageScreen.jumpTarget(150, own: .loading, loading: false, utterances: plain), .waiting,
                       "The plain rows would be replaced: wait for the recording's own transcript")
        XCTAssertEqual(NotePageScreen.jumpTarget(150, own: .lines(Array(0..<200)), loading: false, utterances: plain), line)
        XCTAssertEqual(NotePageScreen.jumpTarget(150, own: .lines([1, 2]), loading: false, utterances: plain), .top)
    }

    private static func lines(_ count: Int) -> String {
        (0..<count).map { "**Ira** · \($0 / 60):\(String(format: "%02d", $0 % 60))\nLine \($0) of the meeting, said out loud." }
            .joined(separator: "\n\n")
    }
    private func host<V: View>(_ view: V) -> NSView {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: 960, height: 640))
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        windows.append(window)
        host.layoutSubtreeIfNeeded()
        return host
    }
    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
    /// Samples frames about every 2 ms until `ready` holds plus a short `tail` window, or `timeout` elapses.
    private func sample(
        _ host: NSView,
        timeout: Double = 5.0,
        tail: Double = 0.05,
        until ready: (Frame) -> Bool
    ) async -> [Frame] {
        let start = ProcessInfo.processInfo.systemUptime
        var previous = 0.0
        var active = 0.0
        var readyAt: Double?
        var frames: [Frame] = []
        while true {
            let beforeLayout = ProcessInfo.processInfo.systemUptime - start
            active += min(max(0, beforeLayout - previous), Self.stallCap)
            host.layoutSubtreeIfNeeded()
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            active += max(0, elapsed - beforeLayout)
            previous = elapsed
            if let scroll = scrollViews(host).first {
                let shown = sequence(first: scroll as NSView, next: \.superview).allSatisfy { $0.alphaValue > 0 && !$0.isHidden }
                let frame = Frame(time: elapsed, activeTime: active, y: scroll.contentView.bounds.minY,
                                  top: -scroll.contentInsets.top, shown: shown, height: scroll.documentView?.frame.height ?? 0, line: line?())
                frames.append(frame)
                if readyAt == nil, ready(frame) { readyAt = elapsed }
            }
            if let readyAt, elapsed - readyAt >= tail { break }
            if elapsed >= timeout { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return frames
    }
}

private struct JumpPageProbe: View {
    @Bindable var model: MeetModel
    var body: some View {
        if let note = model.selectedNote { NotePageScreen(model: model, note: note).id(note.id) }
    }
}
@MainActor @Observable private final class JumpState {
    var jump: MeetNoteJump?
    var own = false
    /// Line 150's window frame while it is laid out.
    @ObservationIgnored var line: CGRect?
}
/// Plain rows first; the recording's own rows (two lines each) replace them. Line 150 reports
/// where it is, so a frame can say whether the line is on screen.
private struct JumpNoteProbe: View {
    let state: JumpState
    var body: some View {
        MeetNotePage(back: {}, scrollIdentity: "transcript", jump: state.jump) {
            LazyVStack(alignment: .leading, spacing: MeetLayout.utteranceGap) {
                ForEach(0..<200, id: \.self) { index in
                    Text(state.own ? "Line \(index), own transcript.\nA second line." : "Line \(index).")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background { if index == 150 { LineReporter(state: state) } }
                        .id(TranscriptScreenContent.rowID(index))
                }
            }.id(state.own)
        }
    }
}
private struct LineReporter: View {
    let state: JumpState
    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onChange(of: proxy.frame(in: .global), initial: true) { _, frame in state.line = frame }
                .onDisappear { state.line = nil }
        }
    }
}
