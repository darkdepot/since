import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Host-owned 1x fixtures. Set MEET_CAPTURE_SCREENSHOTS=1 and compare with the
/// approved version PNGs; sandbox delivery builds these but does not judge pixels.
@MainActor final class NoteHeaderIconRenderTests: XCTestCase {
    func testEmptyNativeHeaderFieldsLeavePlaceholderDrawingToSwiftUI() throws {
        _ = NSApplication.shared
        let headers = [
            MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00", renaming: true, titleDraft: .constant("")),
            MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00", editingDescription: true, descriptionDraft: .constant(""))
        ]
        for header in headers {
            let host = NSHostingView(rootView: header.environment(\.meetNativeControls, true).frame(width: 700, height: 240))
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 240)
            host.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(nativeEditor(in: host), "Production header must mount its native editor")
            XCTAssertEqual(editor.string, "")
        }
    }
    func testEmptyNativeDraftsKeepTheirSwiftUIPlaceholderLabels() throws {
        let title = try text(MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00", renaming: true,
            titleDraft: .constant("")).frame(width: 700, height: 240), nativeControls: true)
        XCTAssertEqual(title.components(separatedBy: "Providers").count - 1, 1, title)
        let description = try text(MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00", editingDescription: true,
            descriptionDraft: .constant("")).frame(width: 700, height: 240), nativeControls: true)
        XCTAssertEqual(description.components(separatedBy: "Add a short description…").count - 1, 1, description)
    }
    func testIconAndEmojiSearchPlaceholdersUseSingleEllipsisCharacter() throws {
        let suite = "test-header-ellipsis-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        let icons = try text(MeetNoteIconPicker(recents: recents, tab: .icons, query: "")
            .frame(width: MeetIconPickerMetrics.width, height: MeetIconPickerMetrics.height))
        XCTAssertTrue(icons.contains("Search icons…"), icons)
        XCTAssertFalse(icons.contains("..."), icons)
        let emojis = try text(MeetNoteIconPicker(recents: recents, tab: .emojis, query: "")
            .frame(width: MeetIconPickerMetrics.width, height: MeetIconPickerMetrics.height))
        XCTAssertTrue(emojis.contains("Search emoji…"), emojis)
        XCTAssertFalse(emojis.contains("..."), emojis)
    }
    private func nativeEditor(in view: NSView) -> MeetInPlaceTextView.TextView? {
        if let editor = view as? MeetInPlaceTextView.TextView { return editor }
        return view.subviews.compactMap { nativeEditor(in: $0) }.first
    }
    func testClearedTitleAndSearchEmptyStatesRenderTheirActualLabels() async throws {
        let suite = "test-header-state-text-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        let header = try text(MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00", tileColor: .teal,
            renaming: true, titleDraft: .constant("")).frame(width: 700, height: 240))
        XCTAssertTrue(header.contains("Providers"), header)
        // ScrollView content is rasterized/omitted by PDF text export. First-use
        // visibility is covered by the host 07 fixture; recency state by NoteIconTests.
        let preparation = NoteIconPickerPreparation()
        await preparation.updateQuery("квитанция")
        let noIcons = try text(MeetNoteIconPicker(recents: recents, query: "квитанция", preparation: preparation).frame(width: 412, height: 364))
        XCTAssertTrue(noIcons.contains("No icons for"), noIcons)
        XCTAssertTrue(noIcons.contains("Icon names are in English"), noIcons)
        await preparation.updateQuery("quarrylane")
        let noEmoji = try text(MeetNoteIconPicker(recents: recents, tab: .emojis, query: "quarrylane", preparation: preparation).frame(width: 412, height: 312))
        XCTAssertTrue(noEmoji.contains("No emoji for"), noEmoji)
        XCTAssertTrue(noEmoji.contains("English or Russian"), noEmoji)
    }
    private func text<V: View>(_ view: V, nativeControls: Bool = false) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, nativeControls)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }
    func testApprovedHeaderAndPickerStatesAtOneX() throws {
        guard ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Pixel comparison runs on host")
        }
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let suite = "test-header-render-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        let headers: [(String, AnyView)] = [
            ("02-note-description-editing-empty", AnyView(MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00 – 16:30", tileColor: .teal,
                editingDescription: true))),
            ("03-calendar-title-custom", AnyView(MeetNoteHeader(title: "Планы на отпуск летом", date: "Oct 28 · 16:00 – 16:30", tileColor: .teal,
                description: "Сравнение двух маршрутов по Италии на август", renaming: true, titleDraft: .constant("Планы на отпуск летом")))),
            ("04-calendar-title-cleared", AnyView(MeetNoteHeader(title: "Providers", date: "Oct 28 · 16:00 – 16:30", tileColor: .teal,
                description: "Сравнение двух маршрутов по Италии на август", renaming: true, titleDraft: .constant("")))),
            ("8d-note-properties", AnyView(MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28 · 14:00 – 15:00", tileColor: .purple,
                description: "Выезд команды: площадка, питание и трансфер")))
        ]
        for (name, header) in headers {
            try capture(header.frame(width: MeetLayout.content, alignment: .topLeading).padding(MeetSpace.s250),
                name: name, width: 740, height: 300)
        }
        let pickers: [(String, NoteIconTab, String)] = [
            ("8f-note-icon-picker", .icons, ""), ("8g-note-emoji-picker", .emojis, ""),
            ("05-icon-search-no-results", .icons, "квитанция"),
            ("06-emoji-search-no-results", .emojis, "quarrylane"),
            ("07-emoji-picker-first-use", .emojis, "")
        ]
        for (name, tab, query) in pickers {
            try capture(MeetNoteIconPicker(recents: recents, tileColor: .purple, tab: tab, query: query),
                name: name, width: MeetIconPickerMetrics.width, height: 760)
        }
        try capture(VStack(spacing: MeetSpace.s025) {
            MeetNoteRow(title: "Weekly sync", time: "18:00", tileColor: .indigo)
            MeetNoteRow(title: "Weekly sync", time: "18:00", tileColor: .teal)
            MeetNoteRow(title: "Партнёрство с Ridgeway", time: "17:00", icon: "lucide:handshake:green", tileColor: .green)
            MeetNoteRow(title: "Emoji note", time: "16:00", icon: "emoji:📅", tileColor: .red)
        }.frame(width: MeetLayout.content).padding(MeetSpace.s250), name: "01-home-letter-tiles", width: 740, height: 240)
    }
    private func capture<V: View>(_ view: V, name: String, width: CGFloat, height: CGFloat) throws {
        let host = NSHostingView(rootView: view.environment(\.meetNativeControls, false).environment(\.colorScheme, .dark)
            .frame(width: width, height: height, alignment: .topLeading).background(MeetColor.bgMain.color))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(bitmap.pixelsWide, Int(width)); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("note-header-renders")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(name + ".png"))
    }
}
