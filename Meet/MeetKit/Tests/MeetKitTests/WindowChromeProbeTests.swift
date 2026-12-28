import XCTest
import AppKit
@testable import MeetKit

final class WindowChromeProbeTests: XCTestCase {
    func testDisabledProbeDoesNotEmitOrChangeFrameNotifications() {
        let view = NSView()
        view.postsFrameChangedNotifications = false
        var lines: [String] = []
        let probe = MeetWindowProbe(view: view, enabled: false) { lines.append($0) }
        XCTAssertNil(probe)
        XCTAssertFalse(view.postsFrameChangedNotifications)
        XCTAssertTrue(lines.isEmpty)
    }

    func testProbeRecordsNativeButtonFramesAndWindowEventsWithoutMovingButtons() throws {
        let window = makeWindow()
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let original = zoom.frame
        var lines: [String] = []
        let probe = try XCTUnwrap(MeetWindowProbe(view: view, enabled: true) { lines.append($0) })
        probe.windowDidChange()
        for (name, event) in [
            (NSWindow.didResizeNotification, "didResize"),
            (NSWindow.didEndLiveResizeNotification, "didEndLiveResize"),
            (NSWindow.didBecomeKeyNotification, "didBecomeKey"),
            (NSWindow.didChangeScreenNotification, "didChangeScreen"),
            (NSWindow.didExitFullScreenNotification, "didExitFullScreen")
        ] {
            NotificationCenter.default.post(name: name, object: window)
            XCTAssertEqual(try decode(try XCTUnwrap(lines.last))["event"] as? String, event)
        }
        let record = try decode(try XCTUnwrap(lines.last))
        XCTAssertNotNil(record["timestamp"] as? String)
        XCTAssertNotNil(record["uptime"] as? Double)
        let buttons = try XCTUnwrap(record["buttons"] as? [[String: Any]])
        XCTAssertEqual(buttons.compactMap { $0["button"] as? String }, ["closeButton", "miniaturizeButton", "zoomButton"])
        XCTAssertEqual(buttons.last?["frame"] as? [Double], [original.minX, original.minY, original.width, original.height])
        XCTAssertNotNil(buttons.last?["parent"] as? [String: Any])
        XCTAssertEqual(zoom.frame, original, "The probe must only observe geometry")
        withExtendedLifetime(probe) {}
    }

    func testProbeTracksReplacementButtonParentAndItsFrameChanges() throws {
        let window = makeWindow()
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let originalParent = try XCTUnwrap(zoom.superview)
        let originalFrame = zoom.frame
        let replacement = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        replacement.postsFrameChangedNotifications = false
        view.addSubview(replacement)
        defer { originalParent.addSubview(zoom); zoom.frame = originalFrame }
        var lines: [String] = []
        var probe = MeetWindowProbe(view: view, enabled: true) { lines.append($0) }
        probe?.windowDidChange()
        replacement.addSubview(zoom)
        probe?.record("layout:before")
        replacement.frame.origin.x += 1
        let record = try decode(try XCTUnwrap(lines.last))
        XCTAssertEqual(record["event"] as? String, "frameDidChange:zoomButton.parent")
        let buttons = try XCTUnwrap(record["buttons"] as? [[String: Any]])
        let parent = try XCTUnwrap(buttons.last?["parent"] as? [String: Any])
        XCTAssertEqual(parent["frame"] as? [Double], [1, 0, 200, 100])
        probe = nil
        XCTAssertFalse(replacement.postsFrameChangedNotifications)
    }

    func testProbeCapturesFrameDriftAndRestoresNotificationFlagsWhenReleased() throws {
        let window = makeWindow()
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        zoom.postsFrameChangedNotifications = false
        var lines: [String] = []
        var probe = MeetWindowProbe(view: view, enabled: true) { lines.append($0) }
        probe?.windowDidChange()
        var shifted = zoom.frame
        shifted.origin.y -= 10
        zoom.frame = shifted
        let record = try decode(try XCTUnwrap(lines.last))
        XCTAssertEqual(record["event"] as? String, "frameDidChange:zoomButton")
        XCTAssertEqual(zoom.frame, shifted, "Diagnostics must preserve the observed defect")
        probe = nil
        XCTAssertFalse(zoom.postsFrameChangedNotifications)
        let count = lines.count
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(lines.count, count, "Released probes must remove window observers")
    }

    func testMovingProbeToAnotherWindowStopsObservingOldButtonsAndWindow() throws {
        let first = makeWindow()
        let second = makeWindow()
        defer { first.close(); second.close() }
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        first.contentView?.addSubview(view)
        let firstZoom = try XCTUnwrap(first.standardWindowButton(.zoomButton))
        firstZoom.postsFrameChangedNotifications = false
        var lines: [String] = []
        let probe = try XCTUnwrap(MeetWindowProbe(view: view, enabled: true) { lines.append($0) })
        probe.windowDidChange()
        second.contentView?.addSubview(view)
        probe.windowDidChange()
        XCTAssertFalse(firstZoom.postsFrameChangedNotifications)
        let count = lines.count
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: first)
        XCTAssertEqual(lines.count, count)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: second)
        XCTAssertEqual(lines.count, count + 1)
        XCTAssertEqual(try decode(try XCTUnwrap(lines.last))["window"] as? Int, second.windowNumber)
        withExtendedLifetime(probe) {}
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func decode(_ line: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
}
