import AppKit
import SwiftUI
import XCTest
import WhisprCore
@testable import WhisprMeetings
@testable import MeetKit

/// An open modal covers the whole page, its top bar included. Over the titlebar band
/// SwiftUI gives clicks only to controls, so the scrim is one button for every window.
@MainActor final class TopBarUnderWindow339Tests: XCTestCase {
    func testTopBarUnderTrimOrSplitActsAsItsScrim() async throws {
        _ = NSApplication.shared
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("top-bar-339", "2026-11-17T08:00:00"), transcript: "Synthetic transcript"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        model.selectedID = note.id
        // The app window: `.hiddenTitleBar`, content under a transparent titlebar.
        let host = NSHostingView(rootView: MeetView(model: model).environment(\.meetNativeControls, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = host
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        try await settle(host)
        XCTAssertGreaterThan(host.safeAreaInsets.top, 21, "The clicks below land in the titlebar band")

        // «…» is found by its menu anchor; Back sits at its place in the note bar (`note-back`).
        let anchor = try XCTUnwrap(descendants(host).first { type(of: $0) == NSView.self && $0.frame.size == CGSize(width: 32, height: 32) })
        let anchorFrame = anchor.convert(anchor.bounds, to: nil)
        let more = NSPoint(x: anchorFrame.midX, y: host.bounds.height - 21)
        // The panel's 8 pt inset, then Back at 79 in the bar (WindowShell272Tests); 16 pt into the button.
        let back = NSPoint(x: 8 + 79 + 16, y: more.y)
        XCTAssertTrue(anchorFrame.minY < more.y && more.y < anchorFrame.maxY, "21 pt from the top is on «…» and in the band")

        // The points are the live buttons: «…» opens the menu.
        try click(more, in: window)
        try await settle(host)
        XCTAssertTrue(MeetOpenPopovers.hasOpenPopover(in: window), "A click at this point opens «…» with no window over the page")
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        try await settle(host)
        XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window))

        for (name, point) in [("«…»", more), ("Back to Home", back)] {
            var closed = 0
            let editor = trimEditor()
            editor.close = { closed += 1; model.trimEditor = nil }
            model.trimEditor = editor
            try await settle(host)
            let frame = try XCTUnwrap(host.superview)
            let hit = try XCTUnwrap(frame.hitTest(frame.convert(point, from: nil)))
            XCTAssertTrue(hit === host, "\(name): the window's scrim takes the click, not the page under it (\(type(of: hit)))")
            try click(point, in: window)
            try await settle(host)
            XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window), "\(name): «…» stays shut under the window")
            XCTAssertEqual(model.selectedNote?.id, note.id, "\(name): the meeting stays open")
            XCTAssertEqual(closed, 1, "\(name): a click on the top bar closes the window as the scrim does")
            XCTAssertNil(model.trimEditor)
        }

        // With the window gone the same point is Back again.
        try await settle(host)
        try click(back, in: window)
        try await settle(host)
        XCTAssertNil(model.selectedNote, "A click at this point goes Back to Home with no window over the page")
    }

    /// Every scrim is the one `MeetScrim`: a tap scrim again would let the top bar answer under its window.
    func testEveryScrimIsTheSharedButton() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var inline: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let name = file.lastPathComponent
            guard name != "MeetColor.swift", name != "Interaction.swift" else { continue }
            if try String(contentsOf: file, encoding: .utf8).contains("overlayScrim") { inline.append(name) }
        }
        XCTAssertEqual(inline, [], "Scrims drawn outside MeetScrim")
    }

    private func trimEditor() -> TrimEditorModel {
        TrimEditorModel(recordingID: UUID(), title: "Synthetic",
                        source: RecordingEditSource(durationUS: 60_000_000, firstWordUS: 1_000_000, lastWordUS: 50_000_000,
                                                    voiceReference: false, ready: true, audioOnDisk: true),
                        lines: [.init(id: "l1", startUS: 2_000_000, endUS: 4_000_000, speaker: "Avery", text: "Synthetic line.")],
                        entry: .menu, player: RecordingPlayback(), loadSilences: { [] },
                        load: { (RecordingWave(durationUS: 60_000_000, peaks: [0.5]), []) }, listen: { _, _ in }, commit: { _, _ in })
    }
    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }
    private func settle(_ host: NSView) async throws {
        for _ in 0..<30 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
