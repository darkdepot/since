import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class IconPickerQATests: XCTestCase {
    func testSectionsArePreparedOffMainOncePerQueryAndTheRendererUsesThemWithoutCatalogScans() async throws {
        let calls = QASnapshotCalls()
        let preparation = NoteIconPickerPreparation(snapshotSource: { matches, ids, icons, emojis in
            calls.record(matches.query)
            let built = try NoteIconPickerPreparation.snapshot(matches, ids, icons, emojis)
            // A renderer that regroups the flat catalog would lose this prepared header.
            let sections = built.emojiSections?.map { IconPickerSection(id: $0.id, title: "Prepared section", items: $0.items) }
            return .init(query: built.query, icons: built.icons, emojis: built.emojis,
                         renderableEmojiIDs: built.renderableEmojiIDs, iconHint: built.iconHint,
                         iconSections: built.iconSections, emojiSections: sections)
        })
        await preparation.prepareEmojis()
        await preparation.updateQuery(" ")
        let suite = "test-picker-sections-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), tab: .emojis,
                                       query: " ", preparation: preparation)
        let sections = try XCTUnwrap(preparation.state.emojiSections)
        // The picker's native collection; no atlas, so it keeps every prepared emoji.
        let controller = IconPickerCollectionController(cache: EmojiGlyphCache(atlasSource: { nil }))
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        for _ in 0..<3 {
            _ = try pdfText(picker)
            controller.update(sections: sections, revision: UUID(), currentIcon: nil, activate: { _ in })
            XCTAssertFalse(controller.sections.isEmpty)
            XCTAssertEqual(controller.sections.map(\.title), sections.map(\.title))
            XCTAssertTrue(controller.sections.allSatisfy { $0.title == "Prepared section" })
        }
        await preparation.updateQuery(" ")
        XCTAssertEqual(calls.queries, ["", " "], "Rendering and unchanged queries cannot redo filtering, grouping or catalog lookups")
        XCTAssertFalse(calls.usedMainThread)
        await preparation.updateQuery("fire")
        XCTAssertEqual(calls.queries, ["", " ", "fire"])
    }

    func testPreparedRecentsExcludeMissingGlyphsAndKeepTheirOrder() async throws {
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        let preparation = NoteIconPickerPreparation(emojiSource: { ["😀", "👍"] })
        await preparation.prepareEmojis()
        await preparation.updateRecents(icons: [icon.name], emojis: ["👍", "🫫", "😀"])
        XCTAssertEqual(preparation.state.iconSections.first?.id, "recent")
        XCTAssertEqual(preparation.state.iconSections.first?.items.map(\.name), [icon.name])
        XCTAssertEqual(preparation.state.emojiSections?.first?.items.map(\.emoji), ["👍", "😀"])
        XCTAssertEqual(preparation.state.emojiSections?.dropFirst().first?.title, "Smileys & People")
        XCTAssertEqual(preparation.state.emojiSections?.dropFirst().flatMap(\.items).map(\.emoji), ["😀", "👍"])
    }

    func testResetIsANoOpForALetterTileAndClearsAnExplicitIcon() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-picker-reset-action-" + UUID().uuidString))
        let recents = RecentIcons(defaults: defaults)
        var writes = 0, closes = 0
        for current in [nil, "", "emoji:😀"] as [String?] {
            let picker = MeetNoteIconPicker(recents: recents, currentIcon: current,
                select: { value in if case .clear = value { writes += 1 }; return true }, close: { closes += 1 })
            picker.resetIcon()
        }
        XCTAssertEqual(writes, 1); XCTAssertEqual(closes, 1)
    }

    func testEmojiPickerScrollLayoutBenchmark() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MEET_HOST_UI_TESTS"] == "1",
                          "Host-only wheel-scroll layout/CPU benchmark; opt in with MEET_HOST_UI_TESTS=1")
        let suite = "test-picker-scroll-perf-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        let preparation = NoteIconPickerPreparation()
        await preparation.prepareEmojis()
        let host = NSHostingView(rootView: MeetNoteIconPicker(recents: recents, tab: .emojis, preparation: preparation)
            .environment(\.meetNativeControls, false).environment(\.colorScheme, .dark))
        host.frame = CGRect(x: 0, y: 0, width: 412, height: 740)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded(); CATransaction.flush(); host.layoutSubtreeIfNeeded()
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let native = try XCTUnwrap(scroll.documentView as? IconPickerCollection)
        let controller = try XCTUnwrap(native.dataSource as? IconPickerCollectionController)
        defer {
            window.close()
            XCTAssertEqual(controller.cache.count, 0, "Closing the actual picker window must release its glyph cache")
        }
        let maxY = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(maxY, 1000, "The host must realize the full-catalog scroll document")
        let positions = (0...40).map { maxY * CGFloat($0) / 40 }
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) {
            for y in positions + positions.reversed() {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
            }
        }
    }

    func testNativePickerSearchUsesThirteenPointTrackingAndFourteenPointInsets() async throws {
        let suite = "test-picker-search-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            .init(query: query, icons: [], emojis: [], iconHint: "")
        })
        await preparation.updateQuery("zzqx")
        let host = NSHostingView(rootView: MeetNoteIconPicker(recents: RecentIcons(defaults: defaults),
            query: "zzqx", preparation: preparation).environment(\.colorScheme, .dark))
        host.frame = CGRect(x: 0, y: 0, width: 412, height: 500)
        host.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let field = try XCTUnwrap(fields(host).first)
        XCTAssertEqual(field.font?.pointSize, 13)
        XCTAssertEqual(field.placeholderAttributedString?.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat, -0.13)
        XCTAssertEqual(field.attributedStringValue.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat, -0.13)
        XCTAssertEqual(field.convert(try XCTUnwrap(field.cell).titleRect(forBounds: field.bounds), to: host).minX, 14, accuracy: 0.01)
    }

    func testNativeVisibleGlyphDrawingBenchmark() async throws {
        let preparation = NoteIconPickerPreparation()
        await preparation.prepareEmojis()
        let cache = EmojiGlyphCache()
        let values = try XCTUnwrap(preparation.state.emojis).prefix(224)
        let glyphs = try values.map { try XCTUnwrap(cache.glyph(for: $0.emoji)) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 784, height: 896, bitsPerComponent: 8,
            bytesPerRow: 784 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        // Actual native glyph painter, one viewport (14x16), with shaped glyphs cached.
        // Layout, window compositing and wheel events still require the host benchmark.
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) {
            context.clear(CGRect(x: 0, y: 0, width: 392, height: 448))
            for (index, glyph) in glyphs.enumerated() {
                context.saveGState()
                context.translateBy(x: CGFloat(index % 14) * 28, y: CGFloat(index / 14) * 28)
                glyph.draw(in: context)
                context.restoreGState()
            }
        }
        XCTAssertEqual(cache.preparationCount, glyphs.count)
        XCTAssertLessThanOrEqual(cache.count, 256)
        cache.removeAll()
    }

    func testLetterTileStillShowsTheResetFooter() throws {
        let suite = "test-picker-reset-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults))
        XCTAssertTrue(try pdfText(picker).contains("Reset icon"))
    }

    private func pdfText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }

}

private final class QASnapshotCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var main = false
    func record(_ query: String) { lock.lock(); defer { lock.unlock() }; values.append(query); main = main || Thread.isMainThread }
    var queries: [String] { lock.lock(); defer { lock.unlock() }; return values }
    var usedMainThread: Bool { lock.lock(); defer { lock.unlock() }; return main }
}
