import XCTest
import SwiftUI
import AppKit
@testable import SinceKit

@MainActor final class GlassMenuTests: XCTestCase {
    func testRecordingMenuUsesStandardRowsAndAsksBeforeDeletingOnlyLocalRecordings() async throws {
        _ = NSApplication.shared
        let db = try AppDatabase(url: nil)
        let id = UUID()
        try await db.attachRecording(id, recoveredStart: Date())
        let remote = try syntheticRecord("remote", "2026-11-03T08:00:00")
        try db.save(recording: remote, transcript: "Cloud")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = RecordingSettings(root: root,
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let controller = MeetingRecording(database: db, settings: settings)
        let model = AppModel(source: ImportSource([[]]), databaseResult: .success(db),
                              preferences: MemoryFeedPreferences(.distantPast), recordings: controller)
        let local = try XCTUnwrap(db.noteSummaries().first { $0.recordingID == id })
        XCTAssertNil(NotePageScreen(model: model, note: .init(recording: local, meeting: nil)).deleteRecordingAction)
        let task = Task { await controller.run() }
        defer { task.cancel() }
        for _ in 0..<400 where !controller.canStart { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(controller.canStart)
        for recording in try db.noteSummaries() {
            let card = NoteFeedItem(recording: recording, meeting: nil)
            let page = NotePageScreen(model: model, note: card)
            let bar = DSWindowTopBar(copyTranscript: TranscriptCopy(transcript: .processing),
                                       rename: {}, deleteRecording: page.deleteRecordingAction)
            let items = bar.noteActions
            if recording.plaudID == remote.id {
                XCTAssertEqual(items.map(\.title), ["Rename", "Copy transcript"])
                continue
            }
            XCTAssertEqual(items.map(\.title), ["Rename", "Copy transcript", "Delete recording"])
            XCTAssertEqual(items.last?.icon, .trash2)
            XCTAssertEqual(items.last?.iconColor, .textPrimary)
            XCTAssertNil(items.last?.shortcut)
            for scheme in [ColorScheme.light, .dark] {
                let menu = try bitmap(DSGlassMenu(width: DSGlassMenuMetrics.noteWidth, items: items, dismiss: {})
                    .environment(\.colorScheme, scheme))
                XCTAssertEqual(menu.pixelsWide, 260)
                XCTAssertEqual(menu.pixelsHigh, 120)
                if ProcessInfo.processInfo.environment["SINCE_CAPTURE_SCREENSHOTS"] == "1" {
                    let file = FileManager.default.temporaryDirectory.appending(path: "recording-menu-\(scheme).png")
                    try XCTUnwrap(menu.representation(using: .png, properties: [:])).write(to: file)
                }
            }
            items.last?.perform()
            XCTAssertEqual(model.pendingRecordingDeletion, .recording(id, linked: false))
            XCTAssertFalse(try db.isDeleted(recording.plaudID))
            model.pendingRecordingDeletion = nil
            XCTAssertNotNil(try db.note(recording.id))
        }
        task.cancel()
        await task.value
    }

    func testNoteMenuKeepsRenameAndCopyActionsIconsAndShortcuts() throws {
        _ = NSApplication.shared
        var renamed = 0
        var copied: [String] = []
        let menu = DSActionsMenu(copyTranscript: TranscriptCopy(transcript: .ready("Transcript text")),
            rename: { renamed += 1 }, write: { copied.append($0) })
        XCTAssertEqual(menu.items.map(\.title), ["Rename", "Copy transcript"])
        XCTAssertEqual(menu.items.map(\.icon), [.pencil, .copy])
        XCTAssertEqual(menu.items.map(\.shortcut), ["⌘R", "⇧⌘C"])
        menu.items[0].perform()
        XCTAssertEqual(renamed, 1)
        XCTAssertTrue(copied.isEmpty)
        menu.items[1].perform()
        XCTAssertEqual(copied, ["Transcript text"])
        let disabled = DSActionsMenu(copyTranscript: TranscriptCopy(transcript: .processing), write: { copied.append($0) })
        XCTAssertFalse(disabled.items[0].enabled)
        disabled.items[0].perform()
        XCTAssertEqual(copied.count, 1)
    }
    func testArrowNavigationWrapsAndSkipsDisabledItems() {
        let items = [item("Rename"), item("Unavailable", enabled: false), item("Copy")]
        XCTAssertEqual(DSGlassMenuNavigation.next(from: nil, direction: 1, items: items), 0)
        XCTAssertEqual(DSGlassMenuNavigation.next(from: 0, direction: 1, items: items), 2)
        XCTAssertEqual(DSGlassMenuNavigation.next(from: 2, direction: 1, items: items), 0)
        XCTAssertEqual(DSGlassMenuNavigation.next(from: 0, direction: -1, items: items), 2)
        XCTAssertEqual(DSGlassMenuNavigation.next(from: nil, direction: -1, items: items), 2)
        XCTAssertNil(DSGlassMenuNavigation.next(from: nil, direction: 1, items: []))
        XCTAssertNil(DSGlassMenuNavigation.next(from: nil, direction: 1, items: [item("Disabled", enabled: false)]))
    }
    func testContainerAndRowsHaveWonderGeometryAndBackgroundsInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            try withAppearance(appearance) {
                for width: CGFloat in [260, 200] {
                    let menu = try bitmap(DSGlassMenu(width: width, items: [item("Rename"), item("Copy transcript")], dismiss: {})
                        .environment(\.colorScheme, scheme))
                    XCTAssertEqual(menu.pixelsWide, Int(width))
                    XCTAssertEqual(menu.pixelsHigh, 84) // 2 * 36 + 2 * 6
                    try assertColor(menu, at: CGPoint(x: width / 2, y: 3), equals: .glassSheet, scheme: scheme)
                }
                let row = item("Rename")
                for (highlighted, selected, expected) in [(false, false, DSColor.glassSheet), (true, false, .bgActive), (false, true, .accentTint)] {
                    var value = row; value.selected = selected
                    let image = try bitmap(DSGlassMenuRow(item: value, highlighted: highlighted, action: {})
                        .frame(width: 248).environment(\.colorScheme, scheme))
                    XCTAssertEqual(image.pixelsHigh, 36)
                    try assertColor(image, at: CGPoint(x: 230, y: 18), equals: expected, scheme: scheme)
                }
                let normal = try bitmap(DSGlassMenuRow(item: row, action: {}).frame(width: 248).environment(\.colorScheme, scheme))
                let empty = try bitmap(DSGlassMenuRow(item: item(""), action: {}).frame(width: 248).environment(\.colorScheme, scheme))
                XCTAssertNotEqual(normal.tiffRepresentation, empty.tiffRepresentation)
                // Icon region includes ink independently of the title.
                let bg = try XCTUnwrap(normal.colorAt(x: 230, y: 18))
                let ink = (10..<24).flatMap { x in (11..<25).compactMap { y in normal.colorAt(x: x, y: y) } }.filter { $0 != bg }
                XCTAssertGreaterThan(ink.count, 10)
            }
        }
    }
    func testMenuTopAndRightMatchNoteBarIncludingAtScreenEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let inset: CGFloat = 56
        // Note bar ends at y=858 in AppKit (42 below the screen top), right=12.
        let anchor = CGRect(x: 0, y: 858, width: 1428, height: 42)
        let origin = DSPopoverPresenter.origin(anchor: anchor, panelSize: CGSize(width: 372, height: 196),
            visible: screen, alignment: .trailing, gap: 2, inset: inset)
        let surface = CGRect(origin: CGPoint(x: origin.x + inset, y: origin.y + inset), size: CGSize(width: 260, height: 84))
        XCTAssertEqual(screen.maxY - surface.maxY, 44)
        XCTAssertEqual(screen.maxX - surface.maxX, 12)
    }

    func testControllerHandlesArrowsEnterAndEscapeWithoutAKeyWindow() throws {
        var open = true
        var calls: [String] = []
        let controller = DSGlassMenuController()
        controller.items = [
            DSGlassMenuItem(id: "first", title: "First", icon: .pencil, action: { calls.append("first") }),
            DSGlassMenuItem(id: "disabled", title: "Disabled", icon: .copy, enabled: false, action: { calls.append("disabled") }),
            DSGlassMenuItem(id: "last", title: "Last", icon: .copy, action: { calls.append("last") })
        ]
        controller.dismiss = { open = false }
        XCTAssertTrue(controller.handleKeyDown(try key(code: 125, characters: "\u{f701}")))
        XCTAssertEqual(controller.highlighted, 0)
        XCTAssertTrue(controller.handleKeyDown(try key(code: 125, characters: "\u{f701}")))
        XCTAssertEqual(controller.highlighted, 2)
        XCTAssertTrue(controller.handleKeyDown(try key(code: 126, characters: "\u{f700}")))
        XCTAssertEqual(controller.highlighted, 0)
        XCTAssertTrue(controller.handleKeyDown(try key(code: 126, characters: "\u{f700}")))
        XCTAssertEqual(controller.highlighted, 2)
        XCTAssertTrue(controller.handleKeyDown(try key(code: 36, characters: "\r")))
        XCTAssertEqual(calls, ["last"])
        XCTAssertFalse(open)
        open = true
        XCTAssertTrue(controller.handleKeyDown(try key(code: 53, characters: "\u{1b}")))
        XCTAssertFalse(open)
        XCTAssertEqual(calls, ["last"])
    }

    func testPanelOwnsKeyEquivalentMatchingActivationAndDismissal() throws {
        _ = NSApplication.shared
        let panel = DSPopoverPanel()
        defer { panel.close() }
        let controller = DSGlassMenuController()
        var open = true
        var copied = 0
        controller.items = [DSGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy,
            key: "c", modifiers: [.command, .shift], action: { copied += 1 })]
        controller.dismiss = { open = false }
        panel.menuController = controller
        for flags: NSEvent.ModifierFlags in [[], .command, .shift, [.command, .shift, .option], [.command, .shift, .control]] {
            XCTAssertFalse(controller.performKeyEquivalent(with: try key(code: 8, characters: "C", modifiers: flags)))
            XCTAssertTrue(open)
            XCTAssertEqual(copied, 0)
        }
        XCTAssertFalse(controller.performKeyEquivalent(with: try key(code: 0, characters: "A", modifiers: [.command, .shift])))
        for character in ["C", "c"] {
            open = true
            XCTAssertTrue(panel.performKeyEquivalent(with: try key(code: 8, characters: character, modifiers: [.command, .shift])))
            XCTAssertFalse(open)
        }
        XCTAssertEqual(copied, 2)
        controller.items[0].enabled = false
        open = true
        XCTAssertFalse(controller.performKeyEquivalent(with: try key(code: 8, characters: "C", modifiers: [.command, .shift])))
        XCTAssertTrue(open)
        XCTAssertEqual(copied, 2)
    }

    func testPresentedMenuInstallsItsControllerAndDismissesOutside() async throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: CGRect(x: 20, y: 200, width: 32, height: 32))
        parent.contentView?.addSubview(anchor)
        let presenter = DSPopoverPresenter()
        defer { presenter.close(); parent.close() }
        var open = true
        var copied = 0
        let binding = Binding(get: { open }, set: { open = $0 })
        let items = [DSGlassMenuItem(id: "copy", title: "Copy", icon: .copy, key: "c", modifiers: [.command, .shift], action: { copied += 1 })]
        let content = AnyView(DSGlassMenu(width: 260, items: items, dismiss: { presenter.dismiss() }))
        presenter.update(anchor: anchor, isPresented: binding, content: content)
        await nextRunLoop()
        let panel = try XCTUnwrap(presenter.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotNil(panel.menuController)
        XCTAssertTrue(panel.performKeyEquivalent(with: try key(code: 8, characters: "C", modifiers: [.command, .shift])))
        XCTAssertEqual(copied, 1)
        XCTAssertFalse(open)
        open = true
        presenter.update(anchor: anchor, isPresented: binding, content: content)
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: -500, y: -500),
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNotNil(presenter.handle(outside))
        XCTAssertFalse(open)
        XCTAssertEqual(copied, 1)
    }

    func testLocalMonitorRoutesMenuKeysBeforeNonKeyPanelDispatch() async throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: CGRect(x: 20, y: 200, width: 32, height: 32))
        parent.contentView?.addSubview(anchor)
        let presenter = DSPopoverPresenter()
        defer { presenter.close(); parent.close() }
        var open = true
        var copied = 0
        let binding = Binding(get: { open }, set: { open = $0 })
        let controller = DSGlassMenuController()
        controller.items = [DSGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy,
            key: "c", modifiers: [.command, .shift], action: { copied += 1 })]
        controller.dismiss = { presenter.dismiss() }
        func show() throws {
            open = true
            presenter.update(anchor: anchor, isPresented: binding, content: AnyView(Color.clear.frame(width: 260, height: 84)))
            try XCTUnwrap(presenter.panel).menuController = controller
        }
        try show()
        // The monitor sees the parent-window event before AppKit chooses a responder.
        // No panel.performKeyEquivalent/sendEvent or key-window transition is involved.
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: parent.windowNumber,
            context: nil, characters: "C", charactersIgnoringModifiers: "C", isARepeat: false, keyCode: 8))
        XCTAssertNil(presenter.handle(shortcut))
        XCTAssertFalse(open)
        XCTAssertEqual(copied, 1)
        XCTAssertNil(presenter.panel)

        try show()
        let extraModifier = try key(code: 8, characters: "C", modifiers: [.command, .shift, .option])
        XCTAssertNotNil(presenter.handle(extraModifier))
        XCTAssertTrue(open)
        XCTAssertEqual(copied, 1)
        controller.items[0].enabled = false
        XCTAssertNotNil(presenter.handle(shortcut))
        XCTAssertTrue(open)
        XCTAssertEqual(copied, 1)
        controller.items[0].enabled = true
        XCTAssertNil(presenter.handle(try key(code: 125, characters: "\u{f701}")))
        XCTAssertEqual(controller.highlighted, 0)
        XCTAssertNil(presenter.handle(try key(code: 36, characters: "\r")))
        XCTAssertFalse(open)
        XCTAssertEqual(copied, 2)
        try show()
        XCTAssertNil(presenter.handle(try key(code: 53, characters: "\u{1b}")))
        XCTAssertFalse(open)
        XCTAssertEqual(copied, 2)
    }

    func testLocalMonitorMatchesCopyShortcutWithCyrillicAndLatinCharacters() throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: CGRect(x: 20, y: 200, width: 32, height: 32))
        parent.contentView?.addSubview(anchor)
        let presenter = DSPopoverPresenter()
        defer { presenter.close(); parent.close() }
        var open = false
        var copied = 0
        let binding = Binding(get: { open }, set: { open = $0 })
        let controller = DSGlassMenuController()
        controller.items = [DSGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy,
            key: "c", modifiers: [.command, .shift], action: { copied += 1 })]
        controller.dismiss = { presenter.dismiss() }
        for character in ["С", "c"] {
            copied = 0
            open = true
            presenter.update(anchor: anchor, isPresented: binding, content: AnyView(Color.clear.frame(width: 260, height: 84)))
            try XCTUnwrap(presenter.panel).menuController = controller
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .shift], timestamp: 0, windowNumber: parent.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 8))
            XCTAssertNil(presenter.handle(event), character)
            XCTAssertEqual(copied, 1, character)
            XCTAssertFalse(open, character)
            XCTAssertNil(presenter.panel, character)
            presenter.close()
        }
    }

    func testPopoverWithOnCancelSurvivesAppDeactivationAndDistinguishesEscFromDismiss() throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: CGRect(x: 20, y: 200, width: 32, height: 32))
        parent.contentView?.addSubview(anchor)
        let presenter = DSPopoverPresenter()
        defer { presenter.close(); parent.close() }

        var open = false
        var cancelled = 0
        var openDuringCancel = false
        let binding = Binding(get: { open }, set: { open = $0 })
        func show(withCancel: Bool) {
            open = true
            presenter.update(anchor: anchor, isPresented: binding,
                             content: AnyView(Color.clear.frame(width: 260, height: 120)),
                             onCancel: withCancel ? { openDuringCancel = open; cancelled += 1 } : nil)
        }

        // With onCancel: stays open on app deactivation, runs onCancel on Esc (even from parent window),
        // and closes without onCancel on outside click, move, resize and close.
        show(withCancel: true)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertTrue(open)
        XCTAssertNotNil(presenter.panel)
        XCTAssertEqual(cancelled, 0)

        let escInParent = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: parent.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertNil(presenter.handle(escInParent))
        XCTAssertTrue(openDuringCancel, "onCancel must run before dismiss clears presentation state")
        XCTAssertFalse(open)
        XCTAssertNil(presenter.panel)
        XCTAssertEqual(cancelled, 1)

        show(withCancel: true)
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: -500, y: -500),
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNotNil(presenter.handle(outside))
        XCTAssertFalse(open)
        XCTAssertEqual(cancelled, 1)

        for notification in [NSWindow.willMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            show(withCancel: true)
            NotificationCenter.default.post(name: notification, object: parent)
            XCTAssertFalse(open, "\(notification.rawValue) must dismiss")
            XCTAssertEqual(cancelled, 1, "\(notification.rawValue) must not invoke onCancel")
        }

        // Without onCancel: closes on deactivation and all other triggers as before.
        show(withCancel: false)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(open)
        XCTAssertNil(presenter.panel)

        for notification in [NSWindow.willMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            show(withCancel: false)
            NotificationCenter.default.post(name: notification, object: parent)
            XCTAssertFalse(open, "\(notification.rawValue) must dismiss without onCancel")
        }
        show(withCancel: false)
        XCTAssertNil(presenter.handle(escInParent))
        XCTAssertFalse(open)
        show(withCancel: false)
        XCTAssertNotNil(presenter.handle(outside))
        XCTAssertFalse(open)
        XCTAssertEqual(cancelled, 1)
    }

    private func key(code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
    private func nextRunLoop() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func withAppearance<T>(_ appearance: NSAppearance, _ work: () throws -> T) throws -> T {
        var result: Result<T, Error>!
        appearance.performAsCurrentDrawingAppearance { result = Result { try work() } }
        return try result.get()
    }
    private func item(_ title: String, enabled: Bool = true) -> DSGlassMenuItem {
        .init(id: title, title: title, icon: .pencil, enabled: enabled, action: {})
    }
    private func bitmap<V: View>(_ view: V) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
    }
    private func assertColor(_ image: NSBitmapImageRep, at point: CGPoint, equals role: DSColor, scheme: ColorScheme,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try XCTUnwrap(image.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB))
        let swatch = try bitmap(role.color.frame(width: 8, height: 8).environment(\.colorScheme, scheme))
        let expected = try XCTUnwrap(swatch.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.01, file: file, line: line)
    }
}
