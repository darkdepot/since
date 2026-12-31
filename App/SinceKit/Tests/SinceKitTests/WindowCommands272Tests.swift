import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import MeetKit

@MainActor final class WindowCommands272Tests: XCTestCase {
    func testSettingsAndSearchUseOneModelAndSettingsBlocksEverySearchEntry() async throws {
        let (_, model, _) = try fixture()
        model.toggleSearch()
        await drain()
        XCTAssertTrue(model.searchPresented)
        model.toggleSearch()
        await drain()
        XCTAssertFalse(model.searchPresented)
        model.openSearch()
        XCTAssertTrue(model.openSettings())
        XCTAssertTrue(model.settingsPresented)
        XCTAssertFalse(model.searchPresented)
        XCTAssertFalse(model.canSearch)
        model.openSearch(); model.toggleSearch()
        await drain()
        XCTAssertFalse(model.searchPresented)
        model.setSettingsPresented(false)
        XCTAssertFalse(model.settingsPresented)
        XCTAssertTrue(model.canSearch)
        model.toggleSearch()
        await drain()
        XCTAssertTrue(model.searchPresented)
        model.closeSearch() // Escape and scrim call this same consumer.
        XCTAssertFalse(model.searchPresented)
    }

    func testSettingsFlushesNativeNotesWithoutReplacingDocumentSelectionOrUndo() throws {
        let (db, model, id) = try fixture()
        let notes = try XCTUnwrap(model.notesModel)
        model.selectedID = id; model.selectedTab = .notes
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        let nativeWindow = window()
        nativeWindow.contentView = editor
        defer { nativeWindow.close() }
        editor.allowsUndo = true
        try notes.mountTestEditor(editor, to: id)
        editor.insertText("last edit before Settings", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 5, length: 4))
        let page = notes.page
        XCTAssertTrue(notes.isDirty)
        XCTAssertTrue(model.openSettings())
        XCTAssertEqual(try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id=?", arguments: [id.uuidString]) }, editor.string)
        XCTAssertFalse(notes.isDirty)
        model.closeSettings()
        XCTAssertEqual(notes.page?.document, page?.document)
        XCTAssertEqual(notes.page?.owner, page?.owner)
        XCTAssertEqual(model.selectedID, id)
        XCTAssertEqual(model.selectedTab, .notes)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 4))
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        editor.insertText("!", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        try notes.flush()
        XCTAssertTrue(notes.buffer.hasSuffix("!"), "The original mounted editor still owns its observation")
    }

    func testFailedNotesFlushKeepsSettingsClosedAndPreservesDraft() throws {
        let (db, model, id) = try fixture()
        let notes = try XCTUnwrap(model.notesModel)
        model.selectedID = id; model.selectedTab = .notes
        let editor = NSTextView()
        try notes.mountTestEditor(editor, to: id)
        editor.insertText("unsaved", replacementRange: NSRange(location: 0, length: 0))
        try db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_body BEFORE INSERT ON noteBodies BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END") }
        XCTAssertFalse(model.openSettings())
        XCTAssertFalse(model.settingsPresented)
        XCTAssertEqual(editor.string, "unsaved")
        XCTAssertTrue(notes.isDirty)
        XCTAssertNotNil(notes.error)
        try db.writer.write { try $0.execute(sql: "DROP TRIGGER reject_body") }
        try notes.flush()
    }

    func testWindowFullScreenObserverTracksBothEdgesAndDetachesOldWindow() async throws {
        let first = window(), second = window()
        defer { first.close(); second.close() }
        var values: [Bool] = []
        let view = MeetWindowStateReader.WindowStateView { values.append($0) }
        first.contentView?.addSubview(view)
        await drain()
        XCTAssertEqual(values, [false])
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: first)
        await drain()
        XCTAssertEqual(values.last, true)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: first)
        await drain()
        XCTAssertEqual(values.last, false)
        second.contentView?.addSubview(view)
        await drain()
        let count = values.count
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: first)
        await drain()
        XCTAssertEqual(values.count, count)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: second)
        await drain()
        XCTAssertEqual(values.last, true)
        view.stop()
    }

    func testSettingsRoundTripKeepsTheMountedNativeNotesEditor() async throws {
        let (_, model, id) = try fixture()
        model.selectedID = id; model.selectedTab = .notes
        let navigation = SidebarCoordinator(route: .note(id.uuidString)) { false }
        let host = NSHostingView(rootView: MeetView(model: model, navigation: navigation)
            .environment(\.meetNativeControls, false).frame(width: 960, height: 640))
        let nativeWindow = window()
        nativeWindow.contentView = host
        defer { nativeWindow.close() }
        func settle() async throws {
            for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        }
        func findEditor(_ view: NSView) -> NSTextView? {
            if let editor = view as? NSTextView, !editor.isFieldEditor { return editor }
            return view.subviews.compactMap { findEditor($0) }.first
        }
        try await settle()
        let editor = try XCTUnwrap(findEditor(host))
        editor.insertText("survives Settings", replacementRange: editor.selectedRange())
        editor.setSelectedRange(NSRange(location: 3, length: 4))
        let document = model.notesModel?.page?.document
        XCTAssertTrue(model.openSettings())
        try await settle()
        XCTAssertEqual(navigation.route, .settings)
        XCTAssertEqual(model.notesModel?.page?.document, document)
        XCTAssertTrue(findEditor(host) === editor)
        model.closeSettings()
        try await settle()
        XCTAssertEqual(navigation.route, .note(id.uuidString))
        XCTAssertTrue(findEditor(host) === editor)
        XCTAssertEqual(editor.string, "survives Settings")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 4))
    }

    func testMeetingPageCommandsAndLinksShortcutsBlockedUnderOverlays() async throws {
        let (_, model, id) = try fixture()
        model.selectedID = id
        let promises = PromisesPreview.model(), spaces = SpacesPreview.model()
        enum Overlay: String, CaseIterable { case settings, dialog, promiseModal, newPromise, newSpace }
        let (win, host) = MeetUITestHelpers.makeWindow(
            rootView: MeetView(model: model, people: promises.people, promises: promises, spaces: spaces).frame(width: 960, height: 640),
            width: 960, height: 640
        )
        defer { MeetUITestHelpers.tearDownWindow(win) }
        await MeetUITestHelpers.settle(host)

        func sendCmd(_ code: UInt16, _ char: String, mods: NSEvent.ModifierFlags = .command) throws {
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil,
                characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code))
            if MeetOpenDialogs.handleKeyDown(ev) != nil { _ = win.performKeyEquivalent(with: ev) }
            MeetUITestHelpers.drain(0.03)
        }

        for overlay in Overlay.allCases {
            switch overlay {
            case .settings: XCTAssertTrue(model.openSettings())
            case .dialog: model.pendingRecordingDeletion = .reset
            case .promiseModal: promises.present(try XCTUnwrap(promises.store.allPromises().first?.id))
            case .newPromise: promises.startNew()
            case .newSpace: spaces.startNewSpace()
            }
            host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
            XCTAssertFalse(model.meetingPageCommandsEnabled, "⌘R/⇧⌘C under \(overlay.rawValue)")
            XCTAssertFalse(model.canSearch, "⌘K under \(overlay.rawValue)")
            model.toggleSearch(); await drain()
            XCTAssertFalse(model.searchPresented, "Search under \(overlay.rawValue)")
            try sendCmd(2, "d"); try sendCmd(37, "l")
            XCTAssertNil(model.documentPage, "⌘D under \(overlay.rawValue)")
            XCTAssertTrue(MeetOpenPopovers.open.isEmpty, "⌘L under \(overlay.rawValue)")
            switch overlay {
            case .settings: model.closeSettings()
            case .dialog: model.pendingRecordingDeletion = nil
            case .promiseModal: promises.dismissModal()
            case .newPromise: promises.cancelNew()
            case .newSpace: spaces.cancelNewSpace()
            }
            host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
        }

        XCTAssertTrue(model.meetingPageCommandsEnabled); XCTAssertTrue(model.canSearch)
        model.toggleSearch(); await drain(); XCTAssertTrue(model.searchPresented)
        model.toggleSearch(); await drain(); XCTAssertFalse(model.searchPresented)
        try sendCmd(37, "l"); XCTAssertFalse(MeetOpenPopovers.open.isEmpty)
        MeetOpenPopovers.open.forEach { $0.dismiss() }
        host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
        try sendCmd(2, "d"); XCTAssertNotNil(model.documentPage)
    }

    func testShiftCommandNUnderOpenNewPromisePreservesDraft() throws {
        let promises = PromisesPreview.model()
        promises.showList(); promises.startNew(); promises.draft?.title = "Keep this draft"
        struct Harness: View {
            @Bindable var promises: PromisesModel
            var body: some View {
                VStack(spacing: 0) { MeetPromisesToolbar { promises.startNew() }; Spacer() }
                    .overlay { if promises.draft != nil { NewPromiseSheet(promises: promises) } }.frame(width: 960, height: 640)
            }
        }
        let (win, host) = MeetUITestHelpers.makeWindow(rootView: Harness(promises: promises), width: 960, height: 640)
        defer { MeetUITestHelpers.tearDownWindow(win) }
        host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain()
        let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil,
            characters: "N", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        _ = win.performKeyEquivalent(with: ev); MeetUITestHelpers.drain(0.03)
        XCTAssertEqual(promises.draft?.title, "Keep this draft")
    }

    func testEscapeInSettingsClosesOneLayerAtATimeAndRestoresFocus() async throws {
        let (_, model, id) = try fixture()
        model.selectedID = id; model.selectedTab = .notes
        let spaces = SpacesPreview.model(), companies = CompaniesModel(store: CompaniesPreview.store(), people: PeoplePreview.model())
        let general = GeneralSettingsModel.preview(); general.summaryPrompt = "Keep this prompt"
        let (win, host) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model, companies: companies, spaces: spaces).frame(width: 1120, height: 760), width: 1120, height: 760)
        defer { MeetUITestHelpers.tearDownWindow(win) }
        win.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(host)

        func sendEsc(repeat isRepeat: Bool = false, in target: NSWindow? = nil) throws {
            let w = target ?? win
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: isRepeat, keyCode: 53)))
            MeetUITestHelpers.drain(0.05)
        }
        let notesEditor = try XCTUnwrap(NotesEditorTests().findEditor(host))
        win.makeFirstResponder(notesEditor); MeetUITestHelpers.drain(0.03)
        XCTAssertTrue(model.openSettings()); host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)

        for layer in ["popover", "dialog", "newSpace"] {
            let presenter = MeetPopoverPresenter(); var open = true
            switch layer {
            case "popover": presenter.update(anchor: host, isPresented: Binding(get: { open }, set: { open = $0; if !$0 { presenter.close() } }), content: AnyView(MeetGlassMenu(width: 180, items: [.init(id: "a", title: "Item", icon: .link) {}], dismiss: { open = false; presenter.close() })))
            case "dialog": model.pendingRecordingDeletion = .reset
            default: spaces.startNewSpaceInSettings()
            }
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            try sendEsc(in: layer == "popover" ? presenter.panel : nil); MeetUITestHelpers.drain(0.08)
            XCTAssertTrue(model.settingsPresented, layer)
            XCTAssertFalse(layer == "popover" ? MeetOpenPopovers.hasOpenPopover(in: win) : layer == "dialog" ? model.pendingRecordingDeletion != nil : spaces.draft != nil, layer)
            try sendEsc(repeat: true); XCTAssertTrue(model.settingsPresented, "repeat " + layer)
        }
        try sendEsc(); host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        XCTAssertFalse(model.settingsPresented)
        if NSApp.keyWindow === win { XCTAssertTrue(win.firstResponder === notesEditor) }

        for section in [MeetSettingsSection.labels, .summary] {
            let (_, sModel, _) = try fixture(); var frames: [String: CGRect] = [:]
            let root = MeetView(model: sModel, initialSettings: section, general: general, companies: companies, spaces: spaces).frame(width: 1120, height: 760)
                .environment(\.meetMeasureToolbarGlyphs, true).overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames = a.mapValues { p[$0] } }(); Color.clear } }
            let (sWin, sHost) = MeetUITestHelpers.makeWindow(rootView: root, width: 1120, height: 760)
            defer { MeetUITestHelpers.tearDownWindow(sWin) }
            sWin.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(sHost)
            let editor: NSTextView
            if section == .labels {
                let r = try XCTUnwrap(frames["labels-add"]), pt = NSPoint(x: r.midX, y: sHost.bounds.height - r.midY)
                for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { sWin.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: t, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sWin.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0))) }
                sHost.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(sHost)
                editor = try XCTUnwrap(sWin.firstResponder as? NSTextView)
            } else {
                let prompt = try XCTUnwrap(MeetUITestHelpers.findSubview(of: SummaryPromptField.TextView.self, in: sHost))
                sWin.makeFirstResponder(prompt); MeetUITestHelpers.drain(0.03); editor = prompt
            }
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            try sendEsc(in: sWin); XCTAssertTrue(sModel.settingsPresented && sWin.firstResponder === editor, "\(section) IME")
            editor.unmarkText(); if section == .summary { editor.string = "Keep this prompt"; general.summaryPrompt = "Keep this prompt" }
            try sendEsc(in: sWin); XCTAssertTrue(sModel.settingsPresented && sWin.firstResponder !== editor, "\(section) blur")
            if section == .summary { XCTAssertEqual(general.summaryPrompt, "Keep this prompt") }
            try sendEsc(repeat: true, in: sWin); XCTAssertTrue(sModel.settingsPresented, "\(section) repeat")
            try sendEsc(in: sWin); XCTAssertFalse(sModel.settingsPresented, "\(section) close")
        }
    }

    func testOpenSettingsDismissesPopoversPreservesLinkDraftAndKeepsMenuOnSaveFailure() async throws {
        let (db, model, id) = try fixture()
        model.selectedID = id; model.selectedTab = .notes
        var frames: [String: CGRect] = [:]
        let (win, host) = makeMeasuredWindow(MeetView(model: model), width: 960, height: 640) { frames = $0 }
        defer { MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }; MeetUITestHelpers.tearDownWindow(win) }
        win.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(host)

        func sendCmd(_ code: UInt16, _ char: String) throws {
            let target = MeetOpenPopovers.open.last?.panel ?? NSApp.keyWindow ?? win
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber, context: nil,
                characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code))
            if MeetOpenDialogs.handleKeyDown(ev) != nil { _ = target.performKeyEquivalent(with: ev) }
            MeetUITestHelpers.drain(0.05)
        }
        func openAddResourceMenu() throws {
            let r = try XCTUnwrap(frames["note-links-add"])
            try click(NSPoint(x: r.midX, y: host.bounds.height - r.midY), in: win, host: host)
        }
        let notesEditor = try XCTUnwrap(NotesEditorTests().findEditor(host))

        enum OpenSurface: String, CaseIterable { case addResourceMenu, linkEditor }
        for surface in OpenSurface.allCases {
            win.makeFirstResponder(notesEditor); MeetUITestHelpers.drain(0.03)
            switch surface {
            case .addResourceMenu:
                try openAddResourceMenu()
                XCTAssertFalse(MeetOpenPopovers.open.isEmpty, "menu opened")
            case .linkEditor:
                try sendCmd(37, "l")
                let field = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSTextField.self, in: MeetOpenPopovers.open.last?.panel?.contentView))
                replaceText(in: field, with: "https://example.com/settings-draft")
            }
            XCTAssertTrue(model.openSettings(), surface.rawValue)
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            XCTAssertTrue(MeetOpenPopovers.open.isEmpty, "popovers closed for \(surface.rawValue)")
            try sendCmd(2, "d")
            XCTAssertNil(model.documentPage, "⌘D blocked under Settings for \(surface.rawValue)")
            model.closeSettings()
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            if NSApp.keyWindow === win { XCTAssertTrue(win.firstResponder === notesEditor, "focus restored (\(surface.rawValue))") }
            if surface == .linkEditor {
                try sendCmd(37, "l")
                let reopened = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSTextField.self, in: MeetOpenPopovers.open.last?.panel?.contentView))
                XCTAssertEqual(reopened.stringValue, "https://example.com/settings-draft")
                MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }
                host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain(0.05)
            }
        }

        notesEditor.insertText("unsaved before settings", replacementRange: notesEditor.selectedRange())
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_body BEFORE INSERT ON noteBodies BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END") }
        try openAddResourceMenu()
        XCTAssertFalse(MeetOpenPopovers.open.isEmpty)
        XCTAssertFalse(model.openSettings())
        XCTAssertFalse(model.settingsPresented)
        XCTAssertFalse(MeetOpenPopovers.open.isEmpty, "menu stays open when Settings fails to open")
        MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER reject_body") }
        try model.notesModel?.flush()
    }

    func testEscapeInSettingsCancelsRejectedStatusOrLabelNameBeforeClosingSettings() async throws {
        enum Kind: String, CaseIterable { case status, label }
        for kind in Kind.allCases {
            let (_, sModel, _) = try fixture()
            let promises = PromisesPreview.model()
            let companies = CompaniesModel(store: CompaniesPreview.store(), people: PeoplePreview.model())
            var frames: [String: CGRect] = [:]
            let (sWin, sHost) = makeMeasuredWindow(
                MeetView(model: sModel, initialSettings: kind == .status ? .promiseStatuses : .labels, promises: promises, companies: companies),
                width: 1120, height: 760) { frames = $0 }
            defer { MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }; MeetUITestHelpers.tearDownWindow(sWin) }
            sWin.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(sHost)

            func sendEsc() throws {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sWin.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
                MeetUITestHelpers.drain(0.08)
            }
            func triggerRename() throws {
                if kind == .label {
                    let r = try XCTUnwrap(frames["labels-add"])
                    try click(NSPoint(x: r.midX, y: sHost.bounds.height - r.midY), in: sWin, host: sHost)
                    return
                }
                let r = try XCTUnwrap(frames["status-row-todo"])
                try click(NSPoint(x: r.maxX - 24, y: sHost.bounds.height - r.midY), in: sWin, host: sHost)
                let menuPanel = try XCTUnwrap(MeetOpenPopovers.open.last?.panel)
                let inset = MeetLayout.shadowRadius + MeetLayout.shadowY
                try click(NSPoint(x: menuPanel.frame.width / 2, y: menuPanel.frame.height - inset - 24), in: menuPanel, host: sHost)
            }
            func rejectRename() async throws {
                let field = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost))
                replaceText(in: field, with: kind == .status ? "Backlog" : "Team")
                sWin.makeFirstResponder(nil)
                await MeetUITestHelpers.settle(sHost)
            }
            func hasError() -> Bool { kind == .status ? promises.statusRenameErrorID != nil : companies.labelRenameErrorID != nil }

            try triggerRename(); await MeetUITestHelpers.settle(sHost); try await rejectRename()
            XCTAssertFalse(sWin.firstResponder is NSText, "caret is outside field (\(kind.rawValue))")
            XCTAssertTrue(hasError(), "error recorded (\(kind.rawValue))")

            if kind == .status {
                try triggerRename(); await MeetUITestHelpers.settle(sHost)
                let restarted = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost))
                XCTAssertEqual(restarted.string, "Todo")
                XCTAssertFalse(hasError())
                try await rejectRename()
                XCTAssertTrue(hasError())
            }

            try sendEsc()
            sHost.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(sHost)
            XCTAssertTrue(sModel.settingsPresented, "Settings stay open after first Esc (\(kind.rawValue))")
            XCTAssertFalse(hasError(), "error cleared (\(kind.rawValue))")
            XCTAssertNil(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost), "rename ended (\(kind.rawValue))")
            XCTAssertTrue(kind == .status ? promises.statuses.first { $0.id == "todo" }?.name == "Todo" : companies.labels.contains { $0.name == "New label" })

            try sendEsc()
            sHost.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(sHost)
            XCTAssertFalse(sModel.settingsPresented, "Settings close after second Esc (\(kind.rawValue))")
        }
    }

    private func makeMeasuredWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat, onFrames: @escaping ([String: CGRect]) -> Void) -> (NSWindow, NSHostingView<AnyView>) {
        let root = AnyView(view.frame(width: width, height: height).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { onFrames(a.mapValues { p[$0] }) }(); Color.clear } })
        return MeetUITestHelpers.makeWindow(rootView: root, width: width, height: height)
    }
    private func click(_ point: NSPoint, in window: NSWindow, host: NSView) throws {
        for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: t, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0)))
        }
        host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain(0.08)
    }
    private func replaceText(in view: NSTextView, with text: String) {
        view.window?.makeFirstResponder(view); MeetUITestHelpers.drain(0.03)
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        view.insertText(text, replacementRange: view.selectedRange())
        MeetUITestHelpers.drain(0.05)
    }
    private func replaceText(in field: NSTextField, with text: String) {
        field.window?.makeFirstResponder(field); MeetUITestHelpers.drain(0.03)
        if let editor = field.currentEditor() as? NSTextView {
            editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertText(text, replacementRange: editor.selectedRange())
        } else {
            field.stringValue = text
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        }
        MeetUITestHelpers.drain(0.05)
    }

    private func fixture() throws -> (MeetDatabase, MeetModel, UUID) {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("shell-272", "2026-11-17T08:00:00"), transcript: "Synthetic transcript"))
        return (db, MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date())), note.id)
    }
    private func window() -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
    private func drain() async { await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } } }
}
