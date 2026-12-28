import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Promises screens rendered in light and dark.
/// MEET_CAPTURE_SCREENSHOTS=1 writes PNGs to $MEET_PROMISES_RENDER_DIR (or TMPDIR/promises-renders).
@MainActor final class PromisesUITests: XCTestCase {
    func testListScreensRenderInBothThemes() async throws {
        let model = try await signedInModel()
        let promises = PromisesPreview.model()
        promises.showList()
        try capture(MeetView(model: model, people: promises.people, promises: promises), name: "promises-01-all-pr1", height: 1060)
        let list = try renderedText(listContent(promises))
        for text in ["All", "I owe", "Owed to me", "Open", "Closed", "Выслать Лоре приглашение на новоселье", "Nov 18", "Утренняя планёрка",
                     "Кофе с Эммой"] {
            XCTAssertTrue(list.contains(text), "Missing \(text): \(list)")
        }
        XCTAssertFalse(list.contains("Уилл: условия аренды машины"), "UI-31: closed promises are hidden by default")
        XCTAssertFalse(list.contains("Closed by"), "Done rows are plain rows")
        XCTAssertFalse(list.contains("Display"), "No Display button (owner 2026-11-21)")
        promises.statusFilter = .closed
        try capture(MeetView(model: model, people: promises.people, promises: promises), name: "promises-02-done-tab-pr1b", height: 1060)
        let done = try renderedText(listContent(promises))
        XCTAssertTrue(done.contains("Кевин: таблица расходов и материалов на ремонт") && done.contains("Уилл: условия аренды машины"))
        XCTAssertFalse(done.contains("Выслать Лоре"), "Done shows closed promises only: \(done)")
        let empty = PromisesModel(store: InMemoryPromisesStore(), people: PromisesPreview.people(), ownerName: PromisesPreview.owner,
                                  timeZone: .gmt, now: { PromisesPreview.now })
        empty.showList()
        try capture(MeetView(model: model, people: empty.people, promises: empty), name: "promises-04-empty-pr1d", height: 1060, checkContent: false)
        let emptyText = try renderedText(MeetPromisesEmptyState())
        XCTAssertTrue(emptyText.contains("No promises yet") && emptyText.contains("New promise"), emptyText)
    }

    func testMenusRenderInBothThemes() throws {
        try capture(MeetPromiseStatusMenu(current: .todo) { _ in }.padding(40), name: "promises-03-status-menu-pr1c",
                    width: 320, height: 340, checkContent: false)
        let menu = try renderedText(MeetPromiseStatusMenu(current: .todo) { _ in })
        for text in ["Change status…", "New", "Todo", "In Progress", "Backlog", "Done", "Canceled", "6"] {
            XCTAssertTrue(menu.contains(text), "Missing \(text): \(menu)")
        }
        let promises = PromisesPreview.model()
        try capture(MeetPromisePersonPicker(current: nil, people: promises.peopleMatching, choosePerson: { _ in }, chooseName: { _ in })
                        .padding(40), name: "promises-12-person-picker", width: 360, height: 420, checkContent: false)
        try capture(MeetPromiseMeetingPicker(current: PromisesPreview.id(2), meetings: promises.recentMeetings, date: promises.meetingDate) { _ in }
                        .padding(40), name: "promises-13-meeting-picker", width: 400, height: 460, checkContent: false)
        // Every status glyph, 14 pt and 28 pt, for the sprite comparison.
        try capture(HStack(spacing: 16) {
            ForEach(PromiseStatus.defaults) { status in
                VStack(spacing: 8) { MeetPromiseStatusGlyph(status: status); MeetPromiseStatusGlyph(status: status, size: 28) }
            }
            MeetPromisesNavGlyph(); MeetPromiseAgentAvatar()
        }.padding(20).background(MeetColor.bgMain.color), name: "promises-14-status-glyphs", width: 340, height: 100, checkContent: false)
    }

