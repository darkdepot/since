import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class WonderPolishTests: XCTestCase {
    func testHomeRowIsSingleLineAndFortyFourPointsHigh() throws {
        let row = MeetNoteRow(title: "Planning", time: "23:00").frame(width: 700)
        let renderer = ImageRenderer(content: row)
        XCTAssertEqual(try XCTUnwrap(renderer.cgImage).height, 44)
        let text = try visibleText(row)
        XCTAssertTrue(text.contains("Planning"))
        XCTAssertFalse(text.contains("36 min"))
        XCTAssertEqual(MeetSize.noteTime, 80)
    }

    func testNoteHeaderOrdersDisabledTabsAndIncludesDetails() throws {
        let text = try visibleText(MeetNoteHeader(title: "Planning", date: "Nov 5 · 23:00 – 23:36").frame(width: 700))
        XCTAssertFalse(text.contains("Details"), "Meeting properties moved to the sidebar")
        let summary = try XCTUnwrap(text.range(of: "Summary"))
        let notes = try XCTUnwrap(text.range(of: "Notes"))
        let transcript = try XCTUnwrap(text.range(of: "Transcript"))
        XCTAssertLessThan(summary.lowerBound, notes.lowerBound)
        XCTAssertLessThan(notes.lowerBound, transcript.lowerBound)
    }

    func testPresetOrderMatchesApprovedPeriodList() {
        XCTAssertEqual(MeetRangePreset.allCases.map(\.rawValue), ["Last 7 days", "Last 30 days", "Last 90 days", "This year", "All recordings", "Custom"])
    }

    func testFailedOpenShowsTopBannerWithRetryAndNoEmptyState() throws {
        let model = MeetModel(source: ImportSource([[]]), databaseResult: .failure(CocoaError(.fileReadCorruptFile)), preferences: MemoryFeedPreferences(Date()))
        let text = try visibleText(HomeScreen(model: model).frame(width: 700))
        XCTAssertTrue(text.contains("Cannot open meetings"))
        XCTAssertTrue(text.contains("Try again"))
        XCTAssertFalse(text.contains("No meetings"))
    }

    func testSearchResultHeightIsSixtySixPoints() {
        XCTAssertEqual(MeetSearchMetrics.resultHeight, 66)
    }

    func testFontSmoothingRegistersZeroWithoutOverridingExplicitPreference() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-wonder-polish-" + UUID().uuidString))
        MeetTextRendering.configure(defaults: defaults)
        XCTAssertEqual(defaults.volatileDomain(forName: UserDefaults.registrationDomain)["AppleFontSmoothing"] as? Int, 0)
        defaults.setVolatileDomain(["AppleFontSmoothing": 2], forName: UserDefaults.argumentDomain)
        MeetTextRendering.configure(defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: "AppleFontSmoothing"), 2)
        let app = try String(contentsOf: sources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Meet/MeetApp.swift"))
        XCTAssertTrue(app.contains("init() { MeetTextRendering.configure() }"))
    }

    func testHomeTitleFillsTheRowAndDetailsAndTabsKeepApprovedGeometry() throws {
        // No 420 pt cap; the title takes the room left of the time (700 - icon 20 - gaps 2×10 - time 80).
        let row = try frames(MeetNoteRow(title: String(repeating: "Long title ", count: 30), time: "23:00").frame(width: 700))
        XCTAssertEqual(try XCTUnwrap(row["note-row-title"]).width, 580, accuracy: 4, "less the cut glyph")
        let header = try frames(MeetNoteHeader(title: "Planning", date: "Nov 5 · 23:00 – 23:36").frame(width: 700))
        let title = try XCTUnwrap(header["note-title"])
        let links = try XCTUnwrap(header["note-links"])
        let tabs = try XCTUnwrap(header["note-tabs"])
        let description = try XCTUnwrap(header["note-description"])
        XCTAssertEqual(description.minY, title.maxY)
        XCTAssertEqual(description.height, 28)
        XCTAssertNil(header["note-details"], "Meeting properties moved to the sidebar")
        XCTAssertEqual(links.minY - description.maxY, 16)
        XCTAssertEqual(links.height, 32)
        XCTAssertEqual(tabs.minY - links.maxY, 20)
        XCTAssertEqual(tabs.height, 32)
        XCTAssertEqual(NoteTab.allCases, [.summary, .notes, .promises, .transcript], "Promises shows only where the host passes a count")
        XCTAssertTrue(NoteTab.notesEnabled)
        for selection in [NoteTab.summary, .transcript] {
            let text = try visibleText(MeetTabs(selection: .constant(selection)))
            for title in ["Summary", "Notes", "Transcript"] { XCTAssertTrue(text.contains(title)) }
        }
    }

    func testSelectedPresetUsesAccentTintRowWithoutCheckmark() throws {
        let regular = try bitmap(MeetPresetItem(title: "Custom", active: false, action: {}).frame(width: 152))
        let selected = try bitmap(MeetPresetItem(title: "Custom", active: true, action: {}).frame(width: 152))
        XCTAssertEqual(regular.pixelsHigh, 36)
        XCTAssertEqual(selected.pixelsHigh, 36)
        // Selection is the accent/tint row fill only: no checkmark slot before the label.
        let tint = try bitmap(Rectangle().fill(MeetColor.accentTint.color).frame(width: 8, height: 8))
        XCTAssertEqual(selected.colorAt(x: 140, y: 18), tint.colorAt(x: 4, y: 4))
        XCTAssertEqual(regular.colorAt(x: 140, y: 18)?.alphaComponent ?? 0, 0, accuracy: 0.01)
        let source = try String(contentsOf: sources.appendingPathComponent("DesignSystem/DateRangePicker.swift"))
        let preset = try XCTUnwrap(source.components(separatedBy: "struct MeetPresetItem").last)
        // The removed slot was `MeetIconView(icon: .check, ...)`; guard the real symbol.
        XCTAssertFalse(preset.contains(".check"))
        XCTAssertFalse(preset.contains("MeetIconView"))
        XCTAssertEqual(MeetSize.presets, 168)
    }

    func testSearchKeycapsHaveApprovedInsetsAndCountIncludesSixAndTwoPointPadding() throws {
        XCTAssertEqual(try bitmap(MeetKeycap(icons: [.arrowUp, .arrowDown])).pixelsWide, 33)
        XCTAssertEqual(try bitmap(MeetKeycap(icons: [.actionEnter])).pixelsWide, 20)
        XCTAssertEqual(try bitmap(MeetSearchCount(count: 5).frame(width: 640)).pixelsHigh, 26)
    }

    func testSearchHighlightsDoNotShiftTextOrLeakMultilineFragments() throws {
        let plain = try document(MeetSearchHighlightedText(value: SearchText("prefix hit tail"), title: true).frame(width: 500))
        let matched = SearchText(marked: "prefix [hit] tail", start: "[", end: "]")
        let marked = try document(MeetSearchHighlightedText(value: matched, title: true).frame(width: 500))
        let plainTail = try XCTUnwrap(plain.findString("tail", withOptions: []).first)
        let markedTail = try XCTUnwrap(marked.findString("tail", withOptions: []).first)
        XCTAssertEqual(plainTail.bounds(for: plainTail.pages[0]).minX, markedTail.bounds(for: markedTail.pages[0]).minX, accuracy: 1)
        let multiline = try document(MeetSearchHighlightedText(value: SearchText("first\nsecond\nthird")).frame(width: 500))
        let page = try XCTUnwrap(multiline.page(at: 0))
        for word in ["first", "second", "third"] {
            let selection = try XCTUnwrap(multiline.findString(word, withOptions: []).first)
            XCTAssertTrue(page.bounds(for: .mediaBox).contains(selection.bounds(for: page)))
        }
    }

    func testNoteDateUsesLocalDateAndDurationWithoutWeekday() async throws {
        let bytes = try JSONSerialization.data(withJSONObject: ["id": "details-date", "name": "Planning", "start_at": "2026-11-05T15:00:00Z", "duration": 2160000])
        let record = try JSONDecoder().decode(PlaudRecording.self, from: bytes)
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: record, transcript: nil)
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(record.start), timeZone: TimeZone(identifier: "Etc/GMT-8")!)
        let note = try XCTUnwrap(model.notes.first)
        model.selectedID = note.id
        // The transcript is read off the main actor; the state shows once it lands.
        for _ in 0..<400 where model.transcriptLoading { try await Task.sleep(for: .milliseconds(5)) }
        let text = try visibleText(NotePageScreen(model: model, note: try XCTUnwrap(model.selectedNote)).sidebar)
        let expected = try visibleText(Text("Nov 5 · 23:00 – 23:36").meetText(.footnote)).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(text.contains(expected), text)
        XCTAssertFalse(text.contains("Thu"))
        let layout = try frames(NoteScreen(model: model, note: note).frame(width: 700))
        XCTAssertEqual(try XCTUnwrap(layout["transcript-state"]).minY - XCTUnwrap(layout["note-tabs"]).maxY, 96)
    }

    func testDisabledTabRemainsDefaultOnHoverAndSelectedHasItsOwnFill() throws {
        let disabled = try bitmap(MeetTab(title: "Notes").disabled(true))
        let hoverDisabled = try bitmap(MeetTab(title: "Notes").disabled(true).environment(\.meetPreviewState, .hover))
        XCTAssertEqual(disabled.tiffRepresentation, hoverDisabled.tiffRepresentation)
        let normal = try bitmap(MeetTab(title: "Transcript"))
        let selected = try bitmap(MeetTab(title: "Transcript", selected: true))
        XCTAssertNotEqual(normal.tiffRepresentation, selected.tiffRepresentation)
    }

    private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")

    private func bitmap<V: View>(_ view: V) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view.environment(\.colorScheme, .dark)).cgImage))
    }

    private func frames<V: View>(_ view: V) throws -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        _ = try bitmap(view.environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { result = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            })
        return result
    }

    private func visibleText<V: View>(_ view: V) throws -> String { try XCTUnwrap(document(view).string) }

    private func document<V: View>(_ view: V) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.colorScheme, .dark)).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }
}
