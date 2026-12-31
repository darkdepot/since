import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class NoteLinksWonderTests: XCTestCase {
    func testHoverActionsStayInsideRoundedRightCorners() throws {
        let helper = NoteLinksUITests()
        let source = try helper.link(title: "Open resource")
        for scheme in [ColorScheme.dark, .light] {
            let view = MeetLinkChip(link: source).environment(\.meetPreviewState, .hover)
                .meetShellMeasurement("hover-chip")
            let frames = try helper.measure(view, scheme: scheme, name: "rounded-link-hover")
            let chip = try XCTUnwrap(frames["hover-chip"])
            let image = try rendered("rounded-link-hover", scheme: scheme)
            let background = try bitmap(MeetColor.bgMain.color.frame(width: 8, height: 8).environment(\.colorScheme, scheme))
            let expected = try XCTUnwrap(background.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
            for y in [Int(chip.minY) + 1, Int(chip.maxY) - 2] {
                let corner = try XCTUnwrap(image.colorAt(x: Int(chip.maxX) - 2, y: y)?.usingColorSpace(.sRGB))
                assertColor(corner, expected, accuracy: 0.005)
            }
            XCTAssertEqual(try XCTUnwrap(frames["note-link-actions-\(source.id)"]).width, 20)
        }
    }

    func testUnparseableStoredURLRetainsLinkAccessibilityRoleWhenAvailable() async throws {
        _ = NSApplication.shared
        let source = NoteLink(id: UUID(), cardID: UUID(), url: "https://[", urlKey: "https://[",
            title: "Legacy accessible link", createdAt: "2026-11-14T00:00:00.000Z")
        let host = NSHostingView(rootView: MeetLinkChip(link: source).environment(\.meetNativeControls, false)
            .frame(width: 320, height: 64))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 64),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        guard let accessible = NoteLinksUITests().accessible(host, label: source.title) else {
            throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify fallback link role interactively")
        }
        XCTAssertEqual(accessible.accessibilityRole(), .link)
    }

    func testUnparseableStoredURLKeepsItsTitleAndMenuActions() throws {
        let source = NoteLink(id: UUID(), cardID: UUID(), url: "https://[", urlKey: "https://[",
            title: "Legacy resource", createdAt: "2026-11-14T00:00:00.000Z")
        XCTAssertNil(URL(string: source.url))
        let helper = NoteLinksUITests()
        for scheme in [ColorScheme.dark, .light] {
            let view = MeetLinkChip(link: source).environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
            XCTAssertTrue(try helper.renderedText(view).contains("Legacy resource"))
            let frames = try helper.measure(view, scheme: scheme)
            XCTAssertGreaterThan(try XCTUnwrap(frames["note-link-title-\(source.id)"]).width, 0)
            XCTAssertEqual(try XCTUnwrap(frames["note-link-actions-\(source.id)"]).width, 20)
        }
        var copied: String?
        var edited = false, deleted = false, opened = false
        let menu = MeetLinkMenu(link: source, write: { copied = $0 }, edit: { edited = true }, delete: { deleted = true })
        menu.items.forEach { $0.perform() }
        XCTAssertEqual(copied, source.url)
        XCTAssertTrue(edited); XCTAssertTrue(deleted)
        XCTAssertFalse(NoteLinkOpening.open(source, using: { _ in opened = true; return true }))
        XCTAssertFalse(opened)
    }

    func testNewAddressesRequireDomainAndKeepIDNAndPunycode() throws {
        for input in ["notaurl", "localhost", "localhost:5173", "http://localhost/a", "http://127.0.0.1", "https://192.168.1.2:80/a", "http://[::1]", "https://[::ffff:192.0.2.1]", "https://127.1", "https://2130706433"] {
            XCTAssertThrowsError(try NormalizedNoteLink.normalize(input), input) {
                XCTAssertEqual($0.localizedDescription, "Enter a valid web address", input)
            }
        }
        for input in ["гибдд.рф", "xn--90adear.xn--p1ai", "https://example.com", "example.com:8080/path"] {
            XCTAssertNoThrow(try NormalizedNoteLink.normalize(input), input)
        }
    }

    func testEmptyRowAndEditorMatchWonderStatesInBothThemes() throws {
        let helper = NoteLinksUITests()
        let editor = NoteLinkEditor()
        XCTAssertEqual(editor.url, "")
        XCTAssertFalse(editor.canSubmit)
        for scheme in [ColorScheme.dark, .light] {
            let empty = MeetNoteLinksRow().frame(width: 700).environment(\.meetNativeControls, false)
            XCTAssertTrue(try helper.renderedText(empty).contains("Add resource"), "D1: the empty row reads Add resource")

            editor.url = ""
            let view = MeetLinkEditor(editor: editor, cancel: {}, save: {}).environment(\.meetNativeControls, false)
            let text = try helper.renderedText(view)
            XCTAssertTrue(text.contains("Paste a link"))
            XCTAssertTrue(text.contains("Cancel")); XCTAssertTrue(text.contains("Add"))
            let frames = try helper.measure(view, scheme: scheme, name: "wonder-empty")
            let field = try XCTUnwrap(frames["link-editor-url"])
            XCTAssertEqual(field.width, 376, accuracy: 0.1)
            XCTAssertEqual(field.height, 36)
            XCTAssertEqual(try XCTUnwrap(frames["link-editor-title"]).minY - field.maxY, 38, accuracy: 0.1) // 12 gap + 20 label + 6.
            XCTAssertEqual(try bitmap(view).pixelsWide, 400)
            let focus = try helper.measure(view.environment(\.meetPreviewState, .focus), scheme: scheme, name: "wonder-focus")
            XCTAssertEqual(focus["link-editor-url"], field)
            try assertFieldBorder(name: "wonder-focus", scheme: scheme, frame: field, equals: .accentDefault)
            editor.url = "notaurl"
            XCTAssertFalse(editor.canSubmit)
            XCTAssertEqual(editor.error, "Enter a valid web address")
            let invalid = try helper.measure(view, scheme: scheme, name: "wonder-invalid")
            XCTAssertNotNil(invalid["link-editor-error"])
            try assertFieldBorder(name: "wonder-invalid", scheme: scheme, frame: try XCTUnwrap(invalid["link-editor-url"]), equals: .statusError)
            editor.url = "example.com"
            XCTAssertTrue(editor.canSubmit)
            let valid = try helper.measure(view, scheme: scheme, name: "wonder-valid")
            XCTAssertNil(valid["link-editor-error"])
            let submit = try XCTUnwrap(valid["link-editor-submit"])
            XCTAssertEqual(submit.height, 36)
            try assertSubmitFill(name: "wonder-valid", scheme: scheme, frame: submit, opacity: 1)
            let disabledSubmit = try XCTUnwrap(frames["link-editor-submit"])
            try assertSubmitFill(name: "wonder-empty", scheme: scheme, frame: disabledSubmit, opacity: 0.4)
        }
    }

    private func bitmap<V: View>(_ view: V) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
    }
    private func rendered(_ name: String, scheme: ColorScheme) throws -> NSBitmapImageRep {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("note-links-renders/\(name)-\(scheme).png")
        return try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
    }
    private func assertFieldBorder(name: String, scheme: ColorScheme, frame: CGRect, equals role: MeetColor) throws {
        // Compare with the specified 0.5pt stroke at the same subpixel position.
        let image = try rendered(name, scheme: scheme)
        let actual = try XCTUnwrap(image.colorAt(x: Int(frame.midX), y: Int(frame.minY))?.usingColorSpace(.sRGB))
        let reference = MeetColor.glassSheet.color.frame(width: 400, height: frame.maxY + 4)
            .overlay(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 9).fill(MeetColor.bgMain.color)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(role.color, lineWidth: 0.5))
                    .frame(width: frame.width, height: 36).offset(x: frame.minX, y: frame.minY)
            }.environment(\.colorScheme, scheme)
        let swatch = try bitmap(reference)
        let expected = try XCTUnwrap(swatch.colorAt(x: Int(frame.midX), y: Int(frame.minY))?.usingColorSpace(.sRGB))
        assertColor(actual, expected)
    }
    private func assertSubmitFill(name: String, scheme: ColorScheme, frame: CGRect, opacity: Double) throws {
        let image = try rendered(name, scheme: scheme)
        let actual = try XCTUnwrap(image.colorAt(x: Int(frame.midX), y: Int(frame.minY + 4))?.usingColorSpace(.sRGB))
        let swatch = try bitmap(MeetColor.buttonPrimaryBg.color.opacity(opacity).background(MeetColor.glassSheet.color).frame(width: 8, height: 8).environment(\.colorScheme, scheme))
        assertColor(actual, try XCTUnwrap(swatch.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB)))
    }
    private func assertColor(_ actual: NSColor, _ expected: NSColor, accuracy: CGFloat = 0.03,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: accuracy, file: file, line: line)
    }

    func testFourShortLinksFitOneRowAndActionsNeverReserveWidth() throws {
        let helper = NoteLinksUITests()
        let links = try ["Смета выезда", "CSV export spec", "github.com", "Export settings"].map { try helper.link(title: $0) }
        for scheme in [ColorScheme.dark, .light] {
            let frames = try helper.measure(MeetNoteLinksRow(links: links).frame(width: 700), scheme: scheme)
            let boxes = try links.map { try XCTUnwrap(frames["note-link-\($0.id)"]) }
            XCTAssertTrue(boxes.allSatisfy { abs($0.minY - boxes[0].minY) < 0.1 })
            for index in 0..<3 {
                XCTAssertEqual(boxes[index + 1].minX - boxes[index].maxX, 2, accuracy: 0.1)
            }
            let long = try helper.link(title: String(repeating: "Long title ", count: 18))
            let measured = try helper.measure(MeetLinkChip(link: long), scheme: scheme)
            XCTAssertEqual(try XCTUnwrap(measured["note-link-title-\(long.id)"]).width, 240, accuracy: 0.1)
            let size = try XCTUnwrap(ImageRenderer(content: MeetLinkChip(link: long).environment(\.meetNativeControls, false)).cgImage)
            XCTAssertEqual(size.width, 284)
            XCTAssertEqual(size.height, 32)
        }
    }

    func testLegacyUnchangedAddressCanBeRenamedButNewAddressIsValidated() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try AgentSummaryTests().note(db, "legacy-links")
        let source = try await db.addLink(meeting: note.id.uuidString, url: "example.com").link
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE noteLinks SET url = 'https://intranet/path', urlKey = 'https://intranet/path' WHERE id = ?", arguments: [source.id.uuidString])
        }
        let old = try XCTUnwrap(db.links(for: note.id).first)
        let editor = NoteLinkEditor(link: old)
        editor.title = "Renamed"
        XCTAssertTrue(editor.canSubmit)
        let saved = await editor.submit { id, url, title in
            _ = try await db.updateLink(id: try XCTUnwrap(id), url: url, title: title)
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(try db.links(for: note.id).first?.url, old.url)
        XCTAssertEqual(try db.links(for: note.id).first?.title, "Renamed")
        _ = try await db.updateLink(id: old.id, title: "Title only")
        editor.url = "https://another-intranet/path"
        XCTAssertFalse(editor.canSubmit)
        do {
            _ = try await db.updateLink(id: old.id, url: editor.url)
            XCTFail("A changed host without a dot must not be saved")
        } catch { XCTAssertEqual(error.localizedDescription, "Enter a valid web address") }
        XCTAssertEqual(try db.links(for: note.id).first?.url, old.url)
        do {
            _ = try await db.addLink(meeting: note.id.uuidString, url: old.url)
            XCTFail("Legacy allowance must not apply to a new Add")
        } catch { XCTAssertEqual(error.localizedDescription, "Enter a valid web address") }
    }

    func testMCPSaveRejectsNewInvalidHostsAndReadsAndRenamesLegacyLink() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wl-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try MeetDatabase(url: nil)
        let note = try AgentSummaryTests().note(db, "mcp-domain")
        let now = calendarDate("2026-11-14T08:00:00Z")
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        defer { socket.stop() }
        let server = MeetMCPServer(database: db, socketDirectory: directory)
        func save(_ arguments: [String: Any]) async throws -> [String: Any] {
            try await Task.detached { try server.call("save_link", arguments) }.value
        }
        for url in ["notaurl", "localhost", "https://127.0.0.1", "https://[::1]"] {
            do {
                _ = try await save(["meeting": note.id.uuidString, "url": url])
                XCTFail("MCP accepted invalid host: \(url)")
            } catch { XCTAssertEqual(error.localizedDescription, "Enter a valid web address") }
        }
        XCTAssertTrue(try db.links(for: note.id).isEmpty)
        let added = try await save(["meeting": note.id.uuidString, "url": "гибдд.рф"])
        XCTAssertEqual(added["url"] as? String, "https://гибдд.рф")
        let id = try XCTUnwrap(added["id"] as? String)
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE noteLinks SET url = 'https://legacy/path', urlKey = 'https://legacy/path' WHERE id = ?", arguments: [id])
        }
        let read = try server.call("get_meeting", ["meeting": note.id.uuidString, "fields": ["links"]])
        XCTAssertEqual((read["links"] as? [[String: Any]])?.first?["url"] as? String, "https://legacy/path")
        for arguments: [String: Any] in [["id": id, "title": "Title only"], ["id": id, "url": "https://legacy/path", "title": "Full form"]] {
            let response = try await save(arguments)
            XCTAssertEqual(response["url"] as? String, "https://legacy/path")
            XCTAssertEqual(response["title"] as? String, arguments["title"] as? String)
            XCTAssertEqual(response["created"] as? Bool, false)
        }
        do {
            _ = try await save(["id": id, "url": "https://new-legacy/path"])
            XCTFail("MCP allowed a changed address without a domain")
        } catch { XCTAssertEqual(error.localizedDescription, "Enter a valid web address") }
        XCTAssertEqual(try db.links(for: note.id).first?.title, "Full form")
        XCTAssertEqual(try db.links(for: note.id).first?.url, "https://legacy/path")
    }
}
