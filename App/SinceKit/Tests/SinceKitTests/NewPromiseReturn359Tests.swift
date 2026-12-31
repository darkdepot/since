import AppKit
import SwiftUI
import XCTest
@testable import SinceKit

/// Return in the New promise description starts a new line; the window grows with it.
@MainActor final class NewPromiseReturn359Tests: XCTestCase {
    func testReturnInDescriptionAddsLineAndKeysStillWork() async throws {
        let model = try await UITestHelpers.signedInModel(), promises = PromisesPreview.model(), spaces = SpacesPreview.model()
        var frames: [String: CGRect] = [:]
        let (window, host) = UITestHelpers.makeWindow(
            rootView: AppView(model: model, people: promises.people, promises: promises, spaces: spaces)
                .environment(\.dsNativeControls, true).environment(\.dsMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(DSShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let resolved = anchors.mapValues { proxy[$0] }
                        Color.clear.onAppear { frames = resolved }.onChange(of: resolved) { _, next in frames = next }
                    }
                }.frame(width: 1120, height: 760),
            width: 1120, height: 760
        )
        defer { UITestHelpers.tearDownWindow(window) }
        window.makeKeyAndOrderFront(nil); await UITestHelpers.settle(host)

        func key(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            if mods.contains(.command), window.performKeyEquivalent(with: event) { UITestHelpers.drain(0.03); return }
            if DSOpenDialogs.handleKeyDown(event) != nil { window.sendEvent(event) }
            UITestHelpers.drain(0.04)
        }
        func type(_ text: String) throws { for character in text { try key(0, String(character)) } }
        func focusedField() -> NSTextField? { (window.firstResponder as? NSTextView)?.delegate as? NSTextField }
        func cardHeight() async throws -> CGFloat {
            host.layoutSubtreeIfNeeded(); await UITestHelpers.settle(host)
            return try XCTUnwrap(frames["promise-sheet-card"]).height
        }

        promises.startNew(); host.layoutSubtreeIfNeeded(); await UITestHelpers.settle(host)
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
        editor.setSelectedRange(NSRange(location: 3, length: 0)); UITestHelpers.drain(0.04)
        try key(36, "\r"); try type("and")
        XCTAssertEqual(promises.draft?.description, "one\nand\ntwo\nthree")
        editor.setSelectedRange(NSRange(location: 4, length: 3)); UITestHelpers.drain(0.04)
        try key(36, "\r")
        XCTAssertEqual(promises.draft?.description, "one\n\n\ntwo\nthree")
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try key(36, "\r")
        XCTAssertEqual(editor.string.filter { $0 == "\n" }.count, 4, "Return during IME composition is not a new line")
        editor.unmarkText(); editor.string = "one\ntwo\nthree"; promises.draft?.description = "one\ntwo\nthree"
        window.makeFirstResponder(description); UITestHelpers.drain(0.04)

        // Shift-Tab returns to the title, Tab comes back to the description.
        try key(48, "\t", mods: .shift); XCTAssertTrue(focusedField() === title, "Shift-Tab goes to the title")
        try key(48, "\t"); XCTAssertTrue(focusedField() === description, "Tab goes to the description")

        // ⌘Return from the description creates the promise with its lines.
        promises.draft?.personName = "Alex Doe"; host.layoutSubtreeIfNeeded(); await UITestHelpers.settle(host)
        try key(36, "\r", mods: .command)
        XCTAssertNil(promises.draft)
        let created = try XCTUnwrap(promises.store.allPromises().first { $0.title == "Send notes" })
        XCTAssertEqual(created.description, "one\ntwo\nthree")
    }
}