    func testPromisePageRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let open = PromisesPreview.pageModel()
        try capture(MeetView(model: model, people: open.people, promises: open), name: "promises-06-page-pr2", height: 900)
        let promise = try XCTUnwrap(open.selectedPromise)
        let page = try renderedText(HStack(alignment: .top) {
            PromiseColumn(promises: open, promise: promise).frame(width: 700)
            PromiseSidebar(promises: open, promise: promise)
        })
        // Tabular timecodes and issue keys lose their text in the PDF pass; the model tests check those strings.
        for text in ["Прислать Эмме фото с поездки", "Said at the meeting", "Кофе с Эммой", "Fri, Nov 14", "Робин", "Activity",
                     "created the promise from Кофе с Эммой", "changed status from New to Todo", "from Linear",
                     "heard it again at Кофе с Эммой", "Фото ещё жду", "Properties", "Todo", "Робин Монтгомери", "You",
                     "Эмма Райт", "Fri, Nov 21", "«к пятнице»", "Linear", "Альбом для Эммы", "Dot"] {
            XCTAssertTrue(page.contains(text), "Missing \(text): \(page)")
        }
        XCTAssertFalse(page.contains("via MCP"))
        let closed = PromisesPreview.pageModel(closedByAgent: true)
        try capture(MeetView(model: model, people: closed.people, promises: closed), name: "promises-07-closed-by-agent-pr2b", height: 900)
        let closedPromise = try XCTUnwrap(closed.selectedPromise)
        let closedText = try renderedText(HStack(alignment: .top) {
            PromiseColumn(promises: closed, promise: closedPromise).frame(width: 700)
            PromiseSidebar(promises: closed, promise: closedPromise)
        })
        for text in ["Dot closed this promise", "Reopen", "Wed, Nov 19", "Да, фото получила", "by Dot",
                     "changed status from Todo to Done"] {
            XCTAssertTrue(closedText.contains(text), "Missing \(text): \(closedText)")
        }
    }

    func testNewPromiseAndMeetingWindowRenderInBothThemes() async throws {
        let model = try await signedInModel()
        let promises = PromisesPreview.model()
        promises.showList()
        promises.startNew()
        promises.draft?.title = "Отправить Уэсу договор на подпись"
        promises.draft?.description = "Обещал в чате, не на встрече."
        promises.draft?.personID = PromisesPreview.vanya
        promises.draft?.personName = "Уэс Паркер"
        try capture(MeetView(model: model, people: promises.people, promises: promises), name: "promises-08-new-promise-pr3", height: 1060)
        let sheet = try renderedText(NewPromiseSheet(promises: promises).frame(width: 1200, height: 600))
        for text in ["I owe", "Owed to me", "Отправить Уэсу договор на подпись", "Todo", "You → Уэс Паркер", "Due date", "Meeting",
                     "Linear", "Create more", "Create promise"] {
            XCTAssertTrue(sheet.contains(text), "Missing \(text): \(sheet)")
        }
        promises.draft?.direction = .owed
        XCTAssertTrue(try renderedText(NewPromiseSheet(promises: promises).frame(width: 1200, height: 600)).contains("Уэс Паркер → You"))

        let meeting = PromisesPreview.meetingModel()
        try capture(MeetView(model: model, people: meeting.people, promises: meeting), name: "promises-11-modal-from-meeting-pr4b", height: 900)
        let promise = try XCTUnwrap(meeting.modalPromise)
        let header = try renderedText(PromiseModalScreen(promises: meeting, promise: promise).frame(width: 1440, height: 900))
        for text in ["Встреча Quarry", "Promises", "Open page"] { XCTAssertTrue(header.contains(text), "Missing \(text): \(header)") }
        // ImageRenderer skips the window's ScrollView; render its column and cards directly.
        let modal = try renderedText(HStack(alignment: .top) {
            PromiseColumn(promises: meeting, promise: promise).frame(width: 640)
            PromiseSidebar(promises: meeting, promise: promise, width: 304)
        })
        for text in ["Отправить Нолану список площадок", "Said at the meeting", "Wed, Oct 28", "Robin", "New",
                     "Robin Montgomery", "Nolan Vance", "Fri, Oct 30", "«до пятницы»", "Dot", "created the promise from Встреча Quarry"] {
            XCTAssertTrue(modal.contains(text), "Missing \(text): \(modal)")
        }
    }

    func testStatusGlyphsDrawTheirLinearColors() throws {
        for (status, hex) in [(PromiseStatus.new, "#fc7840"), (.todo, "#8a8f98"), (.inProgress, "#ab8800"), (.backlog, "#9c9da1"),
                              (.done, "#6d78d5"), (.canceled, "#9c9da1")] {
            let host = NSHostingView(rootView: MeetPromiseStatusGlyph(status: status, size: 32).frame(width: 32, height: 32))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), status.id)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let expected = MeetColor.nsColor(hex: hex)
            var matching = 0, transparentCenter = false
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent > 0.9, abs(color.redComponent - expected.redComponent) < 0.04,
                   abs(color.greenComponent - expected.greenComponent) < 0.04, abs(color.blueComponent - expected.blueComponent) < 0.04 { matching += 1 }
                if x == 16, y == 16 { transparentCenter = color.alphaComponent < 0.1 }
            } }
            XCTAssertGreaterThan(matching, 40, status.id)
            // Todo and backlog are rings; done, canceled and new cut their mark out of the disc.
            if [.todo, .backlog, .canceled, .new].contains(status) { XCTAssertTrue(transparentCenter, "\(status.id) centre") }
            if status == .inProgress { XCTAssertFalse(transparentCenter, "In Progress fills the right half up to the centre") }
        }
    }

    // MARK: Helpers

    private func listContent(_ promises: PromisesModel) -> some View {
        VStack(spacing: 0) {
            MeetPromisesViewBar(tab: .constant(promises.tab), status: .constant(promises.statusFilter))
            ForEach(promises.groups) { group in
                MeetPromiseGroupHeader(direction: group.direction, count: group.promises.count)
                ForEach(group.promises) { promise in
                    MeetPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
                                   meeting: promises.meeting(promise), counterpart: promises.counterpart(promise))
                }
            }
        }.frame(width: 1200)
    }

    private func signedInModel() async throws -> MeetModel {
        let source = ImportSource([[]])
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(PeoplePreview.now.addingTimeInterval(-86400 * 30)), timeZone: .gmt, now: { PeoplePreview.now })
        await source.setAuth(.notSignedIn); await model.start()
        await model.connect()
        return model
    }

    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat, checkContent: Bool = true) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height).background(MeetColor.bgSidebar.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width)); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 60, to: bitmap.pixelsHigh - 40, by: 3) {
                    for x in stride(from: 400, to: bitmap.pixelsWide - 40, by: 3) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                            + abs(color.blueComponent - background.blueComponent) > 0.1 { content += 1 }
                    }
                }
                XCTAssertGreaterThan(content, 200, "Blank main content: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment["MEET_PROMISES_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("promises-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }

    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

    // MARK: - Create modal focus and Esc

    func testCreateModalsFocusFirstFieldAndCloseOnEscape() async throws {
        let model = try await signedInModel(), promises = PromisesPreview.model(), spaces = SpacesPreview.model()
        spaces.showInbox(); spaces.inboxSelection = SpacesPreview.domainPromise
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: MeetView(model: model, people: promises.people, promises: promises, spaces: spaces)
                .environment(\.meetNativeControls, true).frame(width: 1120, height: 760),
            width: 1120, height: 760
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }
        window.makeKeyAndOrderFront(nil); await MeetUITestHelpers.settle(host)

        func sendKey(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) throws {
            let win = target ?? window
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            if mods.contains(.command), win.performKeyEquivalent(with: ev) { MeetUITestHelpers.drain(0.03); return }
            if code == 53 { NSApp.sendEvent(ev) } else if MeetOpenDialogs.handleKeyDown(ev) != nil { win.sendEvent(ev) }
            MeetUITestHelpers.drain(0.04)
        }
        enum ModalCase {
            case newPromise(draft: String?), newSpace(draft: String?, inSettings: Bool)
            var initial: String { switch self { case .newPromise(let d), .newSpace(let d, _): d ?? "" } }
        }
        func open(_ modal: ModalCase) async {
            promises.cancelNew(); spaces.cancelNewSpace(); host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            switch modal {
            case .newPromise(let draft):
                if model.settingsPresented { model.closeSettings() }
                if let draft { promises.startNew(); promises.draft?.title = draft; promises.cancelNew() }
                promises.startNew()
            case .newSpace(let draft, let inSettings):
                if inSettings { _ = model.openSettings() } else if model.settingsPresented { model.closeSettings() }
                if let draft { spaces.startNewSpace(); spaces.draft?.name = draft; spaces.cancelNewSpace() }
                if inSettings { spaces.startNewSpaceInSettings() } else { spaces.startNewSpace() }
            }
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        }
        func isOpen(_ m: ModalCase) -> Bool { switch m { case .newPromise: promises.draft != nil; case .newSpace: spaces.draft != nil } }
        func text(of m: ModalCase) -> String { switch m { case .newPromise: promises.draft?.title ?? ""; case .newSpace: spaces.draft?.name ?? "" } }

        let cases: [ModalCase] = [
            .newPromise(draft: nil), .newPromise(draft: "Send contract"),
            .newSpace(draft: nil, inSettings: false), .newSpace(draft: "Operations", inSettings: false),
            .newSpace(draft: nil, inSettings: true), .newSpace(draft: "Team Alpha", inSettings: true),
        ]
        for modal in cases {
            await open(modal)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "\(modal): first field focused")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: (modal.initial as NSString).length, length: 0), "\(modal): caret at end")
            try sendKey(0, "a")
            XCTAssertEqual(text(of: modal), modal.initial + "a", "\(modal): letter enters first field")

            // IME marked text receives Esc before the form closes.
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            try sendKey(53, "\u{1b}")
            XCTAssertTrue(isOpen(modal), "\(modal): Esc during IME keeps form open")
            editor.unmarkText(); editor.string = modal.initial + "a"
            switch modal { case .newPromise: promises.draft?.title = modal.initial + "a"; case .newSpace: spaces.draft?.name = modal.initial + "a" }

            // Esc with cursor closes and preserves draft; reopen keeps draft; Esc without focus also closes.
            try sendKey(53, "\u{1b}"); XCTAssertFalse(isOpen(modal), "\(modal): Esc with focus closes")
            switch modal {
            case .newPromise: promises.startNew()
            case .newSpace(_, let s): if s { spaces.startNewSpaceInSettings() } else { spaces.startNewSpace() }
            }
            host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
            XCTAssertEqual(text(of: modal), modal.initial + "a", "\(modal): draft preserved after Esc")
            window.makeFirstResponder(nil); MeetUITestHelpers.drain(0.02)
            try sendKey(53, "\u{1b}"); XCTAssertFalse(isOpen(modal), "\(modal): Esc without focus closes")
            switch modal {
            case .newPromise: promises.startNew(); promises.draft?.title = ""; promises.cancelNew()
            case .newSpace: spaces.startNewSpace(); spaces.draft?.name = ""; spaces.cancelNewSpace()
            }
        }

        // Layered Esc: dialog first, icon picker popover first, then form; Inbox keys return after close.
        if model.settingsPresented { model.closeSettings() }
        spaces.inboxSelection = SpacesPreview.domainPromise
        host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        await open(.newSpace(draft: nil, inSettings: false))
        model.pendingRecordingDeletion = .reset; host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        try sendKey(53, "\u{1b}"); XCTAssertNil(model.pendingRecordingDeletion); XCTAssertNotNil(spaces.draft)

        let iconPoint = NSPoint(x: (1120 - MeetSpacesMetrics.sheetWidth) / 2 + MeetSpace.s250 + MeetSpacesMetrics.sheetTile / 2,
                                y: host.bounds.height - (MeetSpacesMetrics.sheetTop + MeetPromisesMetrics.composerHeader + MeetSpace.s050 + MeetSpacesMetrics.sheetTile / 2))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: iconPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)
        XCTAssertTrue(MeetOpenPopovers.hasOpenPopover(in: window))
        try sendKey(53, "\u{1b}", in: try XCTUnwrap(MeetOpenPopovers.open.last?.panel))
        host.layoutSubtreeIfNeeded(); MeetUITestHelpers.drain(0.15)
        XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window)); XCTAssertNotNil(spaces.draft)
        try sendKey(53, "\u{1b}"); XCTAssertNil(spaces.draft)
        host.layoutSubtreeIfNeeded(); await MeetUITestHelpers.settle(host)

        // Page keys (Inbox) work after Esc without clicking; ⌘Return creates both forms.
        let beforeInbox = spaces.inboxSelection
        try sendKey(38, "j"); XCTAssertNotEqual(spaces.inboxSelection, beforeInbox)
        await open(.newSpace(draft: nil, inSettings: false))
        try sendKey(0, "a"); try sendKey(36, "\r", mods: .command)
        XCTAssertNil(spaces.draft); XCTAssertTrue(spaces.spaces.contains { $0.name == "a" })
        await open(.newPromise(draft: nil)); promises.draft?.personName = "Alex"
        try sendKey(0, "a"); try sendKey(36, "\r", mods: .command)
        XCTAssertNil(promises.draft); XCTAssertTrue(promises.store.allPromises().contains { $0.title == "a" })
    }

    func testCreateModalHeightAndPopoverIMEEscape() async throws {
        let model = try await signedInModel(), promises = PromisesPreview.model(), spaces = SpacesPreview.model()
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

        func assertHugs(_ label: String, maxHeight: CGFloat) throws -> CGFloat {
            let card = try XCTUnwrap(frames["promise-sheet-card"], label), content = try XCTUnwrap(frames["promise-sheet-content"], label)
            let footer = try XCTUnwrap(frames["create-modal-footer"], label)
            XCTAssertEqual(card.height, content.height, accuracy: 1, "\(label): card != content")
            XCTAssertEqual(footer.maxY, card.maxY, accuracy: 1, "\(label): void below footer")
            XCTAssertLessThan(card.height, maxHeight - 100, "\(label): stretched to \(card.height)")
            return card.height
        }

        // Empty, draft, and error heights hug content on both forms; error grows the card.
        let promiseMax = 760 - MeetPromisesMetrics.composerTop - MeetSpace.s300
        promises.startNew(); await MeetUITestHelpers.settle(host)
        let emptyPromiseH = try assertHugs("empty New promise", maxHeight: promiseMax)
        promises.draft?.title = "Send summary"; promises.draft?.description = "Short draft."
        await MeetUITestHelpers.settle(host); _ = try assertHugs("draft New promise", maxHeight: promiseMax)
        _ = promises.createDraft(); await MeetUITestHelpers.settle(host); XCTAssertNotNil(promises.editError)
        XCTAssertGreaterThan(try assertHugs("error New promise", maxHeight: promiseMax), emptyPromiseH)

        // Very long description caps card inside window with buttons visible.
        promises.clearError()
        promises.draft?.description = Array(repeating: "Long description line that overflows the sheet height.", count: 40).joined(separator: "\n")
        await MeetUITestHelpers.settle(host)
        let longCard = try XCTUnwrap(frames["promise-sheet-card"]), longFooter = try XCTUnwrap(frames["create-modal-footer"])
        XCTAssertTrue(longCard.height > emptyPromiseH + 100 && longCard.height <= promiseMax + 1 && longCard.maxY <= 760 - MeetSpace.s300 + 1)
        XCTAssertTrue(longFooter.minY >= longCard.minY - 1 && longFooter.maxY <= longCard.maxY + 1, "footer outside card")
        promises.cancelNew(); await MeetUITestHelpers.settle(host)

        let spaceMax = 760 - MeetSpacesMetrics.sheetTop - MeetSpace.s300
        spaces.startNewSpace(); await MeetUITestHelpers.settle(host)
        let emptySpaceH = try assertHugs("empty New space", maxHeight: spaceMax)
        spaces.draft?.name = "Operations"; spaces.draft?.description = "Team space"
        await MeetUITestHelpers.settle(host); _ = try assertHugs("draft New space", maxHeight: spaceMax)
        spaces.draft?.name = ""; _ = spaces.createSpace(); await MeetUITestHelpers.settle(host); XCTAssertNotNil(spaces.error(for: .newSpace))
        XCTAssertGreaterThan(try assertHugs("error New space", maxHeight: spaceMax), emptySpaceH)
        spaces.cancelNewSpace(); await MeetUITestHelpers.settle(host)

        // Popover Esc during IME composition keeps the menu open; next Esc closes it.
        var menuOpen = true
        let menuWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        menuWin.isReleasedWhenClosed = false; defer { menuWin.close() }
        let anchor = NSView(frame: NSRect(x: 40, y: 300, width: 24, height: 24))
        let container = NSView(frame: menuWin.contentLayoutRect); container.addSubview(anchor); menuWin.contentView = container
        let presenter = MeetPopoverPresenter(); defer { presenter.close() }
        let popoverEditor = PopoverEscapeSpyTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        presenter.update(anchor: anchor, isPresented: Binding(get: { menuOpen }, set: { menuOpen = $0 }),
                         content: AnyView(VStack(spacing: 0) {
                             MeetPromiseStatusMenu(current: .todo) { _ in }
                             PopoverEscapeSpyField(view: popoverEditor).frame(width: 120, height: 24)
                         }.environment(\.meetNativeControls, true)), constrainToWindow: true)
        MeetUITestHelpers.drain(0.05)
        let panel = try XCTUnwrap(presenter.panel)
        XCTAssertTrue(panel.makeFirstResponder(popoverEditor)); MeetUITestHelpers.drain(0.03)
        popoverEditor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApp.sendEvent(esc); MeetUITestHelpers.drain(0.05)
        XCTAssertEqual(popoverEditor.keyDownCodes, [53], "first Esc must reach the field with marked text")
        XCTAssertTrue(menuOpen && MeetOpenPopovers.hasOpenPopover(in: menuWin), "Esc during IME keeps popover open")
        popoverEditor.unmarkText(); NSApp.sendEvent(esc); MeetUITestHelpers.drain(0.15)
        XCTAssertFalse(menuOpen || MeetOpenPopovers.hasOpenPopover(in: menuWin), "second Esc closes popover")
        XCTAssertEqual(popoverEditor.keyDownCodes, [53], "second Esc closes popover instead of forwarding again")
    }
}

@MainActor private final class PopoverEscapeSpyTextView: NSTextView {
    var keyDownCodes: [UInt16] = []
    override func keyDown(with event: NSEvent) { keyDownCodes.append(event.keyCode); super.keyDown(with: event) }
}
private struct PopoverEscapeSpyField: NSViewRepresentable {
    let view: PopoverEscapeSpyTextView
    func makeNSView(context: Context) -> PopoverEscapeSpyTextView { view }
    func updateNSView(_ nsView: PopoverEscapeSpyTextView, context: Context) {}
}
