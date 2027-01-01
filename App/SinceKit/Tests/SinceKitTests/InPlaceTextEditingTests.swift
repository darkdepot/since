import AppKit
import GRDB
import SwiftUI
import XCTest
@testable import SinceKit

@MainActor final class InPlaceTextEditingTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private var windows: [NSWindow] = []

    override func tearDown() {
        windows.forEach { $0.contentView = nil; $0.orderOut(nil); $0.close() }
        windows.removeAll()
        DSEditClickPoint.clear()
        DSEditClickPoint.now = { ProcessInfo.processInfo.systemUptime }
        super.tearDown()
    }

    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private func mount<V: View>(_ view: V, width: CGFloat = 700, height: CGFloat = 320,
                                scheme: ColorScheme = .light, retina: Bool = false) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        TextRendering.configure()
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: AnyView(view.environment(\.dsNativeControls, true).environment(\.colorScheme, scheme)))
        host.appearance = appearance
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window: NSWindow = retina
            ? RetinaWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            : NSWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        window.orderFront(nil)
        host.frame = NSRect(origin: .zero, size: rect.size)
        host.layoutSubtreeIfNeeded()
        windows.append(window)
        return (window, host)
    }

    private func waitUntil(_ host: NSView, _ event: String, maxPolls: Int = 3_000,
                           file: StaticString = #filePath, line: UInt = #line,
                           until ready: () -> Bool) async {
        for _ in 0..<maxPolls {
            host.layoutSubtreeIfNeeded()
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(ready(), "Timed out waiting for \(event)", file: file, line: line)
    }

    private func waitForCondition(_ event: String, maxPolls: Int = 3_000,
                                  file: StaticString = #filePath, line: UInt = #line,
                                  until ready: () -> Bool) async {
        for _ in 0..<maxPolls {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(ready(), "Timed out waiting for \(event)", file: file, line: line)
    }

    private func waitForFocusedEditor(in window: NSWindow, host: NSView,
                                      not previous: DSInPlaceTextView.TextView? = nil,
                                      _ event: String = "focused in-place editor",
                                      file: StaticString = #filePath, line: UInt = #line) async throws -> DSInPlaceTextView.TextView {
        await waitUntil(host, event, file: file, line: line) {
            guard let editor = self.activeTextView(in: host), editor !== previous else { return false }
            return window.firstResponder === editor
        }
        return try XCTUnwrap(activeTextView(in: host), "Native text editor must be mounted", file: file, line: line)
    }

    private func waitForStableFrame(_ host: NSView, _ event: String,
                                    read: () -> CGRect,
                                    matching: (CGRect) -> Bool = { $0.width > 0 && $0.height > 0 },
                                    file: StaticString = #filePath, line: UInt = #line) async {
        var previous: CGRect?
        var stablePasses = 0
        await waitUntil(host, event, file: file, line: line) {
            let current = read()
            guard matching(current) else { previous = nil; stablePasses = 0; return false }
            if current == previous {
                stablePasses += 1
                return stablePasses >= 2
            }
            previous = current
            stablePasses = 0
            return false
        }
    }

    private func flushMainQueue(_ host: NSView? = nil) async {
        for _ in 0..<2 {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            host?.layoutSubtreeIfNeeded()
        }
    }

    private func activeTextView(in view: NSView) -> DSInPlaceTextView.TextView? {
        if let textView = view as? DSInPlaceTextView.TextView { return textView }
        for subview in view.subviews {
            if let found = activeTextView(in: subview) { return found }
        }
        return nil
    }

    private func sequence(_ db: AppDatabase) throws -> Int64 {
        try db.writer.read { try XCTUnwrap(Int64.fetchOne($0, sql: "SELECT value FROM writeCounter")) }
    }

    private func makeModel(_ db: AppDatabase) -> AppModel {
        AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)),
                  timeZone: .gmt, now: { self.now })
    }

    private func sendClick(in window: NSWindow, at windowPoint: NSPoint) throws {
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: windowPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: windowPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
    }

    private func sendEsc(in window: NSWindow, editor: NSTextView) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        if window.firstResponder === editor { NSApp.sendEvent(event) }
        if window.firstResponder === editor { editor.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
    }

    private func inkAndColor(in host: NSView, crop: CGRect, scheme: ColorScheme) throws -> (rect: CGRect, sample: NSColor) {
        let scale = 2
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale,
            pixelsHigh: Int(host.bounds.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let minCol = max(0, Int(crop.minX) * scale), maxCol = min(bitmap.pixelsWide, Int(crop.maxX) * scale)
        let minRow = max(0, Int(crop.minY) * scale), maxRow = min(bitmap.pixelsHigh, Int(crop.maxY) * scale)
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        var peakColor: NSColor?
        var bestContrast: CGFloat = -1
        for y in minRow..<maxRow {
            for x in minCol..<maxCol {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let low = min(c.redComponent, c.greenComponent, c.blueComponent)
                let high = max(c.redComponent, c.greenComponent, c.blueComponent)
                let neutral = high - low < 0.08 && c.alphaComponent > 0.9
                let isText = scheme == .dark ? low > 0.45 : high < 0.55
                if neutral && isText {
                    minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
                    let contrast = scheme == .dark ? low : (1 - high)
                    if contrast > bestContrast { bestContrast = contrast; peakColor = c }
                }
            }
        }
        XCTAssertGreaterThan(maxX, minX, "Expected visible text ink in crop \(crop) for \(scheme)")
        let rect = CGRect(x: CGFloat(minX) / CGFloat(scale), y: CGFloat(minY) / CGFloat(scale),
                          width: CGFloat(maxX - minX + 1) / CGFloat(scale), height: CGFloat(maxY - minY + 1) / CGFloat(scale))
        return (rect, try XCTUnwrap(peakColor))
    }

    // MARK: Test 1 — Click on first and second line of a two-line title places caret at clicked point even after pointer moves

    func testClickInFirstAndSecondLineOfTwoLineTitlePlacesCaretEvenIfPointerMoves() async throws {
        var clickClock: TimeInterval = 1_000
        DSEditClickPoint.now = { clickClock }
        let twoLineTitle = "Планирование квартального релиза команды и обсуждение архитектуры"
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t1", name: twoLineTitle, start: now, duration: 60), transcript: "Body"))
        let model = makeModel(db)
        model.selectedID = note.id

        for lineIndex in [0, 1] {
            var titleFrame = CGRect.zero
            let view = NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
                .frame(width: 460, alignment: .topLeading)
                .padding(20)
                .overlayPreferenceValue(DSShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { if let anchor = anchors["note-title"] { titleFrame = proxy[anchor] } }()
                        Color.clear
                    }
                }
                .environment(\.dsMeasureToolbarGlyphs, true)
            let (window, host) = mount(view, width: 520, height: 340)
            await waitForStableFrame(host, "two-line title layout", read: { titleFrame }) {
                $0.width > 0 && $0.height > DSType.docTitle.lineHeight * 1.5
            }
            XCTAssertGreaterThan(titleFrame.height, DSType.docTitle.lineHeight * 1.5, "Title must wrap to at least 2 lines")

            let localY = titleFrame.minY + (CGFloat(lineIndex) + 0.5) * DSType.docTitle.lineHeight
            let localX = titleFrame.minX + 110
            let windowPoint = NSPoint(x: localX, y: host.bounds.height - localY)
            try sendClick(in: window, at: windowPoint)
            // Move pointer elsewhere before async focus runs.
            let movedAway = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 500, y: 10), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 3, clickCount: 0, pressure: 0))
            NSApp.sendEvent(movedAway)
            let editor = try await waitForFocusedEditor(in: window, host: host, "title rename editor to focus")

            XCTAssertEqual(model.renamingNoteID, note.id, "Click must enter rename mode")
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
            layout.ensureLayout(for: container)
            let expectedIndex = editor.characterIndexForInsertion(at: editor.convert(windowPoint, from: nil))
            let caret = editor.selectedRange().location
            XCTAssertEqual(caret, expectedIndex, "Line \(lineIndex): caret must match exact clicked character index")
            var lineZeroRange = NSRange(location: 0, length: 0)
            _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &lineZeroRange)
            let lineZeroEnd = layout.characterRange(forGlyphRange: lineZeroRange, actualGlyphRange: nil).upperBound
            if lineIndex == 0 {
                XCTAssertGreaterThan(caret, 0)
                XCTAssertLessThan(caret, lineZeroEnd, "Line 0 click must land inside the first line")
            } else {
                XCTAssertGreaterThan(caret, lineZeroEnd, "Line 1 click must land inside the second line")
                XCTAssertLessThan(caret, (editor.string as NSString).length)
            }
            model.cancelTitleEditing()
            await waitUntil(host, "title rename editor to close") {
                model.renamingNoteID == nil && self.activeTextView(in: host) == nil
            }
            clickClock += 1
        }
    }

    func testExpiredClickPointIsDiscardedAndPlacesCaretAtEnd() async throws {
        var clickClock: TimeInterval = 2_000
        DSEditClickPoint.now = { clickClock }
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t1-expired", name: "Планирование квартального релиза", start: now, duration: 60), transcript: "Body"))
        let model = makeModel(db)
        model.selectedID = note.id

        var titleFrame = CGRect.zero
        let view = NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
            .frame(width: 460, alignment: .topLeading)
            .padding(20)
            .overlayPreferenceValue(DSShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { if let anchor = anchors["note-title"] { titleFrame = proxy[anchor] } }()
                    Color.clear
                }
            }
            .environment(\.dsMeasureToolbarGlyphs, true)
        let (window, host) = mount(view, width: 520, height: 340)
        await waitForStableFrame(host, "title frame measurement", read: { titleFrame })

        // 1. Stale active click (>= 0.25 s before promoteActiveClick) is discarded.
        let clickPoint = NSPoint(x: titleFrame.minX + 40, y: host.bounds.height - (titleFrame.minY + 12))
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 10, clickCount: 1, pressure: 1))
        NSApp.sendEvent(down)
        clickClock += 0.25
        DSEditClickPoint.promoteActiveClick()
        XCTAssertNil(DSEditClickPoint.consume(for: window), "Click older than 0.25 s must not be promoted")

        // 2. Promoted click older than 0.5 s before consume is discarded, so caret lands at the end.
        let freshDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 11, clickCount: 1, pressure: 1))
        NSApp.sendEvent(freshDown)
        clickClock += 0.1
        DSEditClickPoint.promoteActiveClick()
        clickClock += 0.4
        model.beginRenaming()
        let editor = try await waitForFocusedEditor(in: window, host: host, "expired click rename editor to focus")
        XCTAssertEqual(editor.selectedRange().location, (editor.string as NSString).length,
                       "Click older than 0.5 s must be discarded so caret falls back to the end")
        model.cancelTitleEditing()
        await waitUntil(host, "expired click rename editor to close") {
            model.renamingNoteID == nil && self.activeTextView(in: host) == nil
        }
    }

    // MARK: Test 2 — Starting from keyboard while pointer rests over text places caret at the end

    func testKeyboardStartWithPointerOverTextPlacesCaretAtEnd() async throws {
        final class HoveringWindow: NSWindow {
            var fakeMouseInWindow = NSPoint.zero
            override var mouseLocationOutsideOfEventStream: NSPoint { fakeMouseInWindow }
        }
        _ = NSApplication.shared
        TextRendering.configure()
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t2", name: "Планирование квартального релиза", start: now, duration: 60), transcript: "Body"))
        let model = makeModel(db)
        model.selectedID = note.id

        var titleFrame = CGRect.zero
        let view = NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote))
            .frame(width: 460, alignment: .topLeading).padding(20)
            .overlayPreferenceValue(DSShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { if let anchor = anchors["note-title"] { titleFrame = proxy[anchor] } }()
                    Color.clear
                }
            }.environment(\.dsMeasureToolbarGlyphs, true)
        let host = NSHostingView(rootView: view.environment(\.dsNativeControls, true))
        let window = HoveringWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 340)
        windows.append(window)
        await waitForStableFrame(host, "title frame measurement", read: { titleFrame })

        // Park the pointer directly over the first few characters of the title.
        window.fakeMouseInWindow = NSPoint(x: titleFrame.minX + 40, y: host.bounds.height - (titleFrame.minY + 12))
        // Start editing via keyboard shortcut / menu path (no click on the trigger).
        model.beginRenaming()
        let editor = try await waitForFocusedEditor(in: window, host: host, "keyboard rename editor to focus")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange().location, (editor.string as NSString).length,
                       "Keyboard/menu start must place caret at the end even when the pointer sits over the text")
    }

    // MARK: Test 3 — Two-line title and description keep height, glyph frame (<= 1 pt) and color in both themes

    func testTwoLineTitleAndDescriptionMatchRestingGeometryAndColorInBothThemes() async throws {
        let longTitle = "Обсуждение плана квартального релиза и архитектуры сервиса"
        let longDescription = "Подробное описание встречи с разбором задач, сроков и ответственных по каждому направлению"

        for scheme in [ColorScheme.light, .dark] {
            var restFrames: [String: CGRect] = [:]
            let restingHeader = DSNoteHeader(title: longTitle, date: "Nov 10 · 14:00", description: longDescription)
                .frame(width: 440, alignment: .topLeading).padding(20).background(DSColor.bgMain.color)
                .overlayPreferenceValue(DSShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { restFrames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }.environment(\.dsMeasureToolbarGlyphs, true)
            let (_, restHost) = mount(restingHeader, width: 480, height: 340, scheme: scheme, retina: true)
            await waitForStableFrame(restHost, "resting title frame", read: { restFrames["note-title"] ?? .zero }) {
                $0.width > 0 && $0.height > DSType.docTitle.lineHeight * 1.5
            }
            await waitForStableFrame(restHost, "resting description frame", read: { restFrames["note-description"] ?? .zero }) {
                $0.width > 0 && $0.height > DSType.body.lineHeight * 1.5
            }
            restHost.displayIfNeeded()
            let restTitleFrame = try XCTUnwrap(restFrames["note-title"])
            let restDescFrame = try XCTUnwrap(restFrames["note-description"])
            XCTAssertGreaterThan(restTitleFrame.height, DSType.docTitle.lineHeight * 1.5, "Title must be 2+ lines")
            XCTAssertGreaterThan(restDescFrame.height, DSType.body.lineHeight * 1.5, "Description must be 2+ lines")
            let restTitleInk = try inkAndColor(in: restHost, crop: restTitleFrame, scheme: scheme)
            let restDescInk = try inkAndColor(in: restHost, crop: restDescFrame, scheme: scheme)

            // Title editing
            var editTitleFrames: [String: CGRect] = [:]
            let titleHeader = DSNoteHeader(title: longTitle, date: "Nov 10 · 14:00", description: longDescription,
                                             renaming: true, titleDraft: .constant(longTitle))
                .frame(width: 440, alignment: .topLeading).padding(20).background(DSColor.bgMain.color)
                .overlayPreferenceValue(DSShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { editTitleFrames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }.environment(\.dsMeasureToolbarGlyphs, true)
            let (editTitleWindow, editTitleHost) = mount(titleHeader, width: 480, height: 340, scheme: scheme, retina: true)
            _ = try await waitForFocusedEditor(in: editTitleWindow, host: editTitleHost, "editing title editor to focus")
            await waitForStableFrame(editTitleHost, "editing title frame", read: { editTitleFrames["note-title"] ?? .zero })
            editTitleHost.displayIfNeeded()
            let editTitleFrame = try XCTUnwrap(editTitleFrames["note-title"])
            XCTAssertEqual(editTitleFrame.height, restTitleFrame.height, accuracy: 1, "Title height: \(scheme)")
            let editTitleInk = try inkAndColor(in: editTitleHost, crop: editTitleFrame, scheme: scheme)
            XCTAssertEqual(editTitleInk.rect.minX, restTitleInk.rect.minX, accuracy: 1, "Title minX: \(scheme)")
            XCTAssertEqual(editTitleInk.rect.minY, restTitleInk.rect.minY, accuracy: 1, "Title minY: \(scheme)")
            XCTAssertEqual(editTitleInk.rect.width, restTitleInk.rect.width, accuracy: 1, "Title width: \(scheme)")
            XCTAssertEqual(editTitleInk.rect.height, restTitleInk.rect.height, accuracy: 1, "Title ink height: \(scheme)")
            XCTAssertEqual(editTitleInk.sample.redComponent, restTitleInk.sample.redComponent, accuracy: 0.05, "Title color R: \(scheme)")
            XCTAssertEqual(editTitleInk.sample.greenComponent, restTitleInk.sample.greenComponent, accuracy: 0.05, "Title color G: \(scheme)")
            XCTAssertEqual(editTitleInk.sample.blueComponent, restTitleInk.sample.blueComponent, accuracy: 0.05, "Title color B: \(scheme)")

            // Description editing
            var editDescFrames: [String: CGRect] = [:]
            let descHeader = DSNoteHeader(title: longTitle, date: "Nov 10 · 14:00", description: longDescription,
                                            editingDescription: true, descriptionDraft: .constant(longDescription))
                .frame(width: 440, alignment: .topLeading).padding(20).background(DSColor.bgMain.color)
                .overlayPreferenceValue(DSShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { editDescFrames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }.environment(\.dsMeasureToolbarGlyphs, true)
            let (editDescWindow, editDescHost) = mount(descHeader, width: 480, height: 340, scheme: scheme, retina: true)
            _ = try await waitForFocusedEditor(in: editDescWindow, host: editDescHost, "editing description editor to focus")
            await waitForStableFrame(editDescHost, "editing description frame", read: { editDescFrames["note-description"] ?? .zero })
            editDescHost.displayIfNeeded()
            let editDescFrame = try XCTUnwrap(editDescFrames["note-description"])
            XCTAssertEqual(editDescFrame.height, restDescFrame.height, accuracy: 1, "Description height: \(scheme)")
            let editDescInk = try inkAndColor(in: editDescHost, crop: editDescFrame, scheme: scheme)
            XCTAssertEqual(editDescInk.rect.minX, restDescInk.rect.minX, accuracy: 1, "Description minX: \(scheme)")
            XCTAssertEqual(editDescInk.rect.minY, restDescInk.rect.minY, accuracy: 1, "Description minY: \(scheme)")
            XCTAssertEqual(editDescInk.rect.width, restDescInk.rect.width, accuracy: 1, "Description width: \(scheme)")
            XCTAssertEqual(editDescInk.rect.height, restDescInk.rect.height, accuracy: 1, "Description ink height: \(scheme)")
            XCTAssertEqual(editDescInk.sample.redComponent, restDescInk.sample.redComponent, accuracy: 0.05, "Description color R: \(scheme)")
            XCTAssertEqual(editDescInk.sample.greenComponent, restDescInk.sample.greenComponent, accuracy: 0.05, "Description color G: \(scheme)")
            XCTAssertEqual(editDescInk.sample.blueComponent, restDescInk.sample.blueComponent, accuracy: 0.05, "Description color B: \(scheme)")
        }
    }

    // MARK: Test 4 — Esc cancels without writing in meeting title, meeting description, and document title (including after failure)

    func testEscapeCancelsWithoutWritingForNoteTitleDescriptionAndDocumentTitle() async throws {
        // 1. Note title (ordinary + after failed save)
        for afterFailure in [false, true] {
            let db = try AppDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "esc-title-\(afterFailure)", name: "Initial title", start: now, duration: 60), transcript: "Body"))
            if afterFailure {
                try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_esc_title BEFORE INSERT ON noteTitles BEGIN SELECT RAISE(ABORT, 'refused'); END") }
            }
            let model = makeModel(db)
            model.selectedID = note.id
            let (window, host) = mount(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote)), width: 700, height: 320)
            let before = try sequence(db)
            model.beginRenaming()
            let editor = try await waitForFocusedEditor(in: window, host: host, "note title editor to focus")
            editor.insertText("Changed title", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            if afterFailure {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                await waitUntil(host, "note title save refusal") {
                    model.renameError != nil && window.firstResponder === editor
                }
                XCTAssertNotNil(model.renameError)
                XCTAssertEqual(model.renamingNoteID, note.id)
            }
            try sendEsc(in: window, editor: editor)
            await waitUntil(host, "note title Esc cancel") {
                model.renamingNoteID == nil && self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)
            XCTAssertNil(model.renamingNoteID, "Esc must end note title editing")
            XCTAssertNil(model.renameError)
            XCTAssertEqual(try sequence(db), before, "Esc on note title must not write to DB")
            XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString).title, "Initial title")
        }

        // 2. Note description (ordinary + after failed save)
        for afterFailure in [false, true] {
            let db = try AppDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "esc-desc-\(afterFailure)", name: "Title", start: now, duration: 60), transcript: "Body"))
            try db.updateCard(note.id, description: "Initial desc")
            if afterFailure {
                try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_esc_desc BEFORE UPDATE OF description ON noteProfiles BEGIN SELECT RAISE(ABORT, 'refused'); END") }
            }
            let model = makeModel(db)
            model.selectedID = note.id
            let (window, host) = mount(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote)), width: 700, height: 320)
            let before = try sequence(db)
            model.beginDescriptionEditing()
            let editor = try await waitForFocusedEditor(in: window, host: host, "note description editor to focus")
            editor.insertText("Changed desc", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            if afterFailure {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                await waitUntil(host, "note description save refusal") {
                    model.descriptionError != nil && window.firstResponder === editor
                }
                XCTAssertNotNil(model.descriptionError)
                XCTAssertEqual(model.editingDescriptionID, note.id)
            }
            try sendEsc(in: window, editor: editor)
            await waitUntil(host, "note description Esc cancel") {
                model.editingDescriptionID == nil && self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)
            XCTAssertNil(model.editingDescriptionID, "Esc must end note description editing")
            XCTAssertNil(model.descriptionError)
            XCTAssertEqual(try sequence(db), before, "Esc on note description must not write to DB")
            XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString).description, "Initial desc")
        }

        // 3. Document title (ordinary + after failed save)
        for afterFailure in [false, true] {
            let db = try AppDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "esc-doc-\(afterFailure)", name: "Meeting", start: now, duration: 60), transcript: "Body"))
            let document = try db.createDocument(meeting: note.id.uuidString, title: "Initial doc")
            if afterFailure {
                try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_esc_doc BEFORE UPDATE OF title ON documents BEGIN SELECT RAISE(ABORT, 'refused'); END") }
            }
            let model = makeModel(db)
            model.selectedID = note.id
            model.openDocument(document.id)
            let (window, host) = mount(DocumentScreen(model: model, id: document.id), width: 700, height: 320)
            await flushMainQueue(host)
            model.beginDocumentRenaming()
            let editor = try await waitForFocusedEditor(in: window, host: host, "document title editor to focus")
            editor.insertText("Changed doc", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            if afterFailure {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                await waitUntil(host, "document title save refusal") {
                    model.documentError != nil && window.firstResponder === editor
                }
                XCTAssertNotNil(model.documentError)
                XCTAssertEqual(model.renamingDocumentID, document.id)
            }
            try sendEsc(in: window, editor: editor)
            await waitUntil(host, "document title Esc cancel") {
                model.renamingDocumentID == nil && self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)
            XCTAssertNil(model.renamingDocumentID, "Esc must end document title editing")
            XCTAssertNil(model.documentError)
            XCTAssertEqual(try db.document(document.id)?.title, "Initial doc", "Esc on document title must not write to DB")
        }
    }

    // MARK: Test 5 — Tab and Shift-Tab save in single-line and multi-line editors without inserting a tab

    func testTabAndShiftTabSaveInSingleAndMultilineWithoutInsertingTab() async throws {
        for multiline in [false, true] {
            for shift in [false, true] {
                var draft = "Text"
                var commits = 0, cancels = 0
                let editorView = DSInPlaceTextEditor(
                    text: Binding(get: { draft }, set: { draft = $0 }),
                    style: multiline ? DSType.docBody : DSType.docTitle,
                    color: .textPrimary,
                    placeholder: "Title",
                    multiline: multiline,
                    limit: 200,
                    tryCommit: { _, _ in commits += 1; return true },
                    cancel: { cancels += 1 }
                ).frame(width: 400).padding(20)
                let (window, host) = mount(editorView, width: 460, height: 160)
                let editor = try await waitForFocusedEditor(in: window, host: host, "in-place editor to focus")
                XCTAssertTrue(window.firstResponder === editor)

                let tabEvent = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: shift ? "\u{19}" : "\t",
                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
                ))
                NSApp.sendEvent(tabEvent)
                await waitUntil(host, "Tab commit callback") { commits == 1 }

                XCTAssertEqual(commits, 1, "Tab(shift=\(shift), multiline=\(multiline)) must commit")
                XCTAssertEqual(cancels, 0)
                XCTAssertFalse(draft.contains("\t"), "Tab must not be inserted into text")
                XCTAssertEqual(draft, "Text")
            }
        }
    }

    // MARK: Test 6 — Refused save, then fix and Return in the same field succeeds

    func testRefusedSaveThenFixAndReturnInSameFieldSucceeds() async throws {
        // 1. Meeting title via AppModel + NoteScreen
        do {
            let db = try AppDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t6-note", name: "Original", start: now, duration: 60), transcript: "Body"))
            try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_t6 BEFORE INSERT ON noteTitles BEGIN SELECT RAISE(ABORT, 'refused'); END") }
            let model = makeModel(db)
            model.selectedID = note.id
            let (window, host) = mount(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote)), width: 700, height: 320)
            model.beginRenaming()
            let editor = try await waitForFocusedEditor(in: window, host: host, "note title editor to focus")
            editor.insertText("First try", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "refused note title error") {
                model.renameError != nil && window.firstResponder === editor
            }

            XCTAssertNotNil(model.renameError)
            XCTAssertEqual(model.renamingNoteID, note.id)
            XCTAssertTrue(activeTextView(in: host) === editor, "Must remain the exact same field instance")
            XCTAssertTrue(window.firstResponder === editor, "Refused Return must keep focus in the field")

            try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_t6") }
            editor.insertText("Fixed title", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "fixed note title save") {
                model.renamingNoteID == nil && self.activeTextView(in: host) == nil
            }

            XCTAssertNil(model.renameError)
            XCTAssertNil(model.renamingNoteID)
            XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString).title, "Fixed title")
        }

        // 2. Company name refusal (duplicate company name), then fix and Return in the same field
        do {
            let db = try AppDatabase(url: nil)
            let existing = try db.createCompany(name: "Taken Co")
            let target = try db.createCompany(name: "Target Co")
            _ = existing
            let people = PeopleModel(store: DatabasePeopleStore(database: db), timeZone: .gmt, now: { self.now })
            let companies = CompaniesModel(store: DatabaseCompaniesStore(database: db), people: people, timeZone: .gmt, now: { self.now })
            await waitForCondition("target company to load") { companies.company(target.id) != nil }

            struct Wrapper: View {
                @Bindable var companies: CompaniesModel
                let id: UUID
                var body: some View {
                    if let c = companies.company(id) {
                        CompanyColumn(companies: companies, company: c, openMeeting: { _ in }).frame(width: 500)
                    }
                }
            }
            var nameFrame = CGRect.zero
            let (window, host) = mount(
                Wrapper(companies: companies, id: target.id)
                    .padding(20)
                    .overlayPreferenceValue(DSShellBounds.self) { anchors in
                        GeometryReader { proxy in
                            let _ = { if let a = anchors["company-name"] { nameFrame = proxy[a] } }()
                            Color.clear
                        }
                    }.environment(\.dsMeasureToolbarGlyphs, true),
                width: 560, height: 340
            )
            await waitForStableFrame(host, "company name frame", read: { nameFrame })
            try sendClick(in: window, at: NSPoint(x: nameFrame.midX, y: host.bounds.height - nameFrame.midY))
            let editor = try await waitForFocusedEditor(in: window, host: host, "company name editor to focus")
            editor.insertText("Taken Co", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "duplicate company refusal") {
                companies.editError != nil && window.firstResponder === editor
            }

            XCTAssertNotNil(companies.editError, "Duplicate company name must be refused")
            XCTAssertTrue(activeTextView(in: host) === editor, "Company field must stay open on refusal")
            XCTAssertTrue(window.firstResponder === editor, "Company field must stay focused on refusal")

            editor.insertText("Unique Co", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "unique company save") {
                companies.editError == nil && self.activeTextView(in: host) == nil
            }

            XCTAssertNil(companies.editError)
            XCTAssertNil(activeTextView(in: host))
            XCTAssertEqual(try db.company(target.id)?.name, "Unique Co")
        }

        // 3. Space description conflict: second Return without changing text overwrites agent update
        do {
            let db = try AppDatabase(url: nil)
            let space = try db.createSpace(name: "Core", description: "Old desc")
            let people = PeopleModel(store: DatabasePeopleStore(database: db), timeZone: .gmt, now: { self.now })
            let spaces = SpacesModel(store: DatabaseSpacesStore(database: db), people: people, timeZone: .gmt, now: { self.now })
            await waitForCondition("space to load") { spaces.space(space.id) != nil }

            struct SpaceHost: View {
                @Bindable var spaces: SpacesModel
                let id: UUID
                var body: some View {
                    if let s = spaces.space(id) { SpaceColumn(spaces: spaces, space: s, openMeeting: { _ in }).frame(width: 500) }
                }
            }
            var descFrame = CGRect.zero
            let (window, host) = mount(
                SpaceHost(spaces: spaces, id: space.id).padding(20)
                    .overlayPreferenceValue(DSShellBounds.self) { anchors in
                        GeometryReader { proxy in
                            let _ = { if let a = anchors["space-description"] { descFrame = proxy[a] } }()
                            Color.clear
                        }
                    }.environment(\.dsMeasureToolbarGlyphs, true),
                width: 560, height: 340
            )
            await waitForStableFrame(host, "space description frame", read: { descFrame })
            try sendClick(in: window, at: NSPoint(x: descFrame.midX, y: host.bounds.height - descFrame.midY))
            let editor = try await waitForFocusedEditor(in: window, host: host, "space description editor to focus")
            editor.insertText("Owner desc", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            // Agent writes a newer version before the owner presses Return.
            _ = try db.updateSpace(space.id, SpaceChanges(description: "Agent desc"))
            await waitForCondition("agent space description update") { spaces.space(space.id)?.description == "Agent desc" }

            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "space description conflict error") {
                spaces.error(for: .space(space.id)) != nil && window.firstResponder === editor
            }
            XCTAssertNotNil(spaces.error(for: .space(space.id)), "First Return must report agent conflict")
            XCTAssertTrue(activeTextView(in: host) === editor, "Field must stay open on conflict")
            XCTAssertEqual(try db.space(space.id)?.description, "Agent desc")

            // Second Return without changing text confirms overwriting the agent's newer version.
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "space description overwrite save") {
                spaces.error(for: .space(space.id)) == nil && self.activeTextView(in: host) == nil
            }
            XCTAssertNil(spaces.error(for: .space(space.id)))
            XCTAssertNil(activeTextView(in: host))
            XCTAssertEqual(try db.space(space.id)?.description, "Owner desc")
        }

        // 4. Document title refused on blur must not be retried when closing the document
        do {
            let db = try AppDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t6-doc-close", name: "Meeting", start: now, duration: 60), transcript: "Body"))
            let document = try db.createDocument(meeting: note.id.uuidString, title: "Original doc")
            try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_doc_close BEFORE UPDATE OF title ON documents BEGIN SELECT RAISE(ABORT, 'refused'); END") }
            let model = makeModel(db)
            model.selectedID = note.id
            model.openDocument(document.id)
            let (window, host) = mount(DocumentScreen(model: model, id: document.id), width: 700, height: 320)
            await flushMainQueue(host)
            model.beginDocumentRenaming()
            let editor = try await waitForFocusedEditor(in: window, host: host, "document title editor to focus")
            editor.insertText("Refused doc", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            window.makeFirstResponder(nil)
            await waitUntil(host, "refused document title error on blur") {
                model.documentError != nil
            }
            XCTAssertNotNil(model.documentError)
            XCTAssertEqual(model.renamingDocumentID, document.id)

            // Database recovers, then owner navigates back via breadcrumb without retrying the refused title.
            try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_doc_close") }
            model.closeDocument()
            await waitUntil(host, "document title editor to unmount on close") {
                self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)
            XCTAssertEqual(try db.document(document.id)?.title, "Original doc", "Closing document must not retry an already-refused title")
        }
    }

    // MARK: Test 7 — Fast transition from title to description and from record A to record B keeps each text on its own card

    func testFastTransitionBetweenFieldsAndRecordsWritesEachTextToItsOwnCard() async throws {
        // 7a: Note title -> immediately description on the same note, then Note A -> Note B
        do {
            let db = try AppDatabase(url: nil)
            let a = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t7-a", name: "Note A", start: now, duration: 60), transcript: "A"))
            let b = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t7-b", name: "Note B", start: now.addingTimeInterval(3600), duration: 60), transcript: "B"))
            let model = makeModel(db)
            model.selectedID = a.id

            struct NoteHost: View {
                @Bindable var model: AppModel
                var body: some View {
                    if let note = model.selectedNote { NoteScreen(model: model, note: note).id(note.id) }
                }
            }
            let (window, host) = mount(NoteHost(model: model), width: 700, height: 340)
            model.beginRenaming()
            let titleEditor = try await waitForFocusedEditor(in: window, host: host, "note A title editor to focus")
            titleEditor.insertText("Renamed A", replacementRange: NSRange(location: 0, length: (titleEditor.string as NSString).length))
            // Trigger delayed blur completion AND immediately start editing description before async runs!
            window.makeFirstResponder(nil)
            model.beginDescriptionEditing()
            let descEditor = try await waitForFocusedEditor(in: window, host: host, not: titleEditor, "note A description editor to focus")

            XCTAssertEqual(model.editingDescriptionID, a.id, "Late title completion must not close description editor")
            descEditor.insertText("Description A", replacementRange: NSRange(location: 0, length: (descEditor.string as NSString).length))
            // Trigger delayed blur completion AND immediately switch to Note B and begin renaming B!
            window.makeFirstResponder(nil)
            model.selectedID = b.id
            model.beginRenaming()
            let titleBEditor = try await waitForFocusedEditor(in: window, host: host, not: descEditor, "note B title editor to focus")

            XCTAssertEqual(model.renamingNoteID, b.id, "Late Note A completion must not close Note B editor")
            titleBEditor.insertText("Renamed B", replacementRange: NSRange(location: 0, length: (titleBEditor.string as NSString).length))
            titleBEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil(host, "note B title save") {
                model.renamingNoteID == nil && self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)

            let cardA = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(a.id.uuidString)
            let cardB = try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(b.id.uuidString)
            XCTAssertEqual(cardA.title, "Renamed A")
            XCTAssertEqual(cardA.description, "Description A")
            XCTAssertEqual(cardB.title, "Renamed B")
            XCTAssertNil(cardB.description)
        }

        // 7b: Person A name -> Person A about -> switch to Person B
        do {
            let db = try AppDatabase(url: nil)
            let pa = try db.savePerson(email: "alice@example.test", PersonChanges(name: "Alice")).person
            let pb = try db.savePerson(email: "bob@example.test", PersonChanges(name: "Bob")).person
            let people = PeopleModel(store: DatabasePeopleStore(database: db), timeZone: .gmt, now: { self.now })
            await waitForCondition("people A and B to load") {
                people.store.person(id: pa.id) != nil && people.store.person(id: pb.id) != nil
            }
            people.open(pa.id)

            struct PersonHost: View {
                @Bindable var people: PeopleModel
                var body: some View {
                    if let p = people.selectedPerson {
                        PersonColumn(people: people, person: p, openMeeting: { _ in }).frame(width: 500).id(p.id)
                    }
                }
            }
            var frames: [String: CGRect] = [:]
            let (window, host) = mount(
                PersonHost(people: people).padding(20)
                    .overlayPreferenceValue(DSShellBounds.self) { anchors in
                        GeometryReader { proxy in
                            let _ = { frames = anchors.mapValues { proxy[$0] } }()
                            Color.clear
                        }
                    }.environment(\.dsMeasureToolbarGlyphs, true),
                width: 560, height: 340
            )
            await waitForStableFrame(host, "person name frame", read: { frames["person-name"] ?? .zero })
            await waitForStableFrame(host, "person about frame", read: { frames["person-about"] ?? .zero })
            let nameFrame = try XCTUnwrap(frames["person-name"])
            let aboutFrame = try XCTUnwrap(frames["person-about"])
            try sendClick(in: window, at: NSPoint(x: nameFrame.midX, y: host.bounds.height - nameFrame.midY))
            let nameEditor = try await waitForFocusedEditor(in: window, host: host, "person A name editor to focus")
            nameEditor.insertText("Alice Updated", replacementRange: NSRange(location: 0, length: (nameEditor.string as NSString).length))
            // Click directly onto about while name is still open!
            try sendClick(in: window, at: NSPoint(x: aboutFrame.midX, y: host.bounds.height - aboutFrame.midY))
            let aboutEditor = try await waitForFocusedEditor(in: window, host: host, not: nameEditor, "person A about editor to focus")
            aboutEditor.insertText("Alice Bio", replacementRange: NSRange(location: 0, length: (aboutEditor.string as NSString).length))
            // Immediately switch to Person B without pressing Return first!
            people.open(pb.id)
            await waitUntil(host, "person A editor to dismantle on switch") {
                self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)

            XCTAssertEqual(try db.person(pa.id)?.name, "Alice Updated")
            XCTAssertEqual(try db.person(pa.id)?.about, "Alice Bio")
            XCTAssertEqual(try db.person(pb.id)?.name, "Bob")
            XCTAssertEqual(try db.person(pb.id)?.about, "")
        }
    }

    // MARK: Test 8 — Imported title longer than 200 characters: enter and leave without changes writes nothing

    func testLongImportedTitleOver200CharsDoesNotWriteOrTruncateOnEnterAndLeave() async throws {
        let original = String(repeating: "Long title ", count: 25) // 275 chars
        XCTAssertGreaterThan(original.count, CardTextLimit.maximum)
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "t8-long", name: original, start: now, duration: 60), transcript: "Body"))
        let model = makeModel(db)
        model.selectedID = note.id
        let (window, host) = mount(NoteScreen(model: model, note: try XCTUnwrap(model.selectedNote)), width: 700, height: 320)
        let before = try sequence(db)

        for useReturn in [true, false] {
            model.beginRenaming()
            let editor = try await waitForFocusedEditor(in: window, host: host, "long title editor to focus")
            XCTAssertEqual(editor.string, original, "Editor must not truncate imported title on entry")
            if useReturn {
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            } else {
                window.makeFirstResponder(nil)
            }
            await waitUntil(host, "long title editor to close") {
                model.renamingNoteID == nil && self.activeTextView(in: host) == nil
            }
            await flushMainQueue(host)
            XCTAssertNil(model.renamingNoteID)
            XCTAssertEqual(try sequence(db), before, "Entering and leaving untouched long title must not write")
            XCTAssertEqual(try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(note.id.uuidString).title, original)
        }

        // Selecting all 275 chars and pasting 220 chars (> 200) must be rejected and keep the 275-char original.
        model.beginRenaming()
        let editor = try await waitForFocusedEditor(in: window, host: host, "long title editor to reopen")
        editor.insertText(String(repeating: "x", count: 220), replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        await flushMainQueue(host)
        XCTAssertEqual(editor.string, original, "Pasting >200 chars over an even longer imported title must be rejected")
        XCTAssertEqual(model.titleDraft, original)
        model.cancelTitleEditing()
    }
}
