import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Return in the New promise description starts a new line; the window grows with it.
@MainActor final class NewPromiseReturn359Tests: XCTestCase {
    func testReturnInDescriptionAddsLineAndKeysStillWork() async throws {
        let model = try await MeetUITestHelpers.signedInModel(), promises = PromisesPreview.model(), spaces = SpacesPreview.model()
        var frames: [String: CGRect] = [:]
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: MeetView(model: model, people: promises.people, promises: promises, spaces: spaces)
                .environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let resolved = anchors.mapValues { proxy[$0] }
                        Color.clear.onAppear { frames = resolved }.onChange(of: resolved) { _, next in frames = next }
                    }
                }.frame(width: 1120, height: 760),
            width: 1120, height: 760
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }
        window.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(host)

        func key(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            if mods.contains(.command), window.performKeyEquivalent(with: event) { MeetUITestHelpers.drain(0.03); return }
            if MeetOpenDialogs.handleKeyDown(event) != nil { window.sendEvent(event) }
            MeetUITestHelpers.drain(0.04)
        }
        func type(_ text: String) throws { for character in text { try key(0, String(character)) } }
        func focusedField() -> NSTextField? { (window.firstResponder as? NSTextView)?.delegate as? NSTextField }
        func cardHeight() async throws -> CGFloat {
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            return try XCTUnwrap(frames["promise-sheet-card"]).height
        }

        promises.startNew(); host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        let title = try XCTUnwrap(focusedField(), "the title has the cursor on open")
        try type("Send notes")
        try key(36, "\r")
        let description = try XCTUnwrap(focusedField(), "Return in the title moves to the description")
        XCTAssertFalse(description === title)
        XCTAssertEqual(promises.draft?.title, "Send notes")

        try type("one"); let oneLine = try await cardHeight()
        try key(36, "\r"); try type("two")
        XCTAssertEqual(promises.draft?.description, "one\ntwo", "Return adds a line and keeps the text")
        XCTAssertTrue(focusedField() === description, "Return keeps the cursor in the description")
        try key(36, "\r"); try type("three")
        XCTAssertEqual(promises.draft?.description, "one\ntwo\nthree")
        let threeLines = try await cardHeight()
        XCTAssertGreaterThan(threeLines, oneLine, "the window grows with the description")

        // Return at the caret and over a selection; during IME composition Return belongs to the input method.
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 3, length: 0)); MeetUITestHelpers.drain(0.04)
        try key(36, "\r"); try type("and")
        XCTAssertEqual(promises.draft?.description, "one\nand\ntwo\nthree")
        editor.setSelectedRange(NSRange(location: 4, length: 3)); MeetUITestHelpers.drain(0.04)
        try key(36, "\r")
        XCTAssertEqual(promises.draft?.description, "one\n\n\ntwo\nthree")
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(36, "\r")
        XCTAssertEqual(editor.string.filter { $0 == "\n" }.count, 4, "Return during IME composition is not a new line")
        editor.unmarkText(); editor.string = "one\ntwo\nthree"; promises.draft?.description = "one\ntwo\nthree"
        window.makeFirstResponder(description); MeetUITestHelpers.drain(0.04)

        // Shift-Tab returns to the title, Tab comes back to the description.
        try key(48, "\t", mods: .shift); XCTAssertTrue(focusedField() === title, "Shift-Tab goes to the title")
        try key(48, "\t"); XCTAssertTrue(focusedField() === description, "Tab goes to the description")

        // ⌘Return from the description creates the promise with its lines.
        promises.draft?.personName = "Alex Doe"; host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        try key(36, "\r", mods: .command)
        XCTAssertNil(promises.draft)
        let created = try XCTUnwrap(promises.store.allPromises().first { $0.title == "Send notes" })
        XCTAssertEqual(created.description, "one\ntwo\nthree")
    }
}
