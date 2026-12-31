import XCTest
import SwiftUI
import AppKit
import Combine
@testable import MeetKit

/// Host gate: deliberately skipped in the worker. Real controls, split view and window events.
@MainActor final class ToolbarHostTests: XCTestCase {
    func testPinnedControlsReceiveWindowClicksAboveBothSplitViewStates() async throws {
        guard ProcessInfo.processInfo.environment["MEET_HOST_UI_TESTS"] == "1" else {
            throw XCTSkip("Requires WindowServer; opt in with MEET_HOST_UI_TESTS=1 swift test --package-path Meet/MeetKit")
        }
        _ = NSApplication.shared
        let source = ImportSource([[]])
        let now = Date()
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
                              preferences: MemoryFeedPreferences(now), now: { now })
        await model.start()
        let navigation = SidebarCoordinator { false }
        var searchCalls = 0
        let searchSubscription = ObservedValues({ model.searchPresented }, willChange: { wasPresented in if !wasPresented { searchCalls += 1 } })
        defer { withExtendedLifetime(searchSubscription) {} }
        let host = NSHostingView(rootView: MeetView(model: model, navigation: navigation)
            .environment(\.meetNativeControls, true).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = host
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        try await settle(host)
        let split = try XCTUnwrap(findSplitView(host))
        let item = try XCTUnwrap((split.delegate as? NSSplitViewController)?.splitViewItems.first)

        for collapsed in [false, true] {
            if navigation.isCollapsed != collapsed { navigation.toggleOnHome() }
            try await settle(host)
            XCTAssertEqual(item.isCollapsed, collapsed)
            let sidebarPoint = CGPoint(x: collapsed ? 98 : 196, y: 26)
            let searchPoint = CGPoint(x: collapsed ? 128 : 176, y: 26)
            for point in [sidebarPoint, searchPoint] {
                let hit = try XCTUnwrap(host.hitTest(host.convert(topPoint(point, in: host), to: host.superview)), "No control at \(point)")
                XCTAssertFalse(hit === split || hit.isDescendant(of: split), "Split column consumed pinned control hit at \(point)")
            }
            try click(sidebarPoint, window: window, host: host)
            try await settle(host)
            XCTAssertEqual(navigation.isCollapsed, !collapsed)
            XCTAssertEqual(item.isCollapsed, !collapsed, "Window click must reach the sidebar action")
            try click(CGPoint(x: !collapsed ? 98 : 196, y: 26), window: window, host: host)
            try await settle(host)
            XCTAssertEqual(item.isCollapsed, collapsed)
            let before = searchCalls
            XCTAssertFalse(model.searchPresented)
            try click(searchPoint, window: window, host: host)
            try await settle(host)
            XCTAssertEqual(searchCalls, before + 1, "The single pinned Search button must open Search exactly once")
            XCTAssertTrue(model.searchPresented, "Window click must open the Search overlay, not a coming-soon popover")
            XCTAssertTrue(model.searchQuery.isEmpty)
            model.closeSearch()
            try await settle(host)
            XCTAssertFalse(model.searchPresented)
        }
    }

