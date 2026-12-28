import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

/// Which views re-run `body` when one piece of window state changes. The model is
/// observed per property: typing a title, a sync progress step or an agent write
/// must not re-render the whole window. Counts are printed as RENDERSCOPE lines.
@MainActor final class WindowRenderScopeTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private var window: NSWindow?

    struct Fixture {
        let db: MeetDatabase
        let model: MeetModel
        let first: MeetNote
        let second: MeetNote
        let host: NSHostingView<AnyView>
        let people: PeopleModel
        let promises: PromisesModel
    }

    override func tearDown() {
        window?.contentView = nil; window = nil
        MeetRenderProbe.stop()
        super.tearDown()
    }

    private func fixture(tab: NoteTab = .notes, open: Bool = true) async throws -> Fixture {
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let db = try MeetDatabase(url: nil, profileColor: { .teal })
        let notes = NotesModel(database: db, now: { self.now }, schedule: { _, _ in {} })
        db.notesModel = notes
        let first = try XCTUnwrap(db.save(recording: PlaudRecording(id: "scope-a", name: "First meeting", start: now.addingTimeInterval(-7200), duration: 1800),
                                          transcript: "Speaker 1 00:00:01\nHello there.\n\nSpeaker 2 00:00:05\nHi."))
        let second = try XCTUnwrap(db.save(recording: PlaudRecording(id: "scope-b", name: "Second meeting", start: now.addingTimeInterval(-3600), duration: 1800),
                                           transcript: "Speaker 1 00:00:01\nAnother one."))
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-86400)); preferences.automaticSync = false
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: preferences, timeZone: .gmt, now: { self.now })
        try await settle { model.feedItems.count == 2 }
        if open {
            model.selectedID = first.id
            model.selectedTab = tab
        }
        let size = NSSize(width: MeetWindowDimensions.width, height: MeetWindowDimensions.height)
        // The window's own People and Promises models: both follow the database.
        let people = PeopleModel.app(), promises = PromisesModel.app()
        let host = NSHostingView(rootView: AnyView(MeetView(model: model, people: people, promises: promises)
            .environment(\.meetNativeControls, false).frame(width: size.width, height: size.height)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        self.window = window
        try await pump(host, for: 0.3)
        try await settle { people.store is DatabasePeopleStore && promises.store is DatabasePromisesStore }
        try await pump(host, for: 0.1)
        return Fixture(db: db, model: model, first: first, second: second, host: host, people: people, promises: promises)
    }

    func pump(_ host: NSView, for seconds: TimeInterval = 0.05) async throws {
        let end = CFAbsoluteTimeGetCurrent() + seconds
        repeat {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        } while CFAbsoluteTimeGetCurrent() < end
        host.layoutSubtreeIfNeeded()
    }

    func settle(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    private func record(_ name: String, _ host: NSView, _ action: () async throws -> Void) async throws -> [String: Int] {
        MeetRenderProbe.start()
        try await action()
        try await pump(host)
        let counts = MeetRenderProbe.stop()
        let line = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        print("RENDERSCOPE [\(name)] total=\(counts.values.reduce(0, +)) \(line)")
        return counts
    }

    /// The meeting page and its editor do not re-render for a sync progress step.
    func testSyncProgressDoesNotRenderTheMeetingPageOrEditor() async throws {
        let f = try await fixture()
        let counts = try await record("sync progress x5 on meeting page", f.host) {
            for step in 1...5 {
                f.model.setProgress(ImportProgress(completed: step, total: 5))
                f.host.layoutSubtreeIfNeeded()
            }
        }
        for view in ["MeetView", "NotePageScreen", "MeetNotePage", "NoteScreen", "MeetNoteHeader", "MeetNoteSidebar", "NotesTabContent", "NotesEditor"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for a sync progress step")
        }
    }

    func testSyncProgressOnMeetingsRendersOnlyTheToolbar() async throws {
        let f = try await fixture(open: false)
        let counts = try await record("sync progress x5 on Meetings", f.host) {
            for step in 1...5 {
                f.model.setProgress(ImportProgress(completed: step, total: 5))
                f.host.layoutSubtreeIfNeeded()
            }
        }
        for view in ["MeetView", "HomeScreen", "HomeFeedList", "MeetAppSidebar"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for a sync progress step")
        }
    }

    /// One typed character re-renders the header, not the page, the tabs or the editor.
    func testTypingATitleRendersOnlyTheHeader() async throws {
        let f = try await fixture()
        f.model.beginRenaming()
        try await pump(f.host)
        let counts = try await record("title typing x5", f.host) {
            for character in "Hello" {
                f.model.titleDraft.append(character)
                f.host.layoutSubtreeIfNeeded()
            }
        }
        for view in ["MeetView", "NotePageScreen", "MeetNotePage", "NotesTabContent", "NotesEditor", "MeetNoteSidebar"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for a typed character")
        }
        XCTAssertLessThanOrEqual(counts["MeetNoteHeader", default: 0], 5)
    }

    func testSelectingAnotherMeeting() async throws {
        let f = try await fixture(tab: .transcript)
        let counts = try await record("select another meeting", f.host) {
            f.model.selectedID = f.second.id
            try await self.settle { f.model.selectedTranscript != .processing }
        }
        XCTAssertLessThanOrEqual(counts["MeetView", default: 0], 3)
        XCTAssertLessThanOrEqual(counts["NoteScreen", default: 0], 4)
    }

    /// An agent writes the Summary while the owner is in Notes: the editor stays as it is.
    func testAgentSummaryWriteDoesNotRenderTheEditor() async throws {
        let f = try await fixture()
        let counts = try await record("agent summary write (Notes open)", f.host) {
            _ = try await f.db.setSummary(id: f.first.id, markdown: "# Agent summary\n\nBody")
            try await self.settle { f.model.selectedSummary?.body.contains("Agent summary") == true }
        }
        for view in ["MeetView", "NotesTabContent", "NotesEditor", "MeetNoteSidebar"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for an agent Summary write")
        }
    }

    func testAgentSummaryWriteOnSummaryTab() async throws {
        let f = try await fixture(tab: .summary)
        let counts = try await record("agent summary write (Summary open)", f.host) {
            _ = try await f.db.setSummary(id: f.first.id, markdown: "# Agent summary\n\nBody")
            try await self.settle { f.model.selectedSummary?.body.contains("Agent summary") == true }
        }
        XCTAssertGreaterThan(counts["SummaryScreen", default: 0], 0, "The Summary tab shows the write")
        XCTAssertEqual(counts["MeetView", default: 0], 0)
    }

    /// An agent saves a promise or a person card while the owner is in Notes.
    func testAgentPromiseWrite() async throws {
        let f = try await fixture()
        let revision = f.promises.revision
        let counts = try await record("agent promise write (Notes open)", f.host) {
            _ = try f.db.createPromise(PromiseDraft(title: "Send the deck", direction: .owe, personName: "Laura"))
            try await self.settle { f.promises.revision != revision }
        }
        for view in ["MeetView", "NotesTabContent", "NotesEditor"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for an agent promise write")
        }
    }
    func testAgentPersonWrite() async throws {
        let f = try await fixture()
        let revision = f.people.revision
        let counts = try await record("agent person write (Notes open)", f.host) {
            _ = try f.db.savePerson(email: "laura@example.com", PersonChanges(name: "Laura"))
            try await self.settle { f.people.revision != revision }
        }
        for view in ["MeetView", "NotesTabContent", "NotesEditor"] {
            XCTAssertEqual(counts[view, default: 0], 0, "\(view) re-rendered for an agent person write")
        }
    }

    /// Layout time of the open meeting window for one change of each kind (median of 7).
    func testLayoutTimeForUnrelatedChanges() async throws {
        let f = try await fixture()
        f.model.beginRenaming()
        try await pump(f.host)
        var step = 0
        let progress = median(7) { step += 1; f.model.setProgress(ImportProgress(completed: step, total: 100)); f.host.layoutSubtreeIfNeeded() }
        let typing = median(7) { f.model.titleDraft.append("x"); f.host.layoutSubtreeIfNeeded() }
        print(String(format: "RENDERSCOPE [layout ms] progressStep=%.2f titleChar=%.2f", progress, typing))
    }

    /// The same at 2,000 meetings (Debug): Meetings open, then a meeting page with Notes.
    func testLayoutTimeAtTwoThousandMeetings() async throws {
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let (db, now) = try FeedPerformanceTests.fixture()
        let preferences = MemoryFeedPreferences(now.addingTimeInterval(-3 * 365 * 86_400)); preferences.automaticSync = false
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: preferences, timeZone: .gmt, now: { now })
        try await settle { model.feedItems.count == 2_000 }
        let size = NSSize(width: MeetWindowDimensions.width, height: MeetWindowDimensions.height)
        let host = NSHostingView(rootView: AnyView(MeetView(model: model, people: PeopleModel(store: InMemoryPeopleStore(), timeZone: .gmt, now: { now }))
            .environment(\.meetNativeControls, false).frame(width: size.width, height: size.height)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        self.window = window
        try await pump(host, for: 0.3)
        var step = 0
        let home = median(9) { step += 1; model.setProgress(ImportProgress(completed: step, total: 1_000)); host.layoutSubtreeIfNeeded() }
        model.selectedID = model.feedItems.first { $0.recording != nil }?.id
        model.selectedTab = .notes
        try await pump(host, for: 0.3)
        let page = median(9) { step += 1; model.setProgress(ImportProgress(completed: step, total: 1_000)); host.layoutSubtreeIfNeeded() }
        model.beginRenaming()
        try await pump(host)
        let typing = median(9) { model.titleDraft.append("x"); host.layoutSubtreeIfNeeded() }
        print(String(format: "RENDERSCOPE [layout ms at 2000] progressStepMeetings=%.2f progressStepMeetingPage=%.2f titleChar=%.2f", home, page, typing))
    }

    private func median(_ runs: Int, _ body: () -> Void) -> Double {
        var values: [Double] = []
        for _ in 0..<runs { let start = CFAbsoluteTimeGetCurrent(); body(); values.append((CFAbsoluteTimeGetCurrent() - start) * 1000) }
        return values.sorted()[runs / 2]
    }
}
