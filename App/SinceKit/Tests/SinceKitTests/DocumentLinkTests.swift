import XCTest
import SwiftUI
import AppKit
import ObjectiveC
@testable import MarkdownEngine
@testable import MeetKit

/// `[Title](meet://document/<uuid>)` links in a document, Notes and
/// Summary draws the link chip with the document's icon and opens the document
/// inside Meet. Clicks are real mouse events on the engine NSTextView of MeetView.
@MainActor final class DocumentLinkTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
    private let now = calendarDate("2026-11-10T12:00:00Z")

    /// AppKit keeps the last event: leave a neutral one, not this class's mouse-up,
    /// for later caret tests.
    override func tearDown() async throws {
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
            _ = NSApp.nextEvent(matching: .applicationDefined, until: .distantPast, inMode: .default, dequeue: true)
        }
        try await super.tearDown()
    }

    private struct Fixture {
        let db: MeetDatabase; let model: MeetModel; let note: MeetNote; let rates: UUID
        let prep: MeetDocument; let reflection: MeetDocument; let other: MeetDocument
    }
    /// Встреча Quarry (recording + event) has Prep (shared with Currency rates) and
    /// Reflection; Other lives only on Currency rates.
    private func fixture() async throws -> Fixture {
        let db = try MeetDatabase(url: nil)
        let start = calendarDate("2026-10-28T14:00:00Z")
        let event = meetingEvent("quarry", start, title: "Встреча Quarry")
        let ratesEvent = meetingEvent("rates", calendarDate("2026-10-30T10:00:00Z"), title: "Меню и напитки с Анной")
        try AgentSummaryTests().seed(db, event: event); try AgentSummaryTests().seed(db, event: ratesEvent)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "quarry", name: "Встреча Quarry", start: start, duration: 58 * 60), transcript: "t"))
        try await db.link(noteID: note.id, to: event)
        var prep = try db.createDocument(meeting: note.id.uuidString, title: "Prep: Встреча Quarry", icon: .lucide("file-text", color: .green))
        prep = try db.attachDocument(prep.id, toMeeting: ratesEvent.meetingID.uuidString)
        let other = try db.createDocument(meeting: ratesEvent.meetingID.uuidString, title: "Rates follow-up")
        let reflection = try db.createDocument(meeting: note.id.uuidString, title: "Reflection", body: """
        - Questions are in [Prep: Встреча Quarry](\(MeetDocumentLinks.url(for: prep.id).absoluteString)).
        - Follow-up in [Rates follow-up](\(MeetDocumentLinks.url(for: other.id).absoluteString)).
        """)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(start.addingTimeInterval(-86400)),
                              timeZone: .gmt, now: { self.now })
        model.selectedID = note.id
        return Fixture(db: db, model: model, note: note, rates: ratesEvent.meetingID, prep: prep, reflection: reflection, other: other)
    }

    private func mount(_ model: MeetModel, editorContaining text: String) async throws -> (NSWindow, NativeTextView) {
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let host = NSHostingView(rootView: MeetView(model: model).environment(\.meetNativeControls, false))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        return (window, try await waitForEditor(in: window, containing: text))
    }
    private func waitForEditor(in window: NSWindow, containing text: String) async throws -> NativeTextView {
        let host = try XCTUnwrap(window.contentView)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            if let editor = editors(host).first(where: { $0.string.contains(text) }) as? NativeTextView,
               let manager = editor.textLayoutManager {
                manager.ensureLayout(for: manager.documentRange)
                return editor
            }
        }
        XCTFail("No engine editor shows \(text)")
        throw XCTSkip("editor missing")
    }
    private func editors(_ root: NSView) -> [NSTextView] {
        var found: [NSTextView] = []
        if let text = root as? NSTextView, text.delegate is NativeTextViewCoordinator { found.append(text) }
        for view in root.subviews { found += editors(view) }
        return found
    }
    /// The middle of a chip label, in the editor's coordinates.
    private func point(of label: String, in editor: NSTextView) throws -> CGPoint {
        let range = (editor.string as NSString).range(of: label)
        XCTAssertNotEqual(range.location, NSNotFound, label)
        let middle = NSRange(location: range.location + range.length / 2, length: 1)
        let screen = editor.firstRect(forCharacterRange: middle, actualRange: nil)
        let local = editor.convert(try XCTUnwrap(editor.window).convertFromScreen(screen), from: nil)
        return CGPoint(x: local.midX, y: local.midY)
    }
    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, editor: NSTextView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: try XCTUnwrap(editor.window).windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
    }
    /// A stationary single click; AppKit's tracking loop consumes the posted mouse-up.
    private func click(_ label: String, in editor: NSTextView) throws {
        let point = try point(of: label, in: editor)
        NSApp.postEvent(try mouseEvent(.leftMouseUp, at: point, editor: editor), atStart: true)
        editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: point, editor: editor))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
            editor.mouseUp(with: up)
        }
    }
    /// The external-open boundary, without launching anything.
    private func captureWorkspaceOpens(_ action: () async throws -> Void) async throws -> [URL] {
        // AppKit's own link click and the engine fallback use either entry point.
        let method = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")))
        let configured = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:configuration:completionHandler:")))
        nonisolated(unsafe) var urls: [URL] = []
        let block: @convention(block) (NSWorkspace, NSURL) -> Bool = { _, url in urls.append(url as URL); return true }
        let configuredBlock: @convention(block) (NSWorkspace, NSURL, AnyObject?, AnyObject?) -> Void = { _, url, _, _ in urls.append(url as URL) }
        let replacement = imp_implementationWithBlock(block), configuredReplacement = imp_implementationWithBlock(configuredBlock)
        let original = method_setImplementation(method, replacement)
        let originalConfigured = method_setImplementation(configured, configuredReplacement)
        defer {
            method_setImplementation(method, original); imp_removeBlock(replacement)
            method_setImplementation(configured, originalConfigured); imp_removeBlock(configuredReplacement)
        }
        try await action()
        return urls
    }
    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: Format and icon

    func testLinkFormatParsesOnlyMeetDocumentURLs() throws {
        let id = UUID()
        XCTAssertEqual(MeetDocumentLinks.url(for: id).absoluteString, "meet://document/" + id.uuidString.lowercased())
        XCTAssertEqual(MeetDocumentLinks.documentID(MeetDocumentLinks.url(for: id)), id)
        XCTAssertEqual(MeetDocumentLinks.documentID(try XCTUnwrap(URL(string: "MEET://Document/" + id.uuidString))), id)
        for bad in ["https://document/\(id)", "meet://note/\(id)", "meet://document/\(id)/x", "meet://document/nope", "meet://document"] {
            XCTAssertNil(MeetDocumentLinks.documentID(try XCTUnwrap(URL(string: bad))), bad)
        }
        let links = MeetDocumentLinks()
        XCTAssertTrue(links.claims(try XCTUnwrap(URL(string: "meet://document/nope"))), "Every meet: link stays in Meet")
        XCTAssertFalse(links.claims(try XCTUnwrap(URL(string: "https://linear.app"))))
    }

    func testDocumentLinkChipShowsTheDocumentsIconAndRedrawsWhenItChanges() async throws {
        let links = MeetDocumentLinks()
        let id = UUID(), url = MeetDocumentLinks.url(for: id)
        let provider = MeetMarkdownLinkIcons(documents: links)
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let unknown = try XCTUnwrap(provider.image(for: url, data: nil, appearance: dark, scale: 2))
        links.update([id: .init(icon: "lucide:file-text", iconColor: "green")])
        let green = try XCTUnwrap(provider.image(for: url, data: nil, appearance: dark, scale: 2))
        XCTAssertEqual(green.size, NSSize(width: MeetSize.iconMd, height: MeetSize.iconMd))
        func dominant(_ image: NSImage) throws -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            var best: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            for x in 0..<bitmap.pixelsWide { for y in 0..<bitmap.pixelsHigh {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > best.3 else { continue }
                best = (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
            } }
            return (best.0, best.1, best.2)
        }
        let tint = try dominant(green)
        XCTAssertGreaterThan(tint.g, tint.r + 0.15, "A green document icon draws green")
        XCTAssertNotEqual(green.tiffRepresentation, unknown.tiffRepresentation, "An unknown document keeps the ordinary link icon")
        links.update([id: .init(icon: nil, iconColor: nil)])
        let gray = try dominant(try XCTUnwrap(provider.image(for: url, data: nil, appearance: dark, scale: 2)))
        XCTAssertEqual(gray.r, gray.g, accuracy: 0.05, "No icon is the gray document glyph")

        // The chip's load task redraws on icon changes and never looks up a favicon.
        let updates = UpdateCounter()
        let task = Task { await provider.load(for: url) { _ in updates.count += 1 } }
        try await Task.sleep(for: .milliseconds(30))
        links.update([id: .init(icon: "lucide:star", iconColor: "red")])
        links.update([:])
        try await settle { updates.count >= 2 }
        XCTAssertEqual(updates.count, 2)
        task.cancel()
    }
    @MainActor private final class UpdateCounter { var count = 0 }

    // MARK: Opening

    func testLinkInADocumentOpensTheTargetOnTheCurrentMeetingOrItsFirstMeeting() async throws {
        let f = try await fixture()
        f.model.openDocument(f.reflection.id)
        var (window, editor) = try await mount(f.model, editorContaining: "Questions are in")
        defer { window.close() }
        let source = editor.string
        let opens = try await captureWorkspaceOpens {
            try click("Встреча Quarry", in: editor)
            try await settle { f.model.documentPage?.id == f.prep.id }
        }
        XCTAssertTrue(opens.isEmpty, "In-app links never reach NSWorkspace")
        XCTAssertEqual(f.model.documentPage?.id, f.prep.id)
        XCTAssertEqual(f.model.documentPage?.context, f.note.id, "Prep is on the current meeting: the breadcrumb stays")
        XCTAssertEqual(try f.db.document(f.reflection.id)?.body.contains("](meet://document/\(f.prep.id.uuidString.lowercased()))"), true,
                       "The link stays plain markdown")
        XCTAssertTrue(source.contains("[Prep: Встреча Quarry](meet://document/"), "The editor keeps the markdown source")

        f.model.openDocument(f.reflection.id)
        editor = try await waitForEditor(in: window, containing: "Follow-up in")
        try click("follow-up", in: editor)
        try await settle { f.model.documentPage?.id == f.other.id }
        XCTAssertEqual(f.model.documentPage?.id, f.other.id)
        XCTAssertEqual(f.model.documentPage?.context, f.rates, "Not on the current meeting: its first meeting becomes the context")
        XCTAssertEqual(f.model.selectedID, f.rates)
    }

    func testLinkInNotesOpensTheDocumentAndADeletedDocumentOrExternalLinkDoesNot() async throws {
        let f = try await fixture()
        let doomed = try f.db.createDocument(meeting: f.note.id.uuidString, title: "Doomed")
        let notes = """
        Conclusions in [Reflection](\(MeetDocumentLinks.url(for: f.reflection.id).absoluteString)).
        Old [Doomed](\(MeetDocumentLinks.url(for: doomed.id).absoluteString)) and [Linear](https://linear.app/acme).
        """
        try XCTUnwrap(f.model.notesModel).setBody(notes, for: f.note.id)
        try f.db.deleteDocument(doomed.id)
        f.model.selectedTab = .notes
        let (window, editor) = try await mount(f.model, editorContaining: "Conclusions in")
        defer { window.close() }
        // A deleted document: an ordinary chip that does nothing.
        var opens = try await captureWorkspaceOpens {
            try click("Doomed", in: editor)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(opens.isEmpty); XCTAssertNil(f.model.documentPage)
        XCTAssertEqual(f.model.selectedID, f.note.id)
        // External links still open through NSWorkspace, as before.
        opens = try await captureWorkspaceOpens {
            try click("Linear", in: editor)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(opens, [try XCTUnwrap(URL(string: "https://linear.app/acme"))])
        XCTAssertNil(f.model.documentPage)

        opens = try await captureWorkspaceOpens {
            try click("Reflection", in: editor)
            try await settle { f.model.documentPage != nil }
        }
        XCTAssertTrue(opens.isEmpty)
        XCTAssertEqual(f.model.documentPage?.id, f.reflection.id)
        XCTAssertEqual(f.model.documentPage?.context, f.note.id)
        XCTAssertEqual(try f.model.notesModel?.body(for: f.note.id), notes, "Notes keep the markdown")
    }

    func testLinkInSummaryOpensTheDocumentOnItsFirstMeeting() async throws {
        let f = try await fixture()
        let summary = "## Next\n\nSee [Rates follow-up](\(MeetDocumentLinks.url(for: f.other.id).absoluteString)) before the call."
        try await f.db.setSummary(id: f.note.id, markdown: summary)
        f.model.selectedTab = .summary
        let (window, editor) = try await mount(f.model, editorContaining: "before the call")
        defer { window.close() }
        XCTAssertFalse(editor.isEditable)
        let opens = try await captureWorkspaceOpens {
            try click("follow-up", in: editor)
            try await settle { f.model.documentPage != nil }
        }
        XCTAssertTrue(opens.isEmpty)
        XCTAssertEqual(f.model.documentPage?.id, f.other.id)
        XCTAssertEqual(f.model.documentPage?.context, f.rates)
        XCTAssertEqual(try f.db.summary(f.note.id)?.body, summary)
    }

    // MARK: Agent write waiting for IME

    func testClickWhileAnAgentWriteWaitsForIMELeavesThePageAndTheAgentChangesNothing() async throws {
        let f = try await fixture()
        let app = AgentMeetingService(database: f.db, calendars: CalendarModel(source: MeetingTestSource([]),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dl-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        defer { socket.stop(); try? FileManager.default.removeItem(at: directory) }
        let server = MeetMCPServer(database: f.db, now: { self.now }, timeZone: .gmt, socketDirectory: directory)

        f.model.openDocument(f.reflection.id)
        let (window, editor) = try await mount(f.model, editorContaining: "Questions are in")
        defer { window.close() }
        window.makeFirstResponder(editor)
        let end = (editor.string as NSString).length
        editor.setSelectedRange(NSRange(location: end, length: 0))
        editor.insertText("\nOwner", replacementRange: editor.selectedRange())
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: editor.selectedRange().location, length: 0))
        let id = f.reflection.id.uuidString
        let pending = Task.detached { try server.call("save_document", ["id": id, "revision": 1, "content": "Agent text"]) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(editor.hasMarkedText(), "The agent waits for the composition")
        let opens = try await captureWorkspaceOpens {
            try click("Встреча Quarry", in: editor)
            try await settle { f.model.documentPage?.id == f.prep.id }
        }
        XCTAssertTrue(opens.isEmpty)
        XCTAssertEqual(f.model.documentPage?.id, f.prep.id, "The click leaves the page during the wait")
        do {
            _ = try await pending.value
            XCTFail("The agent write must refuse after the owner's text was saved on leaving")
        } catch {
            XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, "conflict", error.localizedDescription)
        }
        let stored = try XCTUnwrap(f.db.document(f.reflection.id))
        XCTAssertFalse(stored.body.contains("Agent text"), "The agent changed nothing")
        XCTAssertTrue(stored.body.contains("Owner"), "The owner's typing was saved when the page closed")
    }
}
