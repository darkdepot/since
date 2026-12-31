import XCTest
import SwiftUI
import AppKit
@testable import SinceKit

@MainActor final class NativeLucideCollectionTests: XCTestCase {
    func testEveryLucideAssetHasASmallTintableMaskAndTheCacheReusesIt() throws {
        let cache = LucideGlyphCache()
        for icon in IconCatalog.shared.icons {
            let glyph = try XCTUnwrap(cache.glyph(for: icon), icon.name)
            XCTAssertEqual(glyph.image.width, 32); XCTAssertEqual(glyph.image.height, 32)
            XCTAssertTrue(glyph === cache.glyph(for: icon))
            let context = try canvas()
            glyph.draw(in: context, color: NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 1))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var ink = 0
            for y in 0..<56 { for x in 0..<56 {
                let offset = y * context.bytesPerRow + x * 4
                if bytes[offset + 3] > 0 {
                    ink += 1
                    XCTAssertTrue((12..<44).contains(x) && (12..<44).contains(y), icon.name)
                    if bytes[offset + 3] > 240 {
                        XCTAssertEqual(Double(bytes[offset]) / Double(bytes[offset + 3]), 0.25, accuracy: 0.02)
                        XCTAssertEqual(Double(bytes[offset + 1]) / Double(bytes[offset + 3]), 0.5, accuracy: 0.02)
                        XCTAssertEqual(Double(bytes[offset + 2]) / Double(bytes[offset + 3]), 0.75, accuracy: 0.02)
                    }
                }
            }}
            XCTAssertGreaterThan(ink, 20, icon.name)
            XCTAssertLessThanOrEqual(cache.count, 256)
        }
        XCTAssertEqual(cache.preparationCount, IconCatalog.shared.icons.count)
        cache.removeAll(); XCTAssertEqual(cache.count, 0)
    }

    func testNativeIconsPreserveCurrentSelectionAXAndChangingTintWithoutRerasterizing() throws {
        let controller = IconPickerCollectionController()
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        let sections = [IconPickerSection(id: "group", title: "Meetings", items: [icon])]
        let revision = UUID()
        var selected: String?
        controller.updateIcons(sections: sections, revision: revision, currentIcon: "lucide:\(icon.name):purple", color: .purple,
            activate: { selected = $0.name })
        let item = IconPickerCollectionItem()
        controller.configure(item, at: IndexPath(item: 0, section: 0))
        let first = try XCTUnwrap(item.cell.iconGlyph)
        XCTAssertTrue(item.cell.current)
        XCTAssertEqual(item.cell.accessibilityLabel(), icon.name)
        XCTAssertEqual(item.cell.accessibilityRole(), .button)
        XCTAssertTrue(item.cell.accessibilityPerformPress()); XCTAssertEqual(selected, icon.name)
        controller.updateIcons(sections: sections, revision: revision, currentIcon: nil, color: .teal, activate: { selected = $0.name })
        controller.configure(item, at: IndexPath(item: 0, section: 0))
        XCTAssertFalse(item.cell.current); XCTAssertEqual(item.cell.iconColor, .teal)
        XCTAssertTrue(first === item.cell.iconGlyph)
        XCTAssertEqual(controller.reloadCount, 1); XCTAssertEqual(controller.iconCache.preparationCount, 1)
        XCTAssertNil(controller.cache.atlas)
        controller.close()
        XCTAssertNil(item.cell.iconGlyph); XCTAssertFalse(item.cell.accessibilityPerformPress())
        XCTAssertEqual(controller.iconCache.count, 0)
    }

    func testIconSearchReplacementCancelsThePendingPressAndKeyboardStillActivatesTheNewItem() throws {
        let controller = IconPickerCollectionController(), icons = Array(IconCatalog.shared.icons.prefix(2))
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        var selected: String?
        func show(_ icon: LucideIcon) {
            controller.updateIcons(sections: [.init(id: "results", title: nil, items: [icon])], revision: UUID(), currentIcon: nil,
                color: .purple, activate: { selected = $0.name })
            scroll.tile(); controller.collection.layoutSubtreeIfNeeded(); controller.collection.collectionViewLayout?.prepare()
        }
        show(icons[0])
        let frame = try XCTUnwrap(controller.collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let point = controller.collection.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0.1,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        controller.collection.mouseDown(with: down); show(icons[1]); controller.collection.mouseUp(with: up)
        XCTAssertNil(selected)
        controller.collection.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        controller.collection.keyDown(with: enter)
        XCTAssertEqual(selected, icons[1].name)
    }

    func testSwitchingTabsAndClosingReleasesInactiveGlyphsEvenWithRetainedCells() throws {
        let image = try XCTUnwrap(try canvas().makeImage())
        let cache = EmojiGlyphCache(atlasSource: { nil }, fallback: { _ in PreparedEmojiGlyph(image: image) })
        let controller = IconPickerCollectionController(cache: cache)
        let scroll = controller.makeScrollView()
        defer { controller.close(); scroll.documentView = nil }
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        let icon = try XCTUnwrap(IconCatalog.shared.icons.first)
        let item = IconPickerCollectionItem(), path = IndexPath(item: 0, section: 0)
        controller.update(sections: [.init(id: "emoji", title: nil, items: [emoji])], revision: UUID(), currentIcon: nil, activate: { _ in })
        controller.configure(item, at: path)
        weak var oldEmoji = item.cell.glyph
        XCTAssertNotNil(oldEmoji)
        controller.updateIcons(sections: [.init(id: "icons", title: nil, items: [icon])], revision: UUID(), currentIcon: nil,
            color: .blue, activate: { _ in })
        XCTAssertNil(oldEmoji); XCTAssertNil(item.cell.glyph); XCTAssertEqual(cache.count, 0)
        controller.configure(item, at: path)
        weak var oldIcon = item.cell.iconGlyph
        XCTAssertNotNil(oldIcon)
        controller.update(sections: [.init(id: "emoji", title: nil, items: [emoji])], revision: UUID(), currentIcon: nil, activate: { _ in })
        XCTAssertNil(oldIcon); XCTAssertNil(item.cell.iconGlyph); XCTAssertEqual(controller.iconCache.count, 0)
        controller.configure(item, at: path)
        controller.close()
        XCTAssertNil(item.cell.glyph); XCTAssertNil(item.cell.iconGlyph)
        XCTAssertEqual(cache.count, 0); XCTAssertEqual(controller.iconCache.count, 0)
    }

    private func canvas() throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8, bytesPerRow: 224,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        return context
    }
}