    /// The toolbar buttons, the page title and the main panel edge start, turn back and stop
    /// with the sidebar. Every frame is compared with the sidebar column's own width in that frame.
    func testButtonsTitleAndPanelEdgeMoveWithTheSidebarFrameByFrame() async throws {
        guard ProcessInfo.processInfo.environment["MEET_HOST_UI_TESTS"] == "1" else {
            throw XCTSkip("Requires WindowServer; opt in with MEET_HOST_UI_TESTS=1 swift test --package-path Meet/MeetKit")
        }
        _ = NSApplication.shared
        let now = Date()
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil),
                              preferences: MemoryFeedPreferences(now), now: { now })
        await model.start()
        let navigation = SidebarCoordinator { false }
        let glyphs = GlyphFrames()
        let host = NSHostingView(rootView: MeetView(model: model, navigation: navigation)
            .environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetButtonGlyphBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { glyphs.frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = host
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        try await settle(host)
        let split = try XCTUnwrap(findSplitView(host))
        let item = try XCTUnwrap((split.delegate as? NSSplitViewController)?.splitViewItems.first)
        func frame() throws -> (hidden: CGFloat, sidebar: CGFloat, search: CGFloat, title: CGFloat) {
            host.layoutSubtreeIfNeeded()
            let width = item.isCollapsed ? 0 : split.subviews[0].frame.width
            let sidebar = try XCTUnwrap(glyphs.frames[.sidebar]), search = try XCTUnwrap(glyphs.frames[.search])
            // The title is the first ink in the bar right of the panel edge and both glyphs (they
            // swap order on the way).
            let start = max(split.subviews[1].frame.minX + MeetSpace.s100 + 4, search.maxX + 2, sidebar.maxX + 2)
            return (1 - width / MeetLayout.sidebar, sidebar.minX, search.minX, try XCTUnwrap(inkX(in: host, from: start)))
        }
        let shown = try frame()
        XCTAssertEqual(shown.hidden, 0)
        var moving = 0
        var firstStep: CGFloat?
        /// Positions at `p` (0 shown, 1 hidden): glyphs 188 → 90 and 168 → 120; the title rides the
        /// column (216 → 0), the panel inset (0 → 8) and the bar inset (16 → 144).
        func check(_ f: (hidden: CGFloat, sidebar: CGFloat, search: CGFloat, title: CGFloat), _ label: String) {
            let p = f.hidden
            if p > 0.02 && p < 0.98 { moving += 1 }
            if p > 0, firstStep == nil { firstStep = p * MeetLayout.sidebar }
            XCTAssertEqual(f.sidebar, 188 - 98 * p, accuracy: 1.5, "\(label): Toggle sidebar at p \(p)")
            XCTAssertEqual(f.search, 168 - 48 * p, accuracy: 1.5, "\(label): Search at p \(p)")
            XCTAssertEqual(f.title, shown.title - 80 * p, accuracy: 1.5, "\(label): title at p \(p)")
        }
        func run(_ label: String, for seconds: Double, until stop: (CGFloat) -> Bool = { _ in false }) throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                let f = try frame()
                check(f, label)
                if stop(f.hidden) { return }
            }
            // A slow measurement can end the window mid-slide: let the clock land it.
            let landBy = Date().addingTimeInterval(1)
            while navigation.motion.progress != 0 && navigation.motion.progress != 1 && Date() < landBy {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            }
        }
        navigation.toggleOnHome()
        try run("hide", for: 0.5)
        XCTAssertGreaterThan(moving, 1, "Frames in the middle of the slide")
        // Slow, fast, slow from the first drawn frame: the edge starts with a few points, not
        // a third of the panel (preventing a 216 → 110 mid-slide jump).
        XCTAssertLessThan(try XCTUnwrap(firstStep), 25, "The slide starts without a jump")
        let hidden = try frame()
        XCTAssertEqual(hidden.hidden, 1)
        XCTAssertEqual(hidden.title, shown.title - 80, accuracy: 1)
        moving = 0
        navigation.toggleOnHome()
        try run("show, then a second click", for: 0.5) { $0 < 0.6 }
        navigation.toggleOnHome()
        try run("turned back", for: 0.5)
        let back = try frame()
        XCTAssertGreaterThan(moving, 1)
        XCTAssertEqual(back.hidden, 1, "The second click returns everything to where it was")
        XCTAssertEqual(back.title, hidden.title, accuracy: 0.5)
        XCTAssertEqual(back.sidebar, hidden.sidebar, accuracy: 0.5)
        XCTAssertEqual(back.search, hidden.search, accuracy: 0.5)
    }

    /// The x of the first pixel in the page bar's text band that differs from the bar background.
    private func inkX(in view: NSView, from x: CGFloat) -> CGFloat? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let rows = stride(from: 22.0, through: 36.0, by: 1.0).map { Int($0 * scale) }
        guard let background = rep.colorAt(x: Int(x * scale), y: Int(29 * scale))?.usingColorSpace(.sRGB) else { return nil }
        for column in Int(x * scale)..<Int(min(view.bounds.width, x + 300) * scale) {
            for row in rows {
                guard let color = rep.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { continue }
                let delta = abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                    + abs(color.blueComponent - background.blueComponent)
                if delta > 0.3 { return CGFloat(column) / scale }
            }
        }
        return nil
    }
    private func topPoint(_ point: CGPoint, in view: NSView) -> CGPoint {
        CGPoint(x: view.bounds.minX + point.x, y: view.isFlipped ? view.bounds.minY + point.y : view.bounds.maxY - point.y)
    }
    private func click(_ point: CGPoint, window: NSWindow, host: NSView) throws {
        let location = host.convert(topPoint(point, in: host), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
    }
    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        // Await the default AppKit animation duration and queued SwiftUI layout/Search overlay work.
        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
    }
    private func findSplitView(_ view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        return view.subviews.compactMap { findSplitView($0) }.first
    }
}

@MainActor private final class GlyphFrames { var frames: [MeetToolbarControl: CGRect] = [:] }
