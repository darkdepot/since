import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// Measures high-cost interactions at real-data scale:
/// a 1100-utterance transcript (the longest real one is ~150k characters) and a
/// sidebar collapse over a 300-note feed. Prints timings; opt-in via MEET_PERF=1.
@MainActor final class PerformanceProbeTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MEET_PERF"] == "1", "Set MEET_PERF=1 to run performance probes")
    }

    static func longTranscript(utterances: Int = 1100) -> String {
        let speakers = ["Robin Montgomery", "Ellen Parker", "Speaker 3", "Maria Kim"]
        let sentence = "We looked at the onboarding numbers again and the drop after the second screen is still there, so the plan is to test a shorter flow next week."
        return (0..<utterances).map { index in
            let seconds = index * 7
            return "**\(speakers[index % speakers.count])** · \(seconds / 60):\(String(format: "%02d", seconds % 60))\n\(sentence)"
        }.joined(separator: "\n\n")
    }

    func testTranscriptScrollAtRealScale() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let store = try MeetDatabase(url: nil)
        let text = Self.longTranscript()
        let model = MeetModel(source: ImportSource([[]]), database: store, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        await model.start()
        let note = try XCTUnwrap(store.save(recording: syntheticRecord("perf-note", "2026-11-04T09:00:00"), transcript: text))
        await model.waitForNotes { $0.count == 1 }
        let window = makeWindow(MeetView(model: model))
        var clock = ContinuousClock.now
        model.selectedID = note.id
        for _ in 0..<50 where model.selectedTranscript != .ready(text) { try await Task.sleep(for: .milliseconds(10)) }
        frame(window)
        let open = ContinuousClock.now - clock
        let scroll = try XCTUnwrap(scrollViews(window.contentView!).first)
        var steps: [Duration] = []
        for step in 1...80 {
            clock = .now
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 240))
            scroll.reflectScrolledClipView(scroll.contentView)
            frame(window)
            steps.append(ContinuousClock.now - clock)
        }
        report("transcript-open", [open])
        report("transcript-scroll-step", steps)
        window.close()
    }

    func testSidebarCollapseFramesOverFeed() async throws {
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
        let store = try MeetDatabase(url: nil)
        for index in 0..<300 {
            let hour = index % 24, day = 1 + index / 24
            _ = try store.save(recording: syntheticRecord("feed-\(index)", String(format: "2026-10-%02dT%02d:00:00", day, hour), title: "Weekly sync about onboarding \(index)"), transcript: "Short")
        }
        let model = MeetModel(source: ImportSource([[]]), database: store, preferences: MemoryFeedPreferences(now), timeZone: .gmt, now: { now })
        await model.start()
        await model.waitForNotes { $0.count == 300 }
        let window = makeWindow(MeetView(model: model))
        frame(window)
        let split = try XCTUnwrap(splitViews(window.contentView!).first)
        var steps: [Duration] = []
        for position in stride(from: MeetLayout.sidebar, through: 0, by: -MeetLayout.sidebar / 15) {
            let clock = ContinuousClock.now
            split.setPosition(position, ofDividerAt: 0)
            frame(window)
            steps.append(ContinuousClock.now - clock)
        }
        report("sidebar-collapse-frame", steps)
        window.close()
    }

    func testTextStyleModifierCost() {
        let clock = ContinuousClock.now
        for _ in 0..<2000 {
            for style in [MeetType.bodyLarge, .bodyStrong, .captionTabular] { _ = MeetResolvedText.of(style) }
        }
        report("meetText-body-x6000", [ContinuousClock.now - clock])
    }

    func testMeetingReconciliationOnThreeHundredRecordings() async throws {
        let now = calendarDate("2026-11-10T12:00:00Z")
        let database = try MeetDatabase(url: nil)
        var events: [CalendarEvent] = []
        for index in 0..<300 {
            let start = now.addingTimeInterval(-13 * 86_400 + Double(index) * 3600)
            events.append(meetingEvent("perf-\(index)", start))
            _ = try database.save(recording: PlaudRecording(id: "perf-\(index)", name: "Recording \(index)",
                start: start.addingTimeInterval(1260), duration: 1200), transcript: "Body")
        }
        let source = MeetingTestSource(events)
        let engine = MeetingReconciler(source: source, database: database)
        let clock = ContinuousClock.now
        _ = try await engine.reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-60 * 86_400),
            lastReconcile: nil, startup: true, disabledIDs: []))
        report("meeting-reconcile-300", [ContinuousClock.now - clock])
        XCTAssertEqual(try database.meetingSnapshot().links.count, 300)
    }

    private func makeWindow<V: View>(_ view: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        window.orderFrontRegardless()
        return window
    }
    private func frame(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }
    private func report(_ name: String, _ values: [Duration]) {
        let ms = values.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1000 }.sorted()
        let p50 = ms[ms.count / 2], p90 = ms[min(ms.count - 1, ms.count * 9 / 10)], max = ms.last ?? 0
        print(String(format: "PERF %@ n=%d p50=%.1fms p90=%.1fms max=%.1fms total=%.0fms", name, ms.count, p50, p90, max, ms.reduce(0, +)))
    }
    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }
    private func splitViews(_ view: NSView) -> [NSSplitView] {
        (view as? NSSplitView).map { [$0] } ?? view.subviews.flatMap { splitViews($0) }
    }
}
