import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Only a click on the scrim closes its window; dragging Meet by its top does not. A promise
/// row and a group header answer a click wherever they light, except their own buttons.
@MainActor final class ScrimDragAndRowClick357Tests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() {
        windows.forEach { MeetUITestHelpers.tearDownWindow($0) }
        windows.removeAll()
        super.tearDown()
    }

    // 1. Press, move, release closes nothing; press and release in place closes once.
    func testScrimClosesOnAClickNotOnADrag() async throws {
        _ = NSApplication.shared
        var closed = 0
        // The app window: content under a transparent titlebar.
        let host = NSHostingView(rootView: ZStack { Color.white; MeetScrim { closed += 1 } })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = host
        windows.append(window)
        window.makeKeyAndOrderFront(nil)
        await settle(host)
        let origin = window.frame.origin
        for (name, point) in [("top bar", NSPoint(x: 400, y: host.bounds.height - 21)), ("scrim", NSPoint(x: 400, y: 250))] {
            // Meet dragged by its top: the window moves under a still pointer.
            try send(.leftMouseDown, point, window)
            await settle(host)
            window.setFrameOrigin(NSPoint(x: origin.x + 48, y: origin.y))
            try send(.leftMouseUp, point, window)
            await settle(host)
            XCTAssertEqual(closed, 0, "\(name): dragging Meet keeps the window open")
            window.setFrameOrigin(origin)

            // The pointer moves between press and release.
            let moved = NSPoint(x: point.x + 40, y: point.y - 8)
            try send(.leftMouseDown, point, window)
            try send(.leftMouseDragged, moved, window)
            try send(.leftMouseUp, moved, window)
            await settle(host)
            XCTAssertEqual(closed, 0, "\(name): a drag over the scrim keeps the window open")

            try send(.leftMouseDown, point, window)
            try send(.leftMouseUp, point, window)
            await settle(host)
            XCTAssertEqual(closed, 1, "\(name): a click closes the window once")
            closed = 0
        }
    }

    // 2. A click 3 pt in from any edge of a lit row opens it; the status glyph opens its menu only.
    func testPromiseRowAndGroupHeaderAnswerTheirWholeHighlight() async throws {
        var opened = 0, toggled = 0, added = 0
        var frames: [String: CGRect] = [:]
        let promise = Promise(title: "Send the deck", direction: .owe, personName: "Robin", createdAt: PeoplePreview.now)
        let root = VStack(spacing: 0) {
            MeetPromiseGroupHeader(direction: .owe, count: 1, toggle: { toggled += 1 }, add: { added += 1 })
            MeetPromiseRow(promise: promise, due: "Fri", counterpart: .init(person: nil, name: "Robin"), open: { opened += 1 })
                .meetShellMeasurement("full-row")
            MeetPromiseRow(promise: promise, counterpart: .init(person: nil, name: "Robin"), showsMeeting: false, compact: true, open: { opened += 1 })
                .meetShellMeasurement("compact-row")
        }.frame(width: 700).padding(20)
            .frame(width: 760, height: 220, alignment: .topLeading).environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames = a.mapValues { p[$0] } }(); Color.clear } }
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: root, width: 760, height: 220)
        windows.append(window)
        window.makeKeyAndOrderFront(nil)
        await settle(host)

        for id in ["full-row", "compact-row"] {
            let row = try XCTUnwrap(frames[id], id)
            for point in edgePoints(row) {
                opened = 0
                try await click(point, window, host)
                XCTAssertEqual(opened, 1, "\(id): a click at \(point) in \(row) opens the promise")
            }
        }
        // Either row's glyph (both rows name it alike).
        let status = try XCTUnwrap(frames["promise-status-button"])
        opened = 0
        try await click(CGPoint(x: status.midX, y: status.midY), window, host)
        XCTAssertEqual(opened, 0, "The status glyph does not open the promise")
        XCTAssertTrue(MeetOpenPopovers.hasOpenPopover(in: window), "The status glyph opens its menu")
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        await settle(host)
        XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window))

        let header = try XCTUnwrap(frames["promise-group-header"])
        for point in edgePoints(header) {
            toggled = 0
            try await click(point, window, host)
            XCTAssertEqual([toggled, added], [1, 0], "A click at \(point) in \(header) folds the group")
        }
        let add = try XCTUnwrap(frames["promise-group-add"])
        toggled = 0
        try await click(CGPoint(x: add.midX, y: add.midY), window, host)
        XCTAssertEqual([toggled, added], [0, 1], "«+» only adds")
    }

    // 3. The other list row whose highlight outgrew its click: a space resource (card rows light 4 pt in).
    func testResourceRowAnswersItsWholeHighlight() async throws {
        var opened = 0, removed = 0
        var frames: [String: CGRect] = [:]
        let root = MeetResourceRow(resource: SpacesPreview.resources[0], remove: { removed += 1 }, open: { _ in opened += 1 })
            .frame(width: 388).padding(20).environment(\.meetPreviewState, .hover)
            .frame(width: 460, height: 100, alignment: .topLeading).environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames = a.mapValues { p[$0] } }(); Color.clear } }
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: root, width: 460, height: 100)
        windows.append(window)
        window.makeKeyAndOrderFront(nil)
        await settle(host)
        let row = try XCTUnwrap(frames["space-resource-row"]).insetBy(dx: MeetSpace.s050, dy: 0)
        let remove = try XCTUnwrap(frames["space-resource-remove"])
        for point in edgePoints(row) where !remove.contains(point) {
            opened = 0
            try await click(point, window, host)
            XCTAssertEqual([opened, removed], [1, 0], "A click at \(point) in \(row) opens the resource")
        }
        try await click(CGPoint(x: remove.midX, y: remove.midY), window, host)
        XCTAssertEqual(removed, 1, "«✕» only removes")
    }

    // MARK: - Helpers

    /// 3 pt in from each edge: the corners, the top and bottom middle; and the middle, once only.
    private func edgePoints(_ frame: CGRect) -> [CGPoint] {
        [CGPoint(x: frame.minX + 3, y: frame.minY + 3), CGPoint(x: frame.midX, y: frame.minY + 3),
         CGPoint(x: frame.midX, y: frame.maxY - 3), CGPoint(x: frame.maxX - 3, y: frame.maxY - 3),
         CGPoint(x: frame.midX, y: frame.midY)]
    }
    /// SwiftUI frames are top-left; window points are bottom-left.
    private func click(_ point: CGPoint, _ window: NSWindow, _ host: NSView) async throws {
        let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
        try send(.leftMouseDown, location, window)
        try send(.leftMouseUp, location, window)
        await settle(host)
    }
    private func send(_ type: NSEvent.EventType, _ point: NSPoint, _ window: NSWindow) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
    }
    private func settle(_ host: NSView) async {
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(10)) }
    }
}
