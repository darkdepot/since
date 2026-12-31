import AppKit
import Combine
import SwiftUI
import XCTest
@testable import MeetKit

@MainActor final class CustomIconColorSyncTests: XCTestCase {
    func testPresetThenSameCustomHexAppliesAndPanelFollowsStoredColor() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        scene.picker.setColor(.red)
        await scene.renderStoredSelection()
        XCTAssertEqual(NoteIconColor(nsColor: scene.panel.color)?.rawValue, scene.hex(.red))
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "lucide:calendar:#12ab34")
    }

    func testMCPChangeThenSameCustomHexAppliesWithoutDependingOnRender() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let calendars = CalendarModel(source: MeetingTestSource([]), preferences: CalendarPreferences(defaults: scene.defaults), clock: FakeCalendarClock(scene.now))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await scene.model.respondToAgent($0, calendars: calendars) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: scene.db, now: { scene.now }, timeZone: .gmt, socketDirectory: directory)
        let id = scene.id.uuidString
        _ = try await Task.detached { try server.call("update_meeting", ["meeting": id, "icon": "calendar", "iconColor": "red"]) }.value
        // No view refresh can be necessary for accepting an intentional selection.
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "lucide:calendar:#12ab34")
        _ = try await Task.detached { try server.call("update_meeting", ["meeting": id, "icon": "calendar", "iconColor": "blue"]) }.value
        let beforeSync = try scene.db.meetingSnapshot()
        await scene.renderStoredSelection()
        XCTAssertEqual(NoteIconColor(nsColor: scene.panel.color)?.rawValue, scene.hex(.blue))
        XCTAssertEqual(try scene.db.meetingSnapshot(), beforeSync, "Programmatic panel sync cannot write")
        scene.pick("#12ab34")
        XCTAssertEqual(try server.call("get_meeting", ["meeting": id])["iconColor"] as? String, "#12ab34")
    }

    func testExternalResetThenPickDoesNotRestoreLucideAndLaterSameHexStillApplies() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        XCTAssertTrue(scene.model.setCardIcon(.clear))
        await scene.renderStoredSelection()
        XCTAssertEqual(NoteIconColor(nsColor: scene.panel.color)?.rawValue, scene.hex(.teal))
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "")
        XCTAssertTrue(scene.model.setCardIcon(.lucide("star", color: .blue)))
        await scene.renderStoredSelection()
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "lucide:star:#12ab34")
    }

    func testCustomCompletionAndDuplicateUseCurrentStoredValueForDeduplication() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        scene.pick("#abcdef")
        XCTAssertEqual(try scene.icon(), "lucide:calendar:#abcdef")
        let first = try scene.db.meetingSnapshot()
        scene.controller.colorChanged(scene.panel)
        XCTAssertEqual(try scene.db.meetingSnapshot(), first, "Duplicate completion cannot advance iconSeq")
        XCTAssertTrue(scene.model.setCardIcon(.lucide("calendar", color: .red)))
        // Re-select the same panel hex before any render after the external write.
        scene.controller.colorChanged(scene.panel)
        XCTAssertEqual(try scene.icon(), "lucide:calendar:#abcdef")
    }

    func testPickerResetClosesPanelAndLatePickCannotUndoReset() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        scene.picker.resetIcon()
        XCTAssertNil(scene.controller.panel)
        XCTAssertEqual(try scene.icon(), "")
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "")
        XCTAssertTrue(scene.model.setCardIcon(.lucide("star", color: .red)))
        await scene.renderStoredSelection()
        let picker = scene.picker
        scene.controller.open(initial: .red, changed: picker.setColor)
        scene.pick("#12ab34")
        XCTAssertEqual(try scene.icon(), "lucide:star:#12ab34")
    }

    func testNoteSwitchBeforeViewRefreshCannotApplyOldCompletionToNewNote() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        let other = try XCTUnwrap(scene.db.save(recording: syntheticRecord("sync-before-render", "2026-11-11T09:00:00"), transcript: "Other"))
        try scene.db.updateCard(other.id, icon: .lucide("star", color: .red))
        await scene.model.waitForNotes { $0.contains { $0.id == other.id } }
        scene.model.selectedID = other.id
        let before = try scene.db.meetingSnapshot()
        // The retained handler still belongs to the previous picker/card. The
        // new owner must be protected even before SwiftUI closes the old panel.
        scene.controller.colorChanged(scene.panel)
        XCTAssertEqual(try scene.db.meetingSnapshot(), before)
    }

    func testNoteSwitchWithSameColorClosesOldPanelAndRejectsLateAction() async throws {
        let scene = try await ColorSyncScene()
        defer { scene.close() }
        let other = try XCTUnwrap(scene.db.save(recording: syntheticRecord("sync-other", "2026-11-11T09:00:00"), transcript: "Other"))
        try scene.db.updateCard(other.id, icon: .lucide("star", color: try XCTUnwrap(NoteIconColor(rawValue: "#12ab34"))))
        await scene.model.waitForNotes { $0.contains { $0.id == other.id } }
        scene.model.selectedID = other.id
        await scene.renderStoredSelection()
        XCTAssertNil(scene.controller.panel)
        let before = try scene.db.meetingSnapshot()
        scene.controller.colorChanged(scene.panel)
        XCTAssertEqual(try scene.db.meetingSnapshot(), before)
    }
}

