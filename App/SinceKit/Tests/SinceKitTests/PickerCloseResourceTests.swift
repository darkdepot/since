import XCTest
import AppKit
import SwiftUI
import Darwin
import ImageIO
@testable import SinceKit

@MainActor final class PickerCloseResourceTests: XCTestCase {
    func testCloseDetachesTheDocumentAndReleasesTheCollectionAndItsLayoutWithARetainedCoordinator() throws {
        let controller = IconPickerCollectionController()
        var scroll: NSScrollView!
        weak var collection: IconPickerCollection?
        weak var layout: NSCollectionViewLayout?
        autoreleasepool {
            scroll = controller.makeScrollView()
            collection = controller.collection; layout = controller.collection.collectionViewLayout
            XCTAssertNotNil(collection); XCTAssertNotNil(layout)
            controller.close(); controller.close()
            XCTAssertNil(scroll.documentView, "A retained hosting scroll view must not keep the closed collection/reuse pool")
        }
        XCTAssertNil(collection, "The coordinator must give up its collection at close, even while the coordinator lives")
        XCTAssertNil(layout, "The closed collection's layout attributes must be released")
        let reopened = controller.makeScrollView()
        XCTAssertNotNil(reopened.documentView)
        controller.updateIcons(sections: [.init(id: "all", title: nil, items: IconCatalog.shared.icons)], revision: UUID(),
            currentIcon: nil, color: .purple, activate: { _ in })
        XCTAssertEqual(controller.numberOfSections(in: controller.collection), 1)
        controller.close()
    }

    func testCloseDiscardsTheBackingImageEvenIfAppKitRetainsAPooledCellAndItsLayer() throws {
        let controller = IconPickerCollectionController()
        let scroll = controller.makeScrollView()
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        controller.updateIcons(sections: [.init(id: "all", title: nil, items: [icon])], revision: UUID(),
            currentIcon: nil, color: .purple, activate: { _ in })
        let item = IconPickerCollectionItem()
        controller.configure(item, at: IndexPath(item: 0, section: 0))
        item.cell.wantsLayer = true
        let layer = try XCTUnwrap(item.cell.layer)
        layer.contents = try XCTUnwrap(item.cell.iconGlyph).image
        controller.close()
        XCTAssertNil(layer.contents, "Clearing the glyph property alone does not release a layer's backing image")
        XCTAssertNil(item.cell.iconGlyph); XCTAssertFalse(item.cell.accessibilityPerformPress())
        XCTAssertNil(scroll.documentView)
    }

