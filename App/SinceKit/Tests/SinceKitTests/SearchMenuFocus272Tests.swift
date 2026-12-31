import XCTest
import AppKit
import SwiftUI
import Combine
@testable import MeetKit

@MainActor final class SearchMenuFocus272Tests: XCTestCase {
    func testMenuCommandFocusesFirstInputOnMeetingsReopenAndFromNotes() async throws {
        for fromNotes in [false, true] {
            let db = try MeetDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: syntheticRecord("menu-focus-272", "2026-11-17T08:00:00"), transcript: "Synthetic transcript"))
            let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
            if fromNotes { model.selectedID = note.id; model.selectedTab = .notes }
            let host = NSHostingView(rootView: MeetView(model: model).frame(width: 960, height: 640))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            try await settle(host)
            let notesEditor = fromNotes ? descendants(host, NSTextView.self).first(where: { !$0.isFieldEditor }) : nil
            if fromNotes {
                let editor = try XCTUnwrap(notesEditor)
                editor.insertText("Keep Notes", replacementRange: NSRange(location: 0, length: 0))
                XCTAssertTrue(window.makeFirstResponder(editor))
            }
            let target = SearchMenuTarget(model: model)
            let menu = NSMenu(title: "Edit")
            let item = NSMenuItem(title: "Search", action: #selector(SearchMenuTarget.search(_:)), keyEquivalent: "k")
            item.keyEquivalentModifierMask = .command; item.target = target
            menu.addItem(item)
            var presentedDuringMenuAction = false
            // Called at the moment of each change, with the value being replaced.
            let subscription = ObservedValues({ model.searchPresented }, willChange: { wasPresented in
                if !wasPresented && target.dispatching { presentedDuringMenuAction = true }
            })
            defer { withExtendedLifetime(subscription) {} }

            for priorQuery in ["", "previous query"] {
                // Reopen the real overlay, including the query retained by closeSearch.
                model.searchQuery = priorQuery
                if let notesEditor { XCTAssertTrue(window.makeFirstResponder(notesEditor)) }
                menu.performActionForItem(at: 0)
                XCTAssertFalse(presentedDuringMenuAction, "Mounting FocusField before menu tracking unwinds lets AppKit restore the old responder over it")
                try await settle(host)
                XCTAssertTrue(model.searchPresented)
                let field = try XCTUnwrap(descendants(host, MeetSearchField.FocusField.self).first)
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                XCTAssertTrue(window.firstResponder === editor, "The command path must focus the native Search field")
                XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: (priorQuery as NSString).length))
                // No run-loop yield after finding the mounted field and before its first input.
                (window.firstResponder as? NSTextView)?.insertText("Z", replacementRange: editor.selectedRange())
                XCTAssertEqual(model.searchQuery, "Z", "The first typed character must replace the selected previous query")
                XCTAssertEqual(notesEditor?.string, fromNotes ? "Keep Notes" : nil)
                menu.performActionForItem(at: 0)
                try await settle(host)
                XCTAssertFalse(model.searchPresented)
            }
        }
    }

    func testMenuSearchQueuedBeforeSettingsDoesNotOpenInsideSettings() async throws {
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        model.toggleSearch()
        XCTAssertTrue(model.openSettings())
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertFalse(model.searchPresented)
        model.closeSettings()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertFalse(model.searchPresented)
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<20 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
    }
    private func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, type) }
    }
}

/// NSMenu dispatches the same production entry point as MeetWindowCommands.
@MainActor private final class SearchMenuTarget: NSObject {
    let model: MeetModel
    var dispatching = false
    init(model: MeetModel) { self.model = model }
    @objc func search(_ sender: Any?) {
        dispatching = true
        defer { dispatching = false }
        model.toggleSearch()
    }
}
