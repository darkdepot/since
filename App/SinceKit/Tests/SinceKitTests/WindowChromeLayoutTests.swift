import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class WindowChromeLayoutTests: XCTestCase {
    func testWonderCentersAreRouteSpecificAndIndependentOfNativeButtonSize() {
        let centers: [(MeetWindowLayout, CGFloat, CGFloat)] = [(.home, 22, 26), (.note, 25, 29)]
        for (layout, firstX, y) in centers {
            for size: CGFloat in [12, 14] {
                for index in 0..<3 {
                    let frame = MeetWindowChrome.trafficLightFrame(index: index, size: CGSize(width: size, height: size), layout: layout)
                    XCTAssertEqual(frame.midX, firstX + CGFloat(index * 20))
                    XCTAssertEqual(frame.midY, y)
                    XCTAssertEqual(frame.size, CGSize(width: size, height: size))
                }
            }
        }
        XCTAssertEqual(MeetWindowLayout.note.trafficLightsOrigin, CGPoint(x: 19, y: 23), "Panel inset 8 + pl 11")
        XCTAssertEqual(MeetWindowLayout.home.trafficLightsOrigin, CGPoint(x: 16, y: 20), "Sidebar padding 8 + row pl 8")
    }

    func testFrameNotificationRepairsSearchResetWithoutAnotherLayoutOrResize() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let chrome = MeetWindowChrome.ChromeView()
        let content = try XCTUnwrap(window.contentView)
        chrome.frame = content.bounds
        content.addSubview(chrome)
        chrome.layoutSubtreeIfNeeded()
        chrome.layout()
        await drainMainQueue()
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        let expected = buttons.enumerated().map { index, button in
            chrome.convert(MeetWindowChrome.trafficLightFrame(index: index, size: button.frame.size), to: button.superview)
        }
        // Values recorded twice in the Meet Dev probe. No ChromeView layout follows.
        buttons[0].setFrameOrigin(CGPoint(x: 9, y: 9))
        buttons[1].setFrameOrigin(CGPoint(x: 32, y: 9))
        XCTAssertNotEqual(buttons.map(\.frame), expected, "The fixture must actually reproduce the external frame reset")
        chrome.needsLayout = false
        await drainMainQueue()
        XCTAssertEqual(buttons.map(\.frame), expected)
    }

    func testRepeatedLayoutAndSelfNotificationsDoNotWriteFramesOrKeepScheduling() async throws {
        let (window, chrome) = makeWindow()
        defer { window.close() }
        chrome.layout()
        await drainMainQueue()
        let buttons = try nativeButtons(window)
        let original = buttons.map(\.frame)
        var changes = 0
        let observers = buttons.map { button in
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil) { _ in changes += 1 }
        }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        for _ in 0..<3 { chrome.layout() }
        await drainMainQueue()
        XCTAssertEqual(buttons.map(\.frame), original)
        XCTAssertEqual(changes, 0, "Idempotent layout must not write equal frames")
        buttons[0].frame.origin.x += 10
        buttons[1].frame.origin.y -= 10
        chrome.needsLayout = false
        await drainMainQueue()
        XCTAssertEqual(buttons.map(\.frame), original)
        XCTAssertLessThanOrEqual(changes, 4, "Two external writes and two corrections; own events must not loop")
        let settled = changes
        await drainMainQueue()
        XCTAssertEqual(changes, settled)
    }

    func testSearchCopiesReserveTheSameCentersWhileNativeButtonsAreHiddenAndRestored() async throws {
        let (window, chrome) = makeWindow()
        defer { window.close() }
        chrome.layoutKind = .note
        for searching in [false, true, false, true, false] {
            chrome.searchPresented = searching
            chrome.layout()
            await drainMainQueue()
            let buttons = try nativeButtons(window)
            for (index, button) in buttons.enumerated() {
                let replica = MeetWindowChrome.trafficLightFrame(index: index, size: CGSize(width: 12, height: 12), layout: .note)
                let native = chrome.convert(button.frame, from: button.superview)
                XCTAssertEqual(native.midX, replica.midX)
                XCTAssertEqual(native.midY, replica.midY)
                XCTAssertEqual(button.isHidden, searching)
            }
        }
    }

    func testMovingChromeRestoresOldWindowFlagsAndDropsQueuedCorrections() async throws {
        let (first, chrome) = makeWindow()
        let (second, temporaryChrome) = makeWindow()
        temporaryChrome.removeFromSuperview()
        defer { first.close(); second.close() }
        chrome.layout()
        let oldButtons = try nativeButtons(first)
        oldButtons[0].frame.origin.y -= 10 // Schedule an old-window correction.
        chrome.removeFromSuperview()
        XCTAssertTrue(oldButtons.allSatisfy { !$0.postsFrameChangedNotifications })
        let content = try XCTUnwrap(second.contentView)
        chrome.frame = content.bounds
        content.addSubview(chrome)
        chrome.layout()
        await drainMainQueue()
        let expected = try nativeButtons(second).map(\.frame)
        oldButtons[0].setFrameOrigin(CGPoint(x: 3, y: 3))
        await drainMainQueue()
        XCTAssertEqual(oldButtons[0].frame.origin, CGPoint(x: 3, y: 3), "The old window is no longer corrected")
        XCTAssertEqual(try nativeButtons(second).map(\.frame), expected)
        chrome.removeFromSuperview()
        XCTAssertTrue(try nativeButtons(second).allSatisfy { !$0.postsFrameChangedNotifications })
    }

    func testReparentedButtonUsesNewCoordinateSpaceAndReleasesItsObservation() async throws {
        let (window, chrome) = makeWindow()
        defer { window.close() }
        chrome.layout()
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let originalParent = try XCTUnwrap(zoom.superview)
        let replacement = FlippedButtonParent(frame: CGRect(x: 40, y: 30, width: 200, height: 100))
        window.contentView?.addSubview(replacement)
        defer { originalParent.addSubview(zoom) }
        replacement.addSubview(zoom)
        chrome.layout() // Rebind on the new parent, without observing parent-frame notifications.
        zoom.frame.origin.x += 10
        chrome.needsLayout = false
        await drainMainQueue()
        let converted = chrome.convert(zoom.frame, from: replacement)
        XCTAssertEqual(converted.midX, 62)
        XCTAssertEqual(converted.midY, 26)
        chrome.removeFromSuperview()
        XCTAssertFalse(zoom.postsFrameChangedNotifications)
    }

    private func makeWindow() -> (NSWindow, MeetWindowChrome.ChromeView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.postsFrameChangedNotifications = false
        }
        let chrome = MeetWindowChrome.ChromeView()
        chrome.frame = window.contentView!.bounds
        window.contentView!.addSubview(chrome)
        return (window, chrome)
    }

    private func nativeButtons(_ window: NSWindow) throws -> [NSButton] {
        try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { try XCTUnwrap(window.standardWindowButton($0)) }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

private final class FlippedButtonParent: NSView { override var isFlipped: Bool { true } }
