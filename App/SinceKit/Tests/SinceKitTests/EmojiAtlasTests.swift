import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import MeetKit

@MainActor final class EmojiAtlasTests: XCTestCase {
    func testTheGridUsesOneAtlasImageAcrossDifferentEmojiInsteadOfAllocatingAnImagePerGlyph() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) })
        defer { cache.removeAll() }
        let first = try XCTUnwrap(cache.glyph(for: "😀")), second = try XCTUnwrap(cache.glyph(for: "🔥"))
        let atlas = try XCTUnwrap(cache.atlas)
        XCTAssertTrue(first.image === atlas.image, "The layer must crop the shared bitmap with texture coordinates")
        XCTAssertTrue(second.image === atlas.image, "Different emoji must not create distinct CGImage/upload resources")
    }

    func testLayerTextureCoordinatesKeepEachAtlasCellAndItsColors() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) })
        defer { cache.removeAll() }
        for (value, expected) in [("😀", [1.0,0,0]), ("🔥", [0.0,1,0]), ("👍", [0.0,0,1])] {
            let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == value })
            let cell = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
            cell.configure(emoji: emoji, glyph: try XCTUnwrap(cache.glyph(for: value)), current: false, press: {})
            cell.wantsLayer = true
            cell.updateLayer()
            let context = try bitmap(width: 56, height: 56)
            context.scaleBy(x: 2, y: 2)
            cell.layer?.render(in: context)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for (channel, value) in expected.enumerated() {
                XCTAssertEqual(Double(bytes[28 * context.bytesPerRow + 28 * 4 + channel]) / 255, value, accuracy: 0.005)
            }
            XCTAssertTrue((cell.layer?.contents as AnyObject?) === cache.atlas?.image)
            cell.clear(); XCTAssertNil(cell.layer?.contents)
        }
    }

    func testACachedCropOwnsOnlyItsCellPixelsInsteadOfRetainingTheFullAtlasProvider() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let atlas = try EmojiAtlas(directory: directory)
        let glyph = try XCTUnwrap(atlas.glyph(for: "😀"))
        let data = try XCTUnwrap(glyph.dataProvider?.data)
        XCTAssertEqual(CFDataGetLength(data), 56 * 56 * 4,
            "A render backend retaining a small crop must not keep the entire atlas bitmap alive")
    }

    func testAtlasCropsHaveTheRightColorsAndRepeatedPaintingDoesNotUseTheFontFallback() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var loads = 0, fallbacks = 0
        let cache = EmojiGlyphCache(atlasSource: { loads += 1; return try? EmojiAtlas(directory: directory) },
            fallback: { fallbacks += 1; return PreparedEmojiGlyph($0) })
        defer { cache.removeAll() }
        for (emoji, expected) in [("😀", [1.0, 0, 0]), ("🔥", [0.0, 1, 0]), ("👍", [0.0, 0, 1])] {
            let glyph = try XCTUnwrap(cache.glyph(for: emoji))
            XCTAssertNotNil(glyph.image)
            for _ in 0..<5 {
                XCTAssertTrue(glyph === cache.glyph(for: emoji))
                let context = try bitmap(width: 56, height: 56)
                context.scaleBy(x: 2, y: 2)
                glyph.draw(in: context)
                // The context already stores sRGB. Avoid a second conversion through
                // NSBitmapImageRep's device/display color space when reading its pixels.
                let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                let offset = 28 * context.bytesPerRow + 28 * 4
                for channel in 0..<3 {
                    XCTAssertEqual(Double(bytes[offset + channel]) / 255, expected[channel], accuracy: 0.005)
                }
                XCTAssertEqual(bytes[offset + 3], 255)
            }
        }
        XCTAssertEqual(loads, 1); XCTAssertEqual(fallbacks, 0); XCTAssertEqual(cache.preparationCount, 3)
        XCTAssertEqual(EmojiAtlasManifest.fontPoints, 20); XCTAssertEqual(EmojiAtlasManifest.scale, 2)
        XCTAssertEqual(CGFloat(EmojiAtlasManifest.fontPoints), MeetSize.iconLg)
        XCTAssertEqual(CGFloat(EmojiAtlasManifest.cellPoints), MeetIconPickerMetrics.cell)
    }

    func testTheCropCacheNeverExceeds256EvenIfTheCallerRequestsMore() throws {
        let entries = Dictionary(uniqueKeysWithValues: (0..<300).map {
            ("entry\($0)", EmojiAtlasManifest.Rect(x: 0, y: 0, width: 56, height: 56))
        })
        let directory = try fixture(entries: entries)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EmojiGlyphCache(capacity: 1000, atlasSource: { try? EmojiAtlas(directory: directory) })
        defer { cache.removeAll() }
        for index in 0..<300 { XCTAssertNotNil(cache.glyph(for: "entry\(index)")) }
        XCTAssertEqual(cache.count, 256)
        XCTAssertEqual(cache.preparationCount, 300)
        let hit = try XCTUnwrap(cache.glyph(for: "entry299"))
        XCTAssertTrue(hit === cache.glyph(for: "entry299")); XCTAssertEqual(cache.preparationCount, 300)
        XCTAssertNotNil(cache.glyph(for: "entry0"))
        XCTAssertEqual(cache.preparationCount, 301); XCTAssertEqual(cache.count, 256)
    }

    func testMissingAtlasEntriesAreRemovedFromSectionsAndNeverFallBackToCoreText() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var fallbacks = 0
        let cache = EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) },
            fallback: { fallbacks += 1; return PreparedEmojiGlyph($0) })
        let controller = IconPickerCollectionController(cache: cache)
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        let values = try ["😀", "🎉"].map { value in try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == value }) }
        controller.update(sections: [.init(id: "results", title: nil, items: values)], revision: UUID(), currentIcon: nil, activate: { _ in })
        XCTAssertEqual(controller.sections.flatMap(\.items).map(\.emoji), ["😀"])
        XCTAssertNil(cache.glyph(for: "🎉")); XCTAssertEqual(fallbacks, 0)
    }

    func testDuplicateEmojiInRecentsAndItsGroupSharesAnImageButKeepsBothAccessibilityActions() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = IconPickerCollectionController(cache: EmojiGlyphCache(atlasSource: { try? EmojiAtlas(directory: directory) }))
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        var selected: [String] = []
        controller.update(sections: [.init(id: "recent", title: "Frequently used", items: [emoji]),
            .init(id: "group", title: "Smileys & People", items: [emoji])], revision: UUID(), currentIcon: nil,
            activate: { selected.append($0.emoji) })
        let items = (0..<2).map { section -> IconPickerCollectionItem in
            let item = IconPickerCollectionItem(); controller.configure(item, at: IndexPath(item: 0, section: section)); return item
        }
        XCTAssertTrue(items[0].cell.glyph === items[1].cell.glyph)
        for item in items {
            XCTAssertEqual(item.cell.accessibilityLabel(), emoji.englishName)
            XCTAssertTrue(item.cell.accessibilityPerformPress())
        }
        XCTAssertEqual(selected, ["😀", "😀"]); XCTAssertEqual(controller.cache.preparationCount, 1)
    }

    func testCloseReleasesTheAtlasAndEveryCropEvenWhileTheControllerAndPooledCellsAreRetained() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var loads = 0
        let cache = EmojiGlyphCache(atlasSource: { loads += 1; return try? EmojiAtlas(directory: directory) })
        let controller = IconPickerCollectionController(cache: cache)
        let scroll = controller.makeScrollView()
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        controller.update(sections: [.init(id: "all", title: nil, items: [emoji])], revision: UUID(), currentIcon: nil, activate: { _ in })
        let items = (0..<20).map { _ -> IconPickerCollectionItem in
            let item = IconPickerCollectionItem(); controller.configure(item, at: IndexPath(item: 0, section: 0)); return item
        }
        weak var atlas = cache.atlas
        weak var image = cache.atlas?.image
        weak var glyph = items.first?.cell.glyph
        XCTAssertNotNil(atlas); XCTAssertNotNil(image); XCTAssertNotNil(glyph)
        controller.close(); scroll.documentView = nil
        XCTAssertEqual(cache.count, 0); XCTAssertNil(cache.atlas)
        XCTAssertNil(atlas); XCTAssertNil(image); XCTAssertNil(glyph)
        for item in items { XCTAssertNil(item.cell.glyph); XCTAssertFalse(item.cell.accessibilityPerformPress()) }
        XCTAssertNil(controller.collection)
        XCTAssertEqual(loads, 1)
        XCTAssertNotNil(cache.glyph(for: "😀")); XCTAssertEqual(loads, 2)
        XCTAssertNotNil(cache.atlas)
        cache.removeAll(); XCTAssertNil(cache.atlas)
    }

    func testMissingResourcesUseTheExistingFontFallbackAndCacheIt() throws {
        var loads = 0, fallbacks = 0
        let cache = EmojiGlyphCache(atlasSource: { loads += 1; return nil },
            fallback: { fallbacks += 1; return PreparedEmojiGlyph($0) })
        let first = try XCTUnwrap(cache.glyph(for: "😀"))
        XCTAssertNil(first.image); XCTAssertTrue(first === cache.glyph(for: "😀"))
        XCTAssertEqual(loads, 1); XCTAssertEqual(fallbacks, 1)
        cache.removeAll(); XCTAssertNotNil(cache.glyph(for: "😀"))
        XCTAssertEqual(loads, 2); XCTAssertEqual(fallbacks, 2)
    }

    func testPickerReusesTheBuildTimePredicateResultWithoutStartingTheSystemFontScan() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var fallbackCalls = 0
        let ids = try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
            fallbackCalls += 1; return ["🎉"]
        }
        XCTAssertEqual(ids, ["😀", "🔥", "👍"])
        XCTAssertEqual(fallbackCalls, 0)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("atlas.png"))
        XCTAssertEqual(try NoteIconPickerPreparation.pickerRenderableIDs(atlasDirectory: directory) {
            fallbackCalls += 1; return ["🎉"]
        }, ["🎉"])
        XCTAssertEqual(fallbackCalls, 1, "No atlas resources must retain the real CoreText fallback")
    }

    func testInvalidRectanglesAndIncompatibleMetricsAreRejectedBeforeCropping() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        for rect in [EmojiAtlasManifest.Rect(x: -1, y: 0, width: 56, height: 56),
                     .init(x: 100, y: 0, width: 56, height: 56), .init(x: 0, y: 0, width: 55, height: 56)] {
            try writeManifest(directory, entries: ["😀": rect])
            XCTAssertThrowsError(try EmojiAtlas(directory: directory))
        }
        try writeManifest(directory, entries: ["😀": .init(x: 0, y: 0, width: 56, height: 56)], scale: 1)
        XCTAssertThrowsError(try EmojiAtlas(directory: directory))
    }

    func testBundleLookupUsesTheAppResourcesEmojiAtlasDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EmojiAtlasBundle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Fixture.bundle/Contents")
        let resources = contents.appendingPathComponent("Resources")
        let source = try fixture()
        defer { try? FileManager.default.removeItem(at: source) }
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: resources.appendingPathComponent("EmojiAtlas"))
        let plist = ["CFBundleIdentifier": "io.darkdepot.EmojiAtlasFixture", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: root.appendingPathComponent("Fixture.bundle")))
        XCTAssertNotNil(EmojiAtlas.bundled(in: bundle)?.glyph(for: "😀"))
    }

    private func bitmap(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func fixture(entries: [String: EmojiAtlasManifest.Rect]? = nil) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("EmojiAtlas-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let context = try bitmap(width: 112, height: 112)
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for (rect, color) in [(CGRect(x: 0, y: 56, width: 56, height: 56), CGColor(colorSpace: sRGB, components: [1, 0, 0, 1])!),
                              (CGRect(x: 56, y: 56, width: 56, height: 56), CGColor(colorSpace: sRGB, components: [0, 1, 0, 1])!),
                              (CGRect(x: 0, y: 0, width: 56, height: 56), CGColor(colorSpace: sRGB, components: [0, 0, 1, 1])!)] {
            context.setFillColor(color); context.fill(rect)
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(directory.appendingPathComponent("atlas.png") as CFURL,
            UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try writeManifest(directory, entries: entries ?? ["😀": .init(x: 0, y: 0, width: 56, height: 56),
            "🔥": .init(x: 56, y: 0, width: 56, height: 56), "👍": .init(x: 0, y: 56, width: 56, height: 56)])
        return directory
    }

    private func writeManifest(_ directory: URL, entries: [String: EmojiAtlasManifest.Rect], scale: Int = 2) throws {
        try JSONEncoder().encode(EmojiAtlasManifest(version: 1, fontPoints: 20, scale: scale, cellPoints: 28, entries: entries))
            .write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }
}
