import AppKit
import XCTest
@testable import MeetKit

@MainActor final class CustomIconColorCompletionTests: XCTestCase {
    func testOpenOnCalendarThenPickStarThenCompleteColorKeepsStar() async throws {
        let session = try await ColorCompletionSession()
        defer { session.close() }
        XCTAssertEqual(try session.storedIcon(), "lucide:calendar:teal")
        XCTAssertTrue(session.model.setCardIcon(.lucide("star", color: .teal)))
        XCTAssertEqual(try session.storedIcon(), "lucide:star:teal")

        // Retain the completion installed when Custom opened on Calendar. No
        // render refresh is allowed to hide the stale captured picker value.
        XCTAssertEqual(session.picker.currentIcon, "lucide:calendar:teal")
        session.completeColor()
        XCTAssertEqual(try session.storedIcon(), "lucide:star:#12ab34")
    }

    func testMCPChangesIconWhilePanelIsOpenThenCompletionKeepsMCPName() async throws {
        let session = try await ColorCompletionSession()
        defer { session.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("clr-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let calendars = CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: session.defaults), clock: FakeCalendarClock(session.now))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) {
            try await session.model.respondToAgent($0, calendars: calendars)
        }
        defer { socket.stop() }
        let server = MeetMCPServer(database: session.database, now: { session.now }, timeZone: .gmt, socketDirectory: directory)
        let id = session.id.uuidString
        let saved = try await Task.detached {
            try server.call("update_meeting", ["meeting": id, "icon": "star", "iconColor": "teal"])
        }.value
        XCTAssertEqual(saved["icon"] as? String, "star")
        XCTAssertEqual(try session.storedIcon(), "lucide:star:teal")
        XCTAssertEqual(session.picker.currentIcon, "lucide:calendar:teal")
        session.completeColor()
        let read = try server.call("get_meeting", ["meeting": id])
        XCTAssertEqual(read["icon"] as? String, "star")
        XCTAssertEqual(read["iconColor"] as? String, "#12ab34")
        XCTAssertEqual(try session.storedIcon(), "lucide:star:#12ab34")
    }

    func testPendingColorDoesNotMaterializeLiveCalendarCardWithoutLucide() async throws {
        let now = calendarDate("2026-11-11T12:00:00Z")
        let event = meetingEvent("pending-color", now.addingTimeInterval(3600))
        let suite = "test-icon-color-pending-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendars = CalendarModel(source: FakeCalendarSource(events: [event]),
            preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), now: { now })
        model.configureMeetings(calendars)
        model.selectedID = event.meetingID
        XCTAssertNotNil(model.selectedNote)
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), select: model.setCardIcon)
        let before = try db.meetingSnapshot()
        picker.setColor(.red)
        XCTAssertEqual(try db.meetingSnapshot(), before, "Choosing a pending color must not create an otherwise undecorated live card")
    }

    func testCompletionCannotResurrectLucideAfterOwnerChoosesEmojiOrReset() async throws {
        for replacement: CardIcon in [.emoji("😀"), .clear] {
            let session = try await ColorCompletionSession()
            defer { session.close() }
            XCTAssertTrue(session.model.setCardIcon(replacement))
            let before = try session.database.meetingSnapshot()
            session.completeColor()
            XCTAssertEqual(try session.database.meetingSnapshot(), before,
                           "A color-only completion must not replace an emoji or undo Reset")
        }
    }
}

/// Real panel -> retained production picker completion -> live model -> SQLite.
/// The picker stays at its initial Calendar value throughout each session.
@MainActor private final class ColorCompletionSession {
    let now = calendarDate("2026-11-11T12:00:00Z")
    let database: MeetDatabase
    let id: UUID
    let model: MeetModel
    let picker: MeetNoteIconPicker
    let controller = NoteIconColorPanel()
    let window: NSWindow
    let panel: NSColorPanel
    let defaults: UserDefaults
    private let suite = "test-icon-color-completion-" + UUID().uuidString

    init() async throws {
        database = try MeetDatabase(url: nil, profileColor: { .teal })
        id = try XCTUnwrap(database.save(recording: syntheticRecord("completion", "2026-11-11T10:00:00"), transcript: "Text")).id
        try database.updateCard(id, icon: .lucide("calendar", color: .teal))
        let date = now
        model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(now), now: { date })
        let noteID = id
        await model.waitForNotes { $0.contains { $0.id == noteID } }
        model.selectedID = id
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), currentIcon: "lucide:calendar:teal",
                                   tileColor: .teal, select: model.setCardIcon)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 412, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(NoteIconColorAnchorView(controller: controller))
        controller.open(initial: picker.color, changed: picker.setColor)
        panel = try XCTUnwrap(controller.panel)
    }
    func completeColor() {
        panel.color = NSColor(srgbRed: 18.0 / 255, green: 171.0 / 255, blue: 52.0 / 255, alpha: 1)
        controller.colorChanged(panel)
    }
    func storedIcon() throws -> String? {
        try MeetingCardResolver(snapshot: database.meetingSnapshot()).resolve(id.uuidString).icon
    }
    func close() {
        controller.close()
        window.close()
        defaults.removePersistentDomain(forName: suite)
    }
}