    func testClosingPreparationUnloadsResultsAndTheNextOpenRebuildsThem() async throws {
        let smile = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            .init(query: query, icons: [icon], emojis: [smile], iconHint: "Hint")
        }, emojiSource: { ["😀"] })
        await preparation.prepareEmojis()
        await preparation.updateQuery("ready")
        await preparation.updateRecents(icons: [icon.name], emojis: [smile.emoji])
        XCTAssertFalse(preparation.state.iconSections.isEmpty)
        XCTAssertFalse(try XCTUnwrap(preparation.state.emojiSections).isEmpty)
        preparation.cancel()
        XCTAssertTrue(preparation.state.icons.isEmpty)
        XCTAssertTrue(preparation.state.iconSections.isEmpty)
        XCTAssertNil(preparation.state.emojis); XCTAssertNil(preparation.state.emojiSections)
        XCTAssertNil(preparation.state.renderableEmojiIDs)
        XCTAssertEqual(preparation.state.query, "")
        await preparation.prepareEmojis()
        await preparation.updateQuery("ready")
        XCTAssertEqual(preparation.state.emojis?.map(\.emoji), ["😀"])
        XCTAssertEqual(preparation.state.icons.map(\.name), [icon.name])
        XCTAssertFalse(preparation.state.iconSections.isEmpty)
        preparation.cancel()
    }

    func testClosingPreparationRejectsALateProducerThatIgnoresCancellation() async {
        let entered = expectation(description: "late result started")
        let release = DispatchSemaphore(value: 0)
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            entered.fulfill(); _ = release.wait(timeout: .now() + 5)
            return .init(query: query, icons: IconCatalog.shared.icons, emojis: IconCatalog.shared.emojis, iconHint: "Late")
        })
        let pending = Task { await preparation.updateQuery("late") }
        await fulfillment(of: [entered], timeout: 3)
        preparation.cancel(); release.signal(); await pending.value
        XCTAssertTrue(preparation.state.icons.isEmpty)
        XCTAssertTrue(preparation.state.iconSections.isEmpty)
        XCTAssertEqual(preparation.state.query, "")
    }

    /// Each scenario runs in a separate process, including its own unchanged note baseline.
    func testOffscreenFullCollectionRSSAfterClose() async throws {
        guard let mode = ProcessInfo.processInfo.environment["SINCE_PICKER_CLOSE_PROBE"] else {
            throw XCTSkip("Opt in to a fresh-process close/resource RSS probe")
        }
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SINCE_PICKER_ATLAS_DIRECTORY"]
            ?? "/private/tmp/I263AtlasBuild/Built Products/Since Dev.app/Contents/Resources/EmojiAtlas")
        let note = NSHostingView(rootView: Text("Meeting notes").frame(width: 700, height: 640))
        note.frame.size = NSSize(width: 700, height: 640)
        try autoreleasepool { try paint(note) }
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(100))
        let baseline = rss()
        print("CLOSE_RSS mode=\(mode) baseline=\(baseline)")
        for cycle in 1...2 {
            var heldController: IconPickerCollectionController?
            var heldScroll: NSScrollView?
            weak var collection: IconPickerCollection?
            weak var atlas: EmojiAtlas?
            weak var atlasImage: CGImage?
            var visited = 0
            var rendered = 0
            try autoreleasepool {
                if mode == "atlas-pixels" || mode == "atlas-layer-pixels" {
                    let png = try XCTUnwrap(CGImageSourceCreateWithURL(directory.appendingPathComponent("atlas.png") as CFURL, nil))
                    let original = try XCTUnwrap(CGImageSourceCreateImageAtIndex(png, 0, [kCGImageSourceShouldCache: false] as CFDictionary))
                    let reference = try XCTUnwrap(CGContext(data: nil, width: original.width, height: original.height,
                        bitsPerComponent: 8, bytesPerRow: original.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    reference.draw(original, in: CGRect(x: 0, y: 0, width: original.width, height: original.height))
                    let referenceBytes = try XCTUnwrap(reference.data).assumingMemoryBound(to: UInt8.self)
                    let source = try EmojiAtlas(directory: directory)
                    let cache = EmojiGlyphCache(atlasSource: { source })
                    defer { cache.removeAll() }
                    var mismatches = 0, maxDifference = 0
                    for (emoji, rect) in source.manifest.entries {
                        try autoreleasepool {
                            let image: CGImage
                            if mode == "atlas-layer-pixels" {
                                let cell = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
                                cell.wantsLayer = true
                                cell.configure(emoji: try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == emoji }),
                                    glyph: try XCTUnwrap(cache.glyph(for: emoji)), current: false, press: {})
                                cell.updateLayer()
                                let rendered = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8,
                                    bytesPerRow: 224, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                                rendered.scaleBy(x: 2, y: 2)
                                // Match the flipped NSView consumer; a bare
                                // CALayer render uses the CGContext's upward Y.
                                rendered.translateBy(x: 0, y: 28); rendered.scaleBy(x: 1, y: -1)
                                cell.layer?.render(in: rendered)
                                image = try XCTUnwrap(rendered.makeImage())
                                cell.clear()
                            } else { image = try XCTUnwrap(source.glyph(for: emoji)) }
                            let data = try XCTUnwrap(image.dataProvider?.data)
                            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
                            for row in 0..<rect.height { for column in 0..<(rect.width * 4) {
                                let expected = referenceBytes[(rect.y + row) * reference.bytesPerRow + rect.x * 4 + column]
                                let actual = bytes[row * image.bytesPerRow + column]
                                let difference = abs(Int(expected) - Int(actual))
                                if difference != 0 { mismatches += 1; maxDifference = max(maxDifference, difference) }
                            } }
                            visited += 1
                        }
                    }
                    print("ATLAS_PIXELS entries=\(visited) mismatched_channels=\(mismatches) max_difference=\(maxDifference)")
                    XCTAssertEqual(mismatches, 0, "Changing atlas ownership must preserve the previous sRGB pixels exactly")
                } else if mode == "bitmap-only" {
                    let context = try XCTUnwrap(CGContext(data: nil, width: 1792, height: 3360, bitsPerComponent: 8,
                        bytesPerRow: 1792 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.setFillColor(NSColor.red.cgColor)
                    context.fill(CGRect(x: 0, y: 0, width: 1792, height: 3360))
                    let image = try XCTUnwrap(context.makeImage()); atlasImage = image
                } else if mode == "imageio-only" {
                    let source = try XCTUnwrap(CGImageSourceCreateWithURL(directory.appendingPathComponent("atlas.png") as CFURL, nil))
                    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0,
                        [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
                    atlasImage = image
                    CGImageSourceRemoveCacheAtIndex(source, 0)
                } else if mode.hasPrefix("atlas") {
                    let source = try EmojiAtlas(directory: directory)
                    atlas = source; atlasImage = source.image
                    if mode == "atlas-draw" {
                        let context = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8,
                            bytesPerRow: 224, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                        for value in source.manifest.entries.keys {
                            try autoreleasepool {
                                let glyph = try XCTUnwrap(source.glyph(for: value))
                                context.draw(glyph, in: CGRect(x: 0, y: 0, width: 56, height: 56))
                                visited += 1
                            }
                        }
                    }
                } else {
                    let cache = EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) },
                        fallback: { _ in XCTFail("The measured path must use the atlas"); return PreparedEmojiGlyph("") })
                    let controller = IconPickerCollectionController(cache: cache)
                    let scroll = controller.makeScrollView()
                    heldController = controller; heldScroll = scroll; collection = controller.collection
                    scroll.wantsLayer = true
                    if mode == "icons" {
                        controller.updateIcons(sections: [.init(id: "all", title: "Icons", items: IconCatalog.shared.icons)],
                            revision: UUID(), currentIcon: nil, color: .purple, activate: { _ in })
                    } else {
                        let ids = try XCTUnwrap(EmojiAtlasManifest.renderableIDs(directory: directory))
                        let emojis = IconCatalog.shared.emojis.filter { ids.contains($0.emoji) }
                        controller.update(sections: [.init(id: "all", title: "Emoji", items: emojis)], revision: UUID(),
                            currentIcon: nil, activate: { _ in })
                    }
                    scroll.tile(); controller.collection.layoutSubtreeIfNeeded()
                    controller.collection.collectionViewLayout?.prepare()
                    let height = try XCTUnwrap(controller.collection.collectionViewLayout).collectionViewContentSize.height
                    controller.collection.setFrameSize(NSSize(width: scroll.contentSize.width, height: height))
                    for y in stride(from: CGFloat(0), through: max(0, height - scroll.contentSize.height), by: 224) {
                        try autoreleasepool {
                            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
                            controller.collection.layoutSubtreeIfNeeded()
                            try paint(scroll)
                        }
                    }
                    // A windowless collection does not process real wheel events.
                    // Paint every catalog entry through the actual cell consumer,
                    // reusing a viewport-sized pool, so coverage is explicit.
                    let paths = mode == "icons"
                        ? controller.iconSections.enumerated().flatMap { section, group in group.items.indices.map { IndexPath(item: $0, section: section) } }
                        : controller.sections.enumerated().flatMap { section, group in group.items.indices.map { IndexPath(item: $0, section: section) } }
                    let items = (0..<224).map { _ in IconPickerCollectionItem() }
                    let context = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8,
                        bytesPerRow: 224, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.scaleBy(x: 2, y: 2)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    for (index, path) in paths.enumerated() {
                        autoreleasepool {
                            let item = items[index % items.count]
                            item.prepareForReuse(); controller.configure(item, at: path)
                            if mode == "icons" { XCTAssertNotNil(item.cell.iconGlyph) }
                            else { XCTAssertNotNil(item.cell.glyph?.image) }
                            item.cell.draw(item.cell.bounds)
                            rendered += 1
                        }
                    }
                    visited = mode == "icons" ? controller.iconCache.preparationCount : cache.preparationCount
                    atlas = cache.atlas; atlasImage = cache.atlas?.image
                    print("CLOSE_RSS mode=\(mode) cycle=\(cycle) scrolled=\(rss()) prepared=\(visited) rendered=\(rendered)")
                    controller.close()
                    print("CLOSE_RSS cache=\(cache.count) icons=\(controller.iconCache.count) document_nil=\(scroll.documentView == nil)")
                }
            }
            CATransaction.flush()
            try await Task.sleep(for: .seconds(5))
            let delta = Int64(rss()) - Int64(baseline)
            print("CLOSE_RSS mode=\(mode) cycle=\(cycle) after5=\(rss()) delta=\(delta) prepared=\(visited) rendered=\(rendered) collection_nil=\(collection == nil) atlas_nil=\(atlas == nil) image_nil=\(atlasImage == nil)")
            XCTAssertNil(collection); XCTAssertNil(atlas); XCTAssertNil(atlasImage)
            if mode == "icons" || mode == "emojis" {
                XCTAssertLessThanOrEqual(delta, 30 * 1024 * 1024, "The opt-in resource probe must release its own RSS after 5 seconds")
            }
            try await Task.sleep(for: .seconds(15))
            let delta20 = Int64(rss()) - Int64(baseline)
            print("CLOSE_RSS mode=\(mode) cycle=\(cycle) after20=\(rss()) delta=\(delta20) growth_after5=\(delta20 - delta) collection_nil=\(collection == nil) atlas_nil=\(atlas == nil) image_nil=\(atlasImage == nil)")
            if mode == "icons" || mode == "emojis" {
                XCTAssertLessThanOrEqual(delta20, 30 * 1024 * 1024, "The picker must remain unloaded at 20 seconds")
            }
            withExtendedLifetime((heldController, heldScroll, note)) {}
        }
    }

    private func paint(_ view: NSView) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    private func rss() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }}
        return result == KERN_SUCCESS ? info.resident_size : 0
    }
}
