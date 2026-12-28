import XCTest
import SwiftUI
import AppKit
import Darwin
@testable import MeetKit

@MainActor final class NativeEmojiCollectionTests: XCTestCase {
    func testNativeScrollViewFollowsThePickerColorSchemeInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: NativeIconCollection(sections: [], revision: UUID(), currentIcon: nil, activate: { _ in })
                .environment(\.colorScheme, scheme).frame(width: 412, height: 508))
            host.frame = NSRect(x: 0, y: 0, width: 412, height: 508)
            host.layoutSubtreeIfNeeded()
            func scrolls(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            let scroll = try XCTUnwrap(scrolls(host).first)
            XCTAssertEqual(scroll.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), scheme == .dark ? .darkAqua : .aqua)
        }
    }

    func testNativeSelectedCellUsesTheApprovedActiveBackgroundInBothThemes() throws {
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        for (name, hex) in [(NSAppearance.Name.aqua, [236, 236, 237]), (.darkAqua, [44, 45, 47])] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let cell = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
            cell.configure(emoji: emoji, glyph: PreparedEmojiGlyph("😀"), current: true, press: {})
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 28, pixelsHigh: 28,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 112, bitsPerPixel: 32))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            appearance.performAsCurrentDrawingAppearance { cell.draw(cell.bounds) }
            NSGraphicsContext.restoreGraphicsState()
            let color = try XCTUnwrap(bitmap.colorAt(x: 1, y: 14)?.usingColorSpace(.sRGB))
            XCTAssertEqual(color.redComponent, CGFloat(hex[0]) / 255, accuracy: 0.005)
            XCTAssertEqual(color.greenComponent, CGFloat(hex[1]) / 255, accuracy: 0.005)
            XCTAssertEqual(color.blueComponent, CGFloat(hex[2]) / 255, accuracy: 0.005)
        }
    }

    func testGlyphCacheHasAHardLimitAndDoesNotPrepareCachedGlyphsAgain() {
        let cache = EmojiGlyphCache(capacity: 3)
        for emoji in ["😀", "👍", "🔥", "🎉", "🇺🇸"] { _ = cache.glyph(for: emoji) }
        XCTAssertEqual(cache.count, 3); XCTAssertEqual(cache.preparationCount, 5)
        let first = cache.glyph(for: "🇺🇸")
        XCTAssertTrue(first === cache.glyph(for: "🇺🇸")); XCTAssertEqual(cache.preparationCount, 5)
        cache.removeAll(); XCTAssertEqual(cache.count, 0)
    }

    func testPreparedGlyphDrawsVisibleColoredInkAtTwentyPointsInsideTwentyEight() throws {
        for emoji in ["😀", "🇺🇸", "1️⃣", "👍🏽", "👩‍❤️‍💋‍👨"] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8,
                bytesPerRow: 224, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: 2, y: 2)
            PreparedEmojiGlyph(emoji).draw(in: context)
            let image = try XCTUnwrap(context.makeImage())
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            var opaque = 0, colored = 0
            for index in stride(from: 0, to: bytes.count - 3, by: 4) where bytes[index + 3] > 0 {
                opaque += 1
                if bytes[index] != bytes[index + 1] || bytes[index + 1] != bytes[index + 2] { colored += 1 }
            }
            XCTAssertGreaterThan(opaque, 20, emoji); XCTAssertGreaterThan(colored, 10, emoji)
        }
    }

    func testNativeDataSourceUsesPreparedSectionsAndReloadsOnlyForANewRevision() async throws {
        let (controller, scroll, sections) = try await fixture()
        defer { controller.close(); scroll.documentView = nil }
        let revision = UUID()
        var selected: String?
        controller.update(sections: sections, revision: revision, currentIcon: "emoji:😀", activate: { selected = $0.emoji })
        for _ in 0..<3 { controller.update(sections: sections, revision: revision, currentIcon: "emoji:😀", activate: { selected = $0.emoji }) }
        XCTAssertEqual(controller.reloadCount, 1)
        XCTAssertEqual(controller.numberOfSections(in: controller.collection), sections.count)
        XCTAssertEqual(controller.collectionView(controller.collection, numberOfItemsInSection: 0), sections[0].items.count)
        let path = IndexPath(item: 0, section: 0)
        let item = try XCTUnwrap(controller.collectionView(controller.collection, itemForRepresentedObjectAt: path) as? IconPickerCollectionItem)
        XCTAssertEqual(item.cell.accessibilityLabel(), sections[0].items[0].englishName)
        XCTAssertEqual(item.cell.accessibilityRole(), .button)
        XCTAssertTrue(item.cell.current)
        XCTAssertTrue(item.cell.accessibilityPerformPress()); XCTAssertEqual(selected, "😀")
        let count = controller.cache.preparationCount
        controller.configure(item, at: path)
        XCTAssertEqual(controller.cache.preparationCount, count)
        XCTAssertNil(item.cell.toolTip); XCTAssertTrue(item.cell.trackingAreas.isEmpty)
        let header = controller.collectionView(controller.collection, viewForSupplementaryElementOfKind: NSCollectionView.elementKindSectionHeader, at: path)
        XCTAssertEqual(header.accessibilityLabel(), sections[0].title)
        controller.collection.updateTrackingAreas(); controller.collection.updateTrackingAreas()
        XCTAssertEqual(controller.collection.trackingAreas.filter { $0.userInfo?["meetEmojiHover"] as? Bool == true }.count, 1)
        let layout = try XCTUnwrap(controller.collection.collectionViewLayout as? NSCollectionViewFlowLayout)
        XCTAssertEqual(layout.itemSize, NSSize(width: 28, height: 28))
        XCTAssertEqual(layout.minimumInteritemSpacing, 0); XCTAssertEqual(layout.minimumLineSpacing, 0)
        controller.update(sections: sections, revision: UUID(), currentIcon: nil, activate: { _ in })
        XCTAssertEqual(controller.reloadCount, 2)
    }

    func testReuseEndDisplayAndCloseReleaseGlyphsAndActionsEvenForPooledCells() async throws {
        let (controller, scroll, sections) = try await fixture()
        controller.update(sections: sections, revision: UUID(), currentIcon: nil, activate: { _ in })
        let path = IndexPath(item: 0, section: 0)
        let items = (0..<8).map { _ in IconPickerCollectionItem() }
        for item in items { controller.configure(item, at: path); XCTAssertNotNil(item.cell.glyph) }
        controller.collectionView(controller.collection, didEndDisplaying: items[0], forRepresentedObjectAt: path)
        items[1].prepareForReuse()
        XCTAssertNil(items[0].cell.glyph); XCTAssertNil(items[1].cell.glyph)
        XCTAssertFalse(items[1].cell.accessibilityPerformPress())
        controller.close(); controller.close()
        for item in items {
            XCTAssertNil(item.cell.glyph); XCTAssertNil(item.cell.emoji)
            XCTAssertNil(item.cell.accessibilityLabel()); XCTAssertFalse(item.cell.accessibilityPerformPress())
        }
        XCTAssertEqual(controller.cache.count, 0)
        XCTAssertNil(controller.collection)
        XCTAssertTrue(controller.sections.isEmpty)
        scroll.documentView = nil
    }

    func testFlowLayoutHasFourteenColumnsAndMouseReleaseActivatesTheActualItem() async throws {
        let (controller, scroll, sections) = try await fixture(all: true)
        defer { controller.close(); scroll.documentView = nil }
        var selected: String?
        controller.update(sections: sections, revision: UUID(), currentIcon: nil, activate: { selected = $0.emoji })
        scroll.tile(); controller.collection.layoutSubtreeIfNeeded()
        let layout = try XCTUnwrap(controller.collection.collectionViewLayout)
        layout.prepare()
        let first = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let lastColumn = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 13, section: 0))).frame
        let secondRow = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 14, section: 0))).frame
        XCTAssertEqual(first.width, 28); XCTAssertEqual(first.height, 28)
        XCTAssertEqual(lastColumn.minX - first.minX, 13 * 28, accuracy: 0.01)
        XCTAssertEqual(secondRow.minX, first.minX, accuracy: 0.01)
        XCTAssertEqual(secondRow.minY - first.minY, 28, accuracy: 0.01)
        let point = controller.collection.convert(NSPoint(x: first.midX, y: first.midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0.1,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        controller.collection.mouseDown(with: down)
        XCTAssertNil(selected, "Press alone must not write")
        controller.collection.mouseUp(with: up)
        XCTAssertEqual(selected, sections[0].items[0].emoji)
    }

    func testSearchReplacementBetweenMouseDownAndUpDoesNotChooseTheNewEmojiAtTheSamePosition() throws {
        let before = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        let after = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "🔥" })
        let controller = IconPickerCollectionController()
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        var selected: String?
        func show(_ emoji: CatalogEmoji) {
            controller.update(sections: [.init(id: "results", title: nil, items: [emoji])], revision: UUID(),
                currentIcon: nil, activate: { selected = $0.emoji })
            scroll.tile(); controller.collection.layoutSubtreeIfNeeded()
            controller.collection.collectionViewLayout?.prepare()
        }
        show(before)
        let frame = try XCTUnwrap(controller.collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let point = controller.collection.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0.1,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        controller.collection.mouseDown(with: down)
        show(after)
        controller.collection.mouseUp(with: up)
        XCTAssertNil(selected, "A search update must cancel the pending press, even when its index path is reused")
        controller.collection.mouseDown(with: down)
        controller.collection.mouseUp(with: up)
        XCTAssertEqual(selected, "🔥", "A fresh press after the update must still select the visible emoji")
    }

    func testCappedPickerFitsShortWindowsForBothTabsAndEmptyResults() async throws {
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            .init(query: query, icons: [], emojis: [], iconHint: "Icon names are in English.")
        })
        await preparation.updateQuery("zzqx")
        let suite = "test-emoji-cap-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for tab in NoteIconTab.allCases {
            let host = NSHostingView(rootView: MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), tab: tab,
                query: "zzqx", preparation: preparation).environment(\.meetNativeControls, false)
                .environment(\.meetPopoverMaximumHeight, 420))
            XCTAssertEqual(host.fittingSize.height, 420, accuracy: 0.01)
        }
    }

    func testPopoverSurfaceFlipsAndClampsWithinWindowContentBounds() {
        let bounds = NSRect(x: 20, y: 20, width: 900, height: 800)
        let size = NSSize(width: 412, height: 640)
        for trigger in [NSRect(x: 40, y: 760, width: 36, height: 36), NSRect(x: 850, y: 40, width: 36, height: 36),
                        NSRect(x: 500, y: 400, width: 36, height: 36)] {
            let origin = MeetPopoverPlacement.surfaceOrigin(size: size, trigger: trigger, bounds: bounds)
            XCTAssertTrue(bounds.contains(NSRect(origin: origin, size: size)))
        }
        XCTAssertEqual(MeetPopoverPlacement.surfaceOrigin(size: size, trigger: NSRect(x: 40, y: 40, width: 36, height: 36), bounds: bounds).y, 80)
    }

    func testNativePrepareReuseLoopReportsCPUAndResidentMemoryAndPurgesAllOwnedGlyphs() async throws {
        let (controller, scroll, sections) = try await fixture(all: true)
        controller.update(sections: sections, revision: UUID(), currentIcon: nil, activate: { _ in })
        let paths = sections.enumerated().flatMap { section, group in group.items.indices.map { IndexPath(item: $0, section: section) } }
        let cells = (0..<224).map { _ in IconPickerCollectionItem() }
        let before = residentBytes(), cpuBefore = cpuSeconds(), start = ContinuousClock.now
        for (index, path) in (paths + paths.reversed()).enumerated() {
            autoreleasepool {
                let cell = cells[index % cells.count]
                cell.prepareForReuse(); controller.configure(cell, at: path)
            }
        }
        let elapsed = ContinuousClock.now - start, cpu = cpuSeconds() - cpuBefore
        let populated = residentBytes(), count = controller.cache.count, prepared = controller.cache.preparationCount
        controller.close(); scroll.documentView = nil
        let after = residentBytes()
        CATransaction.flush()
        await Task.yield()
        let drained = residentBytes()
        XCTAssertEqual(controller.cache.count, 0)
        XCTAssertTrue(cells.allSatisfy { $0.cell.glyph == nil })
        XCTAssertLessThanOrEqual(count, 256)
        print("NATIVE_EMOJI_PERF operations=\(paths.count * 2) prepared=\(prepared) wall=\(elapsed) cpu_ms=\(cpu * 1000) rss_before=\(before) rss_populated=\(populated) rss_after_close=\(after) rss_after_yield=\(drained) cache_peak_entries=\(count) cache_after_close=\(controller.cache.count)")
    }

    func testPickerTabsHaveOneHeightAndKeepTheWholeFooter() async throws {
        let preparation = NoteIconPickerPreparation()
        await preparation.prepareEmojis()
        let suite = "test-emoji-height-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        for tab in NoteIconTab.allCases {
            let host = NSHostingView(rootView: MeetNoteIconPicker(recents: recents, tab: tab, preparation: preparation)
                .environment(\.meetNativeControls, false))
            XCTAssertEqual(host.fittingSize.height, 640, accuracy: 0.01, "Both tabs must use the N6 height")
            let capped = NSHostingView(rootView: MeetNoteIconPicker(recents: recents, tab: tab, preparation: preparation)
                .environment(\.meetNativeControls, false).environment(\.meetPopoverMaximumHeight, 420))
            XCTAssertEqual(capped.fittingSize.height, 420, accuracy: 0.01)
        }
    }

    private func fixture(all: Bool = false) async throws -> (IconPickerCollectionController, NSScrollView, [IconPickerSection<CatalogEmoji>]) {
        let preparation = all ? NoteIconPickerPreparation() : NoteIconPickerPreparation(emojiSource: { ["😀", "👍", "🔥"] })
        await preparation.prepareEmojis()
        let controller = IconPickerCollectionController()
        return (controller, controller.makeScrollView(), try XCTUnwrap(preparation.state.emojiSections))
    }
    private func cpuSeconds() -> Double {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    private func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.resident_size : 0
    }
}
