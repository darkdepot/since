import XCTest
import AppKit
@testable import SinceKit

@MainActor final class PickerLayerRenderingTests: XCTestCase {
    func testAnAlreadyRasterizedEmojiIsTheLayerContentsAndKeepsItsOrientation() throws {
        let context = try canvas()
        context.setFillColor(NSColor.red.cgColor); context.fill(CGRect(x: 12, y: 28, width: 32, height: 16))
        context.setFillColor(NSColor.blue.cgColor); context.fill(CGRect(x: 12, y: 12, width: 32, height: 16))
        let image = try XCTUnwrap(context.makeImage())
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        let cell = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        cell.configure(emoji: emoji, glyph: PreparedEmojiGlyph(image: image), current: false, press: {})
        cell.wantsLayer = true
        let rep = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: rep)
        // Geometry/orientation assertions also run on the previous drawRect backend.
        let top = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh * 3 / 8)?.usingColorSpace(.sRGB))
        let bottom = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh * 5 / 8)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(top.redComponent, 0.95); XCTAssertLessThan(top.blueComponent, 0.05)
        XCTAssertGreaterThan(bottom.blueComponent, 0.95); XCTAssertLessThan(bottom.redComponent, 0.05)
        XCTAssertTrue(cell.wantsUpdateLayer, "The grid must reuse the already rasterized image instead of drawing it into another backing store")
        XCTAssertTrue((cell.layer?.contents as AnyObject?) === image)
        cell.clear()
        XCTAssertNil(cell.layer?.contents)
    }

    func testLayerStateChangesReuseTheEmojiBitmapAndPreserveTheActiveBackgroundInBothThemes() throws {
        let image = try XCTUnwrap(try canvas().makeImage())
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        for (name, expected) in [(NSAppearance.Name.aqua, [236,236,237]), (.darkAqua, [44,45,47])] {
            let cell = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
            cell.appearance = try XCTUnwrap(NSAppearance(named: name)); cell.wantsLayer = true
            cell.configure(emoji: emoji, glyph: PreparedEmojiGlyph(image: image), current: true, press: {})
            cell.updateLayer()
            let background = try XCTUnwrap(cell.layer?.backgroundColor)
            let color = try XCTUnwrap(NSColor(cgColor: background)?.usingColorSpace(.sRGB))
            for (actual, value) in zip([color.redComponent,color.greenComponent,color.blueComponent], expected) {
                XCTAssertEqual(actual, CGFloat(value)/255, accuracy: 0.005)
            }
            XCTAssertEqual(cell.layer?.cornerRadius, 6)
            XCTAssertTrue((cell.layer?.contents as AnyObject?) === image)
            cell.current = false; cell.hovered = true; cell.updateLayer()
            XCTAssertTrue((cell.layer?.contents as AnyObject?) === image)
            cell.hovered = false; cell.updateLayer()
            XCTAssertEqual(cell.layer?.backgroundColor?.alpha, 0)
            cell.clear(); cell.updateLayer(); XCTAssertNil(cell.layer?.contents)
        }
    }

    func testLucideLayerTintIsSharedAcrossCellsAndOnlyChangesWhenTheColorChanges() throws {
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        let cache = LucideGlyphCache()
        let glyph = try XCTUnwrap(cache.glyph(for: icon))
        let first = IconPickerCellView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        let second = IconPickerCellView(frame: first.frame)
        for cell in [first, second] {
            cell.wantsLayer = true
            cell.configure(icon: icon, glyph: glyph, color: .purple, current: false, press: {})
            cell.updateLayer()
        }
        let purple = try XCTUnwrap(first.layer?.contents as AnyObject?)
        XCTAssertTrue((second.layer?.contents as AnyObject?) === purple)
        first.hovered = true; first.keyboardSelected = true; first.updateLayer()
        XCTAssertTrue((first.layer?.contents as AnyObject?) === purple)
        first.iconColor = .teal; first.updateLayer()
        let contents = try XCTUnwrap(first.layer?.contents)
        guard CFGetTypeID(contents as AnyObject) == CGImage.typeID else {
            XCTFail("The layer must reuse a CGImage resource"); return
        }
        let cyan = contents as! CGImage
        XCTAssertFalse(cyan === purple)
        XCTAssertEqual(cyan.width, 56); XCTAssertEqual(cyan.height, 56)
        let bytes = try XCTUnwrap(cyan.dataProvider?.data)
        let pointer = try XCTUnwrap(CFDataGetBytePtr(bytes))
        var ink = 0
        for y in 0..<56 { for x in 0..<56 {
            if pointer[y * cyan.bytesPerRow + x * 4 + 3] > 240 {
                ink += 1
                XCTAssertTrue((12..<44).contains(x) && (12..<44).contains(y))
                let alpha = Double(pointer[y * cyan.bytesPerRow + x * 4 + 3])
                XCTAssertEqual(Double(pointer[y * cyan.bytesPerRow + x * 4]) / alpha, Double(0x26) / 255, accuracy: 0.02)
                XCTAssertEqual(Double(pointer[y * cyan.bytesPerRow + x * 4 + 1]) / alpha, Double(0xb5) / 255, accuracy: 0.02)
                XCTAssertEqual(Double(pointer[y * cyan.bytesPerRow + x * 4 + 2]) / alpha, Double(0xce) / 255, accuracy: 0.02)
            }
        } }
        XCTAssertGreaterThan(ink, 10)
        first.clear(); second.clear(); cache.removeAll()
        XCTAssertNil(first.layer?.contents); XCTAssertNil(second.layer?.contents); XCTAssertEqual(cache.count, 0)
    }

    func testNoAtlasFallbackRendersOneLayerImagePerPreparedGlyph() throws {
        let glyph = PreparedEmojiGlyph("😀")
        XCTAssertNil(glyph.image, "The missing-resource path must remain the CoreText fallback")
        let first = try XCTUnwrap(glyph.imageForLayer())
        XCTAssertTrue(first === glyph.imageForLayer())
        XCTAssertEqual(first.width, 56); XCTAssertEqual(first.height, 56)
        let bytes = try XCTUnwrap(first.dataProvider?.data)
        XCTAssertTrue((0..<56).contains { y in (0..<56).contains { x in CFDataGetBytePtr(bytes)![y * first.bytesPerRow + x * 4 + 3] > 0 } })
    }

    private func canvas() throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8, bytesPerRow: 224,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }
}
