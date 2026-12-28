import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

/// Measurement probe for the Meetings feed on real database copies.
/// Runs only with MEET_FEED_PERF_DBS=/path/a.sqlite,/path/b.sqlite; each file is
/// copied first, so the given databases are never opened for writing.
@MainActor final class FeedPerformanceProbeTests: XCTestCase {
    func testProbeFeedOnDatabaseCopies() async throws {
        guard let list = ProcessInfo.processInfo.environment["MEET_FEED_PERF_DBS"], !list.isEmpty else {
            throw XCTSkip("Set MEET_FEED_PERF_DBS to database copies")
        }
        for path in list.split(separator: ",").map(String.init) { try await probe(path) }
    }

    private func probe(_ path: String) async throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("feed-probe-\(UUID().uuidString).sqlite")
        try FileManager.default.copyItem(atPath: path, toPath: copy.path)
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: copy.path + suffix) } }
        let db = try MeetDatabase(url: copy)
        let name = URL(fileURLWithPath: path).lastPathComponent
        var report: [String] = []
        func line(_ text: String) { report.append(text); print("FEEDPROBE [\(name)] \(text)") }

        let snapshot = try db.meetingSnapshot()
        let cards = MeetingCardResolver(snapshot: snapshot).cards
        let latest = cards.map(\.date).max() ?? Date()
        let now = latest.addingTimeInterval(3600)
        let firstLaunch = now.addingTimeInterval(-3 * 365 * 86_400)
        line("cards=\(cards.count) notes=\(snapshot.notes.count) meetings=\(snapshot.meetings.count)")
        line(String(format: "snapshotFetch median=%.2fms", median(7) { _ = try? db.meetingSnapshot() }))
        line(String(format: "resolver median=%.2fms", median(7) { _ = MeetingCardResolver(snapshot: snapshot) }))
        line(String(format: "rulesFeed median=%.2fms", median(7) {
            _ = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: firstLaunch, now: now, timeZone: .gmt)
        }))

        let clock = FakeCalendarClock(now)
        let defaults = UserDefaults(suiteName: "feed-probe-" + UUID().uuidString)!
        let preferences = MemoryFeedPreferences(firstLaunch); preferences.automaticSync = false
        let source = ImportSource([[]]); await source.setAuth(.notSignedIn)
        let model = MeetModel(source: source, database: db, preferences: preferences, timeZone: .gmt, now: { clock.now })
        await model.start()
        let calendars = CalendarModel(source: FakeCalendarSource(events: []), preferences: CalendarPreferences(defaults: defaults), clock: clock)
        model.configureMeetings(calendars)
        try await until { !model.days.isEmpty }
        line("feedItems=\(model.feedItems.count) days=\(model.days.count)")
        line(String(format: "refreshFeed(MainActor) median=%.2fms", median(7) { model.refreshFeed(now: now, timeZone: .gmt) }))

        // One meeting changes: time to the feed, and how often the feed republished.
        let daysChanges = ObservedValues { model.days }
        let target = try XCTUnwrap(model.feedItems.first { $0.meeting != nil && $0.recording == nil } ?? model.feedItems.first)
        let newTitle = "Probe title \(UUID().uuidString.prefix(6))"
        let start = CFAbsoluteTimeGetCurrent()
        try await db.notesModel.changeCards { db, _ in
            try db.execute(sql: "INSERT OR REPLACE INTO noteTitles(id, title) VALUES (?, ?)", arguments: [target.id.uuidString, newTitle])
        }
        try await until { model.feedItems.contains { $0.title == newTitle } }
        line(String(format: "oneChange→feed latency=%.2fms dayPublishes=%d", (CFAbsoluteTimeGetCurrent() - start) * 1000, daysChanges.changeCount))

        // People observations: fetch cost and main-thread hang per write.
        line(String(format: "peopleSummaries fetch median=%.2fms", median(5) {
            _ = try? db.writer.read { try MeetDatabase.peopleSummaries(in: $0, now: now, firstLaunch: firstLaunch, timeZone: .gmt) }
        }))
        line(String(format: "allPeople(cards only) fetch median=%.2fms", median(5) {
            _ = try? db.writer.read { try MeetDatabase.allPeople(in: $0) }
        }))
        line(String(format: "allCardParticipants fetch median=%.2fms", median(5) {
            _ = try? db.writer.read { try MeetDatabase.allCardParticipants(in: $0) }
        }))
        let people = PeopleModel.app()
        people.syncContext(disabledIDs: [], firstLaunch: firstLaunch, timeZone: .gmt)
        let attachTime = time { people.attachDatabase(db) }
        line(String(format: "people attach (sync initial fetches on main)=%.1fms", attachTime))
        try await until { !people.store.allPeople().isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        line("people counts observed on Meetings: \((people.store as? DatabasePeopleStore)?.observesCounts ?? true)")
        for kind in ["noteTitle", "noteBody"] {
            let before = people.revision
            let monitor = MainHangMonitor(); monitor.start()
            let writeStart = CFAbsoluteTimeGetCurrent()
            if kind == "noteTitle" {
                try await db.notesModel.changeCards { db, _ in
                    try db.execute(sql: "INSERT OR REPLACE INTO noteTitles(id, title) VALUES (?, ?)", arguments: [target.id.uuidString, "W \(UUID().uuidString.prefix(4))"])
                }
            } else {
                try await db.writer.write { db in
                    try db.execute(sql: "INSERT OR REPLACE INTO writeCounter(id, value) SELECT 1, 1 WHERE EXISTS(SELECT 1 FROM sqlite_master WHERE name='writeCounter')")
                }
            }
            // Settle: no feed or People delivery for 600 ms.
            var seen = (people.revision, model.feedItems.map(\.title))
            var quietSince = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - quietSince < 0.6 {
                try await Task.sleep(for: .milliseconds(50))
                let current = (people.revision, model.feedItems.map(\.title))
                if current.0 != seen.0 || current.1 != seen.1 { seen = current; quietSince = CFAbsoluteTimeGetCurrent() }
            }
            monitor.stop()
            line(String(format: "write[%@] peopleChanges=%d mainMaxGap=%.1fms mainBusyOver16ms=%.1fms wall=%.0fms", kind,
                        people.revision - before, monitor.maxGap, monitor.busy, (CFAbsoluteTimeGetCurrent() - writeStart) * 1000))
        }

        // UI: the whole window, as the app mounts it.
        let width = MeetWindowDimensions.width, height = MeetWindowDimensions.height
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let mountStart = CFAbsoluteTimeGetCurrent()
        let host = NSHostingView(rootView: AnyView(MeetView(model: model, calendars: calendars, general: GeneralSettingsModel.preview(), people: people)
            .environment(\.meetNativeControls, false).frame(width: width, height: height)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let firstLayout = (CFAbsoluteTimeGetCurrent() - mountStart) * 1000
        let firstDraw = time { draw(host) }
        line(String(format: "firstShow layout=%.1fms draw=%.1fms", firstLayout, firstDraw))
        // People attach on the first days delivery; wait until linked avatars resolve.
        try await until { people.store is DatabasePeopleStore && !people.store.allPeople().isEmpty }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        let peopleLayout = time { host.layoutSubtreeIfNeeded() }
        line(String(format: "afterPeopleAttach layout=%.1fms", peopleLayout))

        // An unrelated model change (a sync progress step) re-renders only its readers.
        var step = 0
        let unrelated = median(7) { step += 1; model.setProgress(ImportProgress(completed: step, total: 1_000)); host.layoutSubtreeIfNeeded() }
        line(String(format: "unrelatedModelChange layout median=%.2fms", unrelated))
        let peopleChange = median(7) { people.storeChanged(); host.layoutSubtreeIfNeeded() }
        line(String(format: "peopleModelChange layout median=%.2fms", peopleChange))
        // For `sample`: spin unrelated changes long enough to profile.
        if ProcessInfo.processInfo.environment["MEET_FEED_PERF_SPIN"] != nil {
            print("FEEDPROBE-SPIN pid=\(ProcessInfo.processInfo.processIdentifier)")
            let end = CFAbsoluteTimeGetCurrent() + 12
            while CFAbsoluteTimeGetCurrent() < end { step += 1; model.setProgress(ImportProgress(completed: step, total: 1_000)); host.layoutSubtreeIfNeeded() }
        }

        // One meeting title change through the database, until laid out.
        let second = "Probe title \(UUID().uuidString.prefix(6))"
        let changeStart = CFAbsoluteTimeGetCurrent()
        try await db.notesModel.changeCards { db, _ in
            try db.execute(sql: "INSERT OR REPLACE INTO noteTitles(id, title) VALUES (?, ?)", arguments: [target.id.uuidString, second])
        }
        try await until { model.feedItems.contains { $0.title == second } }
        host.layoutSubtreeIfNeeded()
        line(String(format: "oneChange→layout=%.1fms", (CFAbsoluteTimeGetCurrent() - changeStart) * 1000))

        // Scroll the feed top to bottom in 120 pt steps (about one wheel flick per frame).
        let scrollView = try XCTUnwrap(descendants(host, NSScrollView.self).max { $0.documentView?.frame.height ?? 0 < $1.documentView?.frame.height ?? 0 })
        var steps: [Double] = []
        var y: CGFloat = 0
        while steps.count < 400 {
            let maxY = (scrollView.documentView?.frame.height ?? 0) - scrollView.contentView.bounds.height
            guard y < maxY else { break }
            y = min(y + 120, maxY)
            steps.append(time {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y)); scrollView.reflectScrolledClipView(scrollView.contentView)
                host.layoutSubtreeIfNeeded()
            })
        }
        if ProcessInfo.processInfo.environment["MEET_FEED_PERF_SPIN_SCROLL"] != nil {
            let end = CFAbsoluteTimeGetCurrent() + 12
            var position: CGFloat = 0, direction: CGFloat = 120
            while CFAbsoluteTimeGetCurrent() < end {
                let maxY = (scrollView.documentView?.frame.height ?? 0) - scrollView.contentView.bounds.height
                position += direction; if position >= maxY || position <= 0 { direction = -direction; position = min(max(position, 0), maxY) }
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: position)); scrollView.reflectScrolledClipView(scrollView.contentView)
                host.layoutSubtreeIfNeeded()
            }
        }
        let sorted = steps.sorted()
        line(String(format: "scroll steps=%d total=%.1fms mean=%.2fms p95=%.2fms max=%.2fms",
                     steps.count, steps.reduce(0, +), steps.reduce(0, +) / Double(max(steps.count, 1)),
                     sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)], sorted.last ?? 0))
        let drawScrolled = time { draw(host) }
        line(String(format: "drawAtBottom=%.1fms", drawScrolled))

        // Row helpers in isolation.
        let link = MeetParticipantLink(participants: { people.participants(forCard: $0) }, revision: people.revision) { _ in }
        let feed = model.feedItems
        line(String(format: "avatars(all cards) median=%.2fms", median(5) { for card in feed { _ = link.avatars(card: card.id, names: card.attendees) } }))
        line(String(format: "format time(all cards) median=%.2fms", median(5) { for card in feed { _ = model.formatted(card.date, "HH:mm") } }))
        withExtendedLifetime((window, host, calendars, people)) {}
        window.contentView = nil
        print("FEEDPROBE-REPORT [\(name)]\n" + report.joined(separator: "\n"))
    }

    private func draw(_ view: NSView) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
    }
    private func until(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = CFAbsoluteTimeGetCurrent() + 120; while CFAbsoluteTimeGetCurrent() < deadline { if condition() { return }; try await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Condition not met")
    }
    private func time(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent(); body(); return (CFAbsoluteTimeGetCurrent() - start) * 1000
    }
    private func median(_ runs: Int, _ body: () -> Void) -> Double {
        let limit = Int(ProcessInfo.processInfo.environment["MEET_FEED_PERF_RUNS"] ?? "") ?? runs
        let values = (0..<min(runs, limit)).map { _ in time(body) }.sorted()
        return values[values.count / 2]
    }
    private func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants($0, type) }
    }
}

/// Records the longest gap between 2 ms main-queue timer fires: how long the main thread was blocked.
@MainActor final class MainHangMonitor {
    private var timer: DispatchSourceTimer?
    private var last = CFAbsoluteTimeGetCurrent()
    private(set) var maxGap: Double = 0
    /// Sum of gap time beyond one 16 ms frame.
    private(set) var busy: Double = 0
    func start() {
        last = CFAbsoluteTimeGetCurrent()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent(), gap = (now - self.last) * 1000
                self.maxGap = max(self.maxGap, gap); if gap > 16 { self.busy += gap - 16 }
                self.last = now
            }
        }
        timer.resume(); self.timer = timer
    }
    func stop() { timer?.cancel(); timer = nil }
}
