import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

@MainActor @Observable private final class ModalFadeHarness {
    var item: String?
    var deletes = 0
    var pageClicks = 0
}

/// Windows over a scrim fade in (MeetMotion.base) and leave faster (MeetMotion.fast)
/// through one shared rule; a leaving window gives keys, clicks and focus back at once.
@MainActor final class ModalFade342Tests: XCTestCase {
    private struct Page<Overlay: View>: View {
        @ViewBuilder var overlay: Overlay
        var body: some View {
            Color.white.frame(width: 760, height: 520).overlay { overlay }
        }
    }

    private func window<V: View>(_ view: V) -> (NSWindow, NSHostingView<V>) {
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: view)
        window.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain(0.05)
        return (window, host)
    }

    /// Red channel of the page corner, away from the card: 255 with no scrim, lower under the
    /// light scrim (#00000033); anything between is a frame of the fade.
    /// `alpha`: the quit panel has no page under its scrim, so the scrim shows as alpha.
    private func corner(_ host: NSView, alpha: Bool = false) throws -> CGFloat {
        let rect = NSRect(x: 8, y: 8, width: 2, height: 2)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: bitmap)
        let color = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        return (alpha ? color.alphaComponent : color.redComponent) * 255
    }

    /// Samples the corner every few milliseconds for `duration`.
    private func frames(_ host: NSView, for duration: TimeInterval, alpha: Bool = false) throws -> [CGFloat] {
        let end = Date().addingTimeInterval(duration)
        var values: [CGFloat] = []
        while Date() < end {
            MeetUITestHelpers.drain(0.008)
            values.append(try corner(host, alpha: alpha))
        }
        return values
    }

    /// The corner under a scrim that has stood for long.
    private func fullScrim() throws -> CGFloat {
        let spaces = SpacesPreview.model()
        spaces.pendingDeletion = SpacesPreview.platform
        let (window, host) = window(Page { SpacesOverlays(spaces: spaces) })
        defer { MeetUITestHelpers.tearDownWindow(window) }
        MeetUITestHelpers.drain(0.3)
        return try corner(host)
    }

    func testDeleteDialogFadesInWithinATenthAndStandsFullyAtThreeTenths() throws {
        let full = try fullScrim()
        XCTAssertLessThan(full, 235, "The scrim darkens the corner")
        let spaces = SpacesPreview.model()
        let (window, host) = window(Page { SpacesOverlays(spaces: spaces) })
        defer { MeetUITestHelpers.tearDownWindow(window) }
        XCTAssertEqual(try corner(host), 255, accuracy: 2)

        spaces.pendingDeletion = SpacesPreview.platform
        let early = try frames(host, for: 0.1)
        XCTAssertTrue(early.contains { $0 > full + 4 && $0 < 251 }, "No frame of the fade in the first 0.1 s (full \(full)): \(early)")
        MeetUITestHelpers.drain(0.2)
        XCTAssertEqual(try corner(host), full, accuracy: 2, "The scrim stands fully at 0.3 s")
        XCTAssertTrue(MeetOpenDialogs.isPresented(in: window))
    }

    // MARK: - Leaving window

    /// A page button under one delete dialog shown through the shared rule.
    private struct DeletePage: View {
        @Bindable var state: ModalFadeHarness
        var body: some View {
            Button { state.pageClicks += 1 } label: { Color.white.frame(width: 760, height: 520) }.buttonStyle(.plain)
                .overlay {
                    MeetModal(state.item) { name in
                        MeetSpaceDeleteOverlay(name: name, cancel: { state.item = nil }) {
                            state.deletes += 1
                            state.item = nil
                        }
                    }
                }
        }
    }

    private func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                              pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }

    func testClosedDialogLeavesOpenDialogsAtOnceAndPageGetsEscapeAndClicks() throws {
        let state = ModalFadeHarness()
        state.item = "Operations"
        let (window, host) = window(DeletePage(state: state))
        defer { MeetUITestHelpers.tearDownWindow(window) }
        MeetUITestHelpers.drain(0.3)
        XCTAssertTrue(MeetOpenDialogs.isPresented(in: window))
        let full = try corner(host)

        state.item = nil
        MeetUITestHelpers.drain(0.02)
        XCTAssertLessThan(try corner(host), 253, "The dialog is still fading out")
        XCTAssertGreaterThan(try corner(host), full + 2, "The dialog is fading out, not standing")
        XCTAssertFalse(MeetOpenDialogs.isPresented(in: window), "A leaving dialog is not an open dialog")
        XCTAssertEqual(MeetOpenDialogs.topLayer(in: window), .page)
        XCTAssertNotNil(MeetOpenDialogs.handleKeyDown(try key(53, "\u{1b}", in: window)), "Esc goes on to the page")
        try click(NSPoint(x: 380, y: 260), in: window)
        XCTAssertEqual(state.pageClicks, 1, "A click on the leaving card reaches the page")
        XCTAssertEqual(state.deletes, 0)
    }

    func testDeleteRepeatedWhileTheDialogLeavesRunsOnce() throws {
        let state = ModalFadeHarness()
        state.item = "Operations"
        let (window, _) = window(DeletePage(state: state))
        defer { MeetUITestHelpers.tearDownWindow(window) }
        MeetUITestHelpers.drain(0.3)

        NSApp.sendEvent(try key(51, "\u{8}", .command, in: window))
        MeetUITestHelpers.drain(0.02)
        XCTAssertEqual(state.deletes, 1)
        NSApp.sendEvent(try key(51, "\u{8}", .command, in: window))
        _ = window.performKeyEquivalent(with: try key(51, "\u{8}", .command, in: window))
        try click(NSPoint(x: 380, y: 260), in: window)
        MeetUITestHelpers.drain(0.2)
        XCTAssertEqual(state.deletes, 1, "A second ⌘⌫ or click while the dialog leaves deletes nothing")
    }

    func testReopenedMidLeaveStandsFullyAndTakesKeys() throws {
        let state = ModalFadeHarness()
        state.item = "Operations"
        let (window, host) = window(DeletePage(state: state))
        defer { MeetUITestHelpers.tearDownWindow(window) }
        MeetUITestHelpers.drain(0.3)
        let full = try corner(host)

        state.item = nil
        MeetUITestHelpers.drain(0.03)
        state.item = "Platform"
        MeetUITestHelpers.drain(0.3)
        XCTAssertEqual(try corner(host), full, accuracy: 2)
        XCTAssertTrue(MeetOpenDialogs.isPresented(in: window))
        XCTAssertTrue(try MeetUITestHelpers.renderedText(DeletePage(state: state)).contains("Platform"))
        NSApp.sendEvent(try key(53, "\u{1b}", in: window))
        MeetUITestHelpers.drain(0.02)
        XCTAssertNil(state.item, "Esc closes the reopened dialog")
        XCTAssertEqual(state.deletes, 0)
    }

    // MARK: - Leaving forms keep their text

    private func field(_ text: String, in window: NSWindow) -> NSTextField? {
        var found: NSTextField?
        func walk(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable, field.stringValue == text { found = field }
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
        return found
    }

    func testNewSpaceKeepsItsTextWhileLeaving() throws {
        let spaces = SpacesPreview.model()
        let (window, host) = window(Page { SpacesOverlays(spaces: spaces) })
        defer { MeetUITestHelpers.tearDownWindow(window) }
        spaces.startNewSpace(); spaces.editDraft { $0.name = "Harbor" }
        MeetUITestHelpers.drain(0.3)
        XCTAssertNotNil(field("Harbor", in: window))

        spaces.cancelNewSpace()
        MeetUITestHelpers.drain(0.02)
        XCTAssertLessThan(try corner(host), 253, "The sheet is still fading out")
        XCTAssertNotNil(field("Harbor", in: window), "The leaving sheet keeps its text")
        MeetUITestHelpers.drain(0.3)
        XCTAssertNil(field("Harbor", in: window))
        XCTAssertEqual(try corner(host), 255, accuracy: 2)
    }

    func testNewPromiseInMeetViewKeepsItsTextWhileLeavingAndGivesUpTheKeys() async throws {
        let model = try await MeetUITestHelpers.signedInModel()
        let promises = PromisesPreview.model()
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model, people: promises.people, promises: promises)
            .frame(width: 1120, height: 760), width: 1120, height: 760)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        promises.showList(); promises.startNew(); promises.editDraft { $0.title = "Send the deck" }
        await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.3)
        let title = try XCTUnwrap(field("Send the deck", in: window))
        window.makeFirstResponder(title); MeetUITestHelpers.drain(0.02)

        promises.cancelNew()
        MeetUITestHelpers.drain(0.02)
        XCTAssertNotNil(field("Send the deck", in: window), "The leaving sheet keeps its text")
        XCTAssertFalse((window.firstResponder as? NSView)?.isDescendant(of: title) ?? false, "The leaving field gives up the keys")
        MeetUITestHelpers.drain(0.3)
        XCTAssertNil(field("Send the deck", in: window))
    }

    /// New space opened while New promise still fades out takes the caret in its own first field;
    /// the leaving sheet's title sat higher on screen and won, then took the caret away with it.
    func testNewWindowOpenedWhileAnotherLeavesFocusesItsOwnFirstField() async throws {
        let model = try await MeetUITestHelpers.signedInModel()
        let promises = PromisesPreview.model(), spaces = SpacesPreview.model()
        spaces.showInbox(); spaces.inboxSelection = SpacesPreview.domainPromise
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model, people: promises.people, promises: promises, spaces: spaces)
            .frame(width: 1120, height: 760), width: 1120, height: 760)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        window.makeKeyAndOrderFront(nil)
        promises.startNew(); promises.editDraft { $0.title = "Send contract" }
        await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.3)
        let leavingTitle = try XCTUnwrap(field("Send contract", in: window))

        // One update: New promise starts leaving (MeetMotion.fast) as New space arrives and picks its field.
        // Awaits, not a nested run loop: the sheet picks its field in a main-queue block.
        func wait(_ ms: Int) async throws {
            for _ in 0..<(ms / 10) { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        }
        promises.cancelNew(); spaces.startNewSpace()
        try await wait(30)
        // Normally New promise is still fading out here (0.12 s); on a loaded machine it may be gone already,
        // and the caret must land in New space either way.
        let leaving = field("Send contract", in: window) != nil
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "New space's first field has the caret (leaving: \(leaving))")
        XCTAssertFalse(editor.isDescendant(of: leavingTitle), "The leaving sheet's field takes no caret")
        try await wait(300)
        XCTAssertNil(field("Send contract", in: window))
        let kept = try XCTUnwrap(window.firstResponder as? NSTextView, "The caret stays after New promise is gone")
        kept.insertText("a", replacementRange: kept.selectedRange())
        XCTAssertEqual(spaces.draft?.name, "a", "Typing goes to New space")
        XCTAssertNil(promises.draft)
    }

    /// Create's enabled state and help as the sheet hands them to MeetCreateModal.
    private func create<V: View>(in view: V) throws -> (enabled: Bool, help: String) {
        func modal(_ value: Any) -> Mirror? {
            if String(describing: type(of: value)).hasPrefix("MeetCreateModal<") { return Mirror(reflecting: value) }
            return Mirror(reflecting: value).children.lazy.compactMap { modal($0.value) }.first
        }
        let found = try XCTUnwrap(modal(view.body), "No MeetCreateModal in \(V.self)")
        func field<T>(_ label: String) throws -> T { try XCTUnwrap(found.children.first { $0.label == label }?.value as? T) }
        return (try field("canSubmit"), try field("submitHelp"))
    }

    /// Live check on the first head: with a title and no person, Esc turned the pale Create bright for the whole leave.
    func testLeavingNewPromiseKeepsCreateDisabledAndItsHelp() throws {
        let promises = PromisesPreview.model()
        promises.startNew(); promises.editDraft { $0.title = "Send the deck" }
        let kept = try XCTUnwrap(promises.draft)
        let open = try create(in: NewPromiseSheet(promises: promises, last: kept))
        XCTAssertFalse(open.enabled)
        XCTAssertEqual(open.help, "Choose who the promise is with")

        promises.cancelNew()
        let leaving = try create(in: NewPromiseSheet(promises: promises, last: kept))
        XCTAssertFalse(leaving.enabled, "The leaving sheet keeps Create disabled")
        XCTAssertEqual(leaving.help, open.help)
    }

    func testLeavingNewSpaceKeepsCreateEnabledAndItsHelp() throws {
        let spaces = SpacesPreview.model()
        spaces.startNewSpace(); spaces.editDraft { $0.name = "Harbor" }
        let kept = try XCTUnwrap(spaces.draft)
        let open = try create(in: MeetNewSpaceSheet(spaces: spaces, last: kept))
        XCTAssertTrue(open.enabled)
        XCTAssertEqual(open.help, "")

        spaces.cancelNewSpace()
        let leaving = try create(in: MeetNewSpaceSheet(spaces: spaces, last: kept))
        XCTAssertTrue(leaving.enabled, "The leaving sheet keeps Create enabled")
        XCTAssertEqual(leaving.help, open.help)
    }

    // MARK: - No fade where nothing comes or goes

    func testAnotherPromiseInTheOpenWindowKeepsTheScrim() async throws {
        let model = try await MeetUITestHelpers.signedInModel()
        let promises = PromisesPreview.model()
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model, people: promises.people, promises: promises)
            .frame(width: 1120, height: 760), width: 1120, height: 760)
        window.appearance = NSAppearance(named: .aqua)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.1)
        let page = try corner(host)

        let ids = promises.groups.flatMap(\.promises).map(\.id)
        XCTAssertGreaterThan(ids.count, 1)
        promises.present(ids[0])
        MeetUITestHelpers.drain(0.3)
        let full = try corner(host)
        XCTAssertLessThan(full, page - 10, "The promise window's scrim is up")
        promises.present(ids[1])
        for value in try frames(host, for: 0.15) {
            XCTAssertEqual(value, full, accuracy: 1, "Moving to another promise does not fade the scrim")
        }
    }

    func testAlreadyOpenWindowStandsOnTheFirstShow() throws {
        let spaces = SpacesPreview.model()
        let full = try fullScrim()
        spaces.pendingDeletion = SpacesPreview.platform
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: Page { SpacesOverlays(spaces: spaces) })
        window.appearance = NSAppearance(named: .aqua)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        XCTAssertEqual(try corner(host), full, accuracy: 2, "A window open when Meet appears does not fade in")
    }

    // MARK: - Quit question

    func testQuitQuestionFadesInAndHidesAtOnceAfterAnAnswer() throws {
        let main = NSWindow(contentRect: NSRect(x: -7800, y: -7700, width: 760, height: 520), styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        main.orderFront(nil)
        defer { main.orderOut(nil) }
        let controller = RecordingQuitPanelController(mainWindow: { main }, activateApp: {})
        controller.present(onCancel: { controller.dismiss() }, onConfirm: {})
        let panel = try XCTUnwrap(controller.panel)
        let content = try XCTUnwrap(panel.contentView)
        let early = try frames(content, for: 0.1, alpha: true)
        MeetUITestHelpers.drain(0.25)
        let full = try corner(content, alpha: true)
        XCTAssertGreaterThan(full, 30, "The scrim stands at 0.35 s")
        XCTAssertTrue(early.contains { $0 > 3 && $0 < full - 3 }, "The quit question fades in: \(early) → \(full)")

        panel.cancelOperation(nil)
        XCTAssertFalse(panel.isVisible, "An answer hides the quit question at once")
        XCTAssertFalse(MeetOpenDialogs.isPresented(in: main))
    }

    // MARK: - One rule

    func testEveryWindowOverAScrimGoesThroughTheSharedRule() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MeetKit")
        func source(_ path: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8) }
        let view = try source("MeetView.swift")
        for window in ["PromiseModalScreen(", "NewPromiseSheet(", "RecordingDeletionDialog(", "MeetDocumentDeleteOverlay(",
                       "RestoreTrimmedSheet(", "TrimEditorSheet(", "RecordingErrorDialog(", "MeetLabelDeleteOverlay(", "MeetPromiseStatusDeleteOverlay("] {
            let before = try XCTUnwrap(view.components(separatedBy: window).first?.suffix(220), window)
            XCTAssertTrue(before.contains("MeetModal("), "\(window) in MeetView shows through MeetModal")
        }
        let spaces = try source("Screens/SpacesScreens.swift")
        XCTAssertTrue(spaces.contains("MeetModal(spaces.draft) { MeetNewSpaceSheet("))
        XCTAssertTrue(spaces.contains("MeetModal(spaces.space(spaces.pendingDeletion))"))
        XCTAssertTrue(try source("Screens/CompaniesScreens.swift").contains("MeetModal(confirmDelete ? company : nil)"))
        XCTAssertEqual(try source("RecordingQuit.swift").components(separatedBy: "MeetModal((), fadesInOnFirstShow: true)").count - 1, 2)
        // The motion lives once, in Interaction.swift, on MeetMotion's durations and curve.
        let interaction = try source("DesignSystem/Interaction.swift")
        XCTAssertTrue(interaction.contains(".animation(visible ? MeetMotion.arrive : .easeOut(duration: MeetMotion.fast)) { $0.opacity(visible ? 1 : 0) }"))
        XCTAssertEqual(MeetMotion.base, 0.2); XCTAssertEqual(MeetMotion.fast, 0.12)
        // Opacity is not motion: Reduce Motion keeps the fade, as it does for menus.
        let modal = try XCTUnwrap(interaction.components(separatedBy: "struct MeetModal<").last?.components(separatedBy: "extension View {").first)
        XCTAssertFalse(modal.contains("reduceMotion"))
        XCTAssertFalse(modal.contains(".offset(") || modal.contains(".scaleEffect(") || modal.contains(".blur("))
    }
}