@MainActor private final class ColorSyncScene {
    let now = calendarDate("2026-11-11T12:00:00Z")
    let db: MeetDatabase
    let id: UUID
    let model: MeetModel
    let controller = NoteIconColorPanel()
    let defaults: UserDefaults
    let window: NSWindow
    let host: NSHostingView<MeetNoteIconPicker>
    let panel: NSColorPanel
    private let suite = "test-icon-color-sync-" + UUID().uuidString
    var picker: MeetNoteIconPicker {
        MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), cardID: model.selectedID,
            currentIcon: model.selectedNote?.icon, tileColor: model.selectedNote?.tileColor ?? .teal,
            select: model.setCardIcon, colorPanel: controller)
    }
    init() async throws {
        db = try MeetDatabase(url: nil, profileColor: { .teal })
        id = try XCTUnwrap(db.save(recording: syntheticRecord("sync", "2026-11-11T10:00:00"), transcript: "Text")).id
        try db.updateCard(id, icon: .lucide("calendar", color: try XCTUnwrap(NoteIconColor(rawValue: "#12ab34"))))
        let date = now
        model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), now: { date })
        let noteID = id
        await model.waitForNotes { $0.contains { $0.id == noteID } }
        model.selectedID = id
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let initial = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), cardID: id,
            currentIcon: "lucide:calendar:#12ab34", tileColor: .teal, select: model.setCardIcon, colorPanel: controller)
        host = NSHostingView(rootView: initial)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 412, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        controller.open(initial: try XCTUnwrap(NoteIconColor(rawValue: "#12ab34")), changed: initial.setColor)
        panel = try XCTUnwrap(controller.panel)
    }
    func renderStoredSelection() async {
        // Database observation is async. Wait for the real model's stored-icon projection.
        let expectedID = model.selectedID
        let expectedIcon = try? MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(expectedID!.uuidString).icon
        let delivered = observedExpectation("stored icon projection delivered") { [model] in model.selectedNote?.icon == expectedIcon }
        await XCTestCase().fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(model.selectedNote?.icon, expectedIcon)
        host.rootView = picker
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
    }
    func pick(_ hex: String) {
        panel.color = MeetColor.nsColor(hex: hex)
        controller.colorChanged(panel)
    }
    func icon() throws -> String? { try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(id.uuidString).icon }
    func hex(_ preset: NoteIconColor) -> String? { NoteIconColor(nsColor: NSColor(preset.color))?.rawValue }
    func close() { controller.close(); window.close(); defaults.removePersistentDomain(forName: suite) }
}
