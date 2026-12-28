import XCTest
import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
@testable import MeetKit

@MainActor final class BackgroundEmojiAtlasTests: XCTestCase {
    func testMainActorOpenInstallsTheBackgroundDecodedAtlasWithoutDecodingAgain() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = AtlasDecodeCalls()
        let emoji = try XCTUnwrap(IconCatalog.shared.emojis.first { $0.emoji == "😀" })
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            .init(query: query, icons: [], emojis: [emoji], iconHint: "")
        }, emojiSource: { ["😀"] }, atlasSource: { try calls.decode(directory) })
        await preparation.prepareEmojis()
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls.usedMainThread, "The ImageIO decoder must not run on the MainActor open path")
        let atlas = try XCTUnwrap(preparation.atlas)

        let suite = "test-background-atlas-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: AnyView(MeetNoteIconPicker(recents: RecentIcons(defaults: defaults),
            tab: .emojis, preparation: preparation).environment(\.meetNativeControls, false)))
        host.frame.size = NSSize(width: 412, height: 640)
        defer {
            host.rootView = AnyView(EmptyView()); host.layoutSubtreeIfNeeded(); preparation.cancel()
        }
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
        let collection = try XCTUnwrap(findCollection(host))
        let controller = try XCTUnwrap(collection.dataSource as? IconPickerCollectionController)
        XCTAssertTrue(controller.cache.atlas === atlas, "The real picker must hand off the decoded image, not load a second one")
        XCTAssertEqual(calls.count, 1, "Opening/rendering the native grid must not decode again")
        let item = IconPickerCollectionItem()
        controller.configure(item, at: IndexPath(item: 0, section: 0))
        XCTAssertEqual(item.cell.emoji?.emoji, "😀")
        XCTAssertTrue(item.cell.glyph?.image === atlas.image)
        XCTAssertNotNil(item.cell.glyph?.imageForLayer(), "Ready cells must not remain empty")
        controller.close()
    }

    func testSectionsStayLoadingWhileDecodeIsPendingAndUseTheLatestQueryWhenReady() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let entered = expectation(description: "atlas decode started")
        let release = DispatchSemaphore(value: 0)
        let calls = AtlasDecodeCalls()
        let preparation = NoteIconPickerPreparation(emojiSource: { ["😀"] }, atlasSource: {
            entered.fulfill(); _ = release.wait(timeout: .now() + 5)
            return try calls.decode(directory)
        })
        let pending = Task { await preparation.prepareEmojis() }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertNil(preparation.atlas)
        XCTAssertNil(preparation.state.emojiSections)
        XCTAssertNil(preparation.state.renderableEmojiIDs)
        await preparation.updateQuery("face")
        await preparation.updateRecents(icons: [], emojis: ["😀"])
        XCTAssertNil(preparation.state.emojiSections, "Query/recents must not expose cells before the image is decoded")
        release.signal(); await pending.value
        XCTAssertEqual(preparation.state.query, "face")
        XCTAssertEqual(preparation.state.emojis?.map(\.emoji), ["😀"])
        XCTAssertNotNil(preparation.atlas)
        XCTAssertEqual(preparation.state.emojiSections?.flatMap(\.items).map(\.emoji), ["😀"])
        XCTAssertFalse(calls.usedMainThread)
        preparation.cancel()
    }

    func testCloseOrViewTaskCancellationRejectsAndReleasesAnUncooperativeLateDecoder() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        for closeModel in [true, false] {
            let entered = expectation(description: "uncooperative decode started \(closeModel)")
            let release = DispatchSemaphore(value: 0)
            let calls = AtlasDecodeCalls()
            let preparation = NoteIconPickerPreparation(emojiSource: { ["😀"] }, atlasSource: {
                entered.fulfill(); _ = release.wait(timeout: .now() + 5)
                return try calls.decode(directory) // Ignores cancellation, like an in-flight ImageIO decode.
            })
            let pending = Task { await preparation.prepareEmojis() }
            await fulfillment(of: [entered], timeout: 3)
            if closeModel { preparation.cancel() } else { pending.cancel() }
            release.signal(); await pending.value
            autoreleasepool {}
            XCTAssertNil(preparation.atlas)
            XCTAssertNil(preparation.state.renderableEmojiIDs)
            XCTAssertNil(preparation.state.emojiSections)
            XCTAssertFalse(calls.hasLiveAtlas, "A cancelled result must not retain the decoded bitmap")
            XCTAssertEqual(calls.count, 1); XCTAssertFalse(calls.usedMainThread)
        }
    }

    func testCloseReleasesThePreparedImageWithARetainedCoordinatorAndReopenDecodesOnceMore() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = AtlasDecodeCalls()
        let preparation = NoteIconPickerPreparation(emojiSource: { ["😀"] }, atlasSource: { try calls.decode(directory) })
        let controller = IconPickerCollectionController()
        let scroll = controller.makeScrollView()
        let item = IconPickerCollectionItem()
        await preparation.prepareEmojis()
        weak var atlas = preparation.atlas
        weak var image = preparation.atlas?.image
        try autoreleasepool {
            controller.cache.usePreparedAtlas(preparation.atlas)
            controller.update(sections: try XCTUnwrap(preparation.state.emojiSections), revision: preparation.state.revision,
                currentIcon: nil, activate: { _ in })
            controller.configure(item, at: IndexPath(item: 0, section: 0))
            item.cell.wantsLayer = true; item.cell.updateLayer()
            XCTAssertNotNil(item.cell.layer?.contents)
            controller.close(); preparation.cancel()
            CATransaction.flush()
        }
        XCTAssertNil(atlas); XCTAssertNil(image)
        XCTAssertFalse(calls.hasLiveAtlas)
        XCTAssertNil(scroll.documentView); XCTAssertNil(item.cell.layer?.contents)
        XCTAssertEqual(controller.cache.count, 0)
        XCTAssertNil(controller.cache.atlas)
        await preparation.prepareEmojis()
        XCTAssertNotNil(preparation.atlas)
        XCTAssertEqual(calls.count, 2); XCTAssertFalse(calls.usedMainThread)
        preparation.cancel()
    }

    func testMissingAtlasKeepsTheFontFallbackAfterBackgroundPreparation() async throws {
        let calls = AtlasDecodeCalls()
        let preparation = NoteIconPickerPreparation(emojiSource: { ["😀"] }, atlasSource: {
            calls.recordMissingResource(); return nil
        })
        await preparation.prepareEmojis()
        XCTAssertFalse(calls.usedMainThread); XCTAssertEqual(calls.count, 1)
        XCTAssertNil(preparation.atlas); XCTAssertNotNil(preparation.state.emojiSections)
        let cache = EmojiGlyphCache()
        cache.usePreparedAtlas(preparation.atlas)
        let glyph = try XCTUnwrap(cache.glyph(for: "😀"))
        XCTAssertNil(glyph.image)
        XCTAssertNotNil(glyph.imageForLayer())
        cache.removeAll(); preparation.cancel()
    }

    private func findCollection(_ view: NSView) -> IconPickerCollection? {
        if let collection = view as? IconPickerCollection { return collection }
        return view.subviews.lazy.compactMap(findCollection).first
    }

    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BackgroundEmojiAtlas-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: 56, height: 56, bitsPerComponent: 8, bytesPerRow: 224,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 56, height: 56))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(directory.appendingPathComponent("atlas.png") as CFURL,
            UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try JSONEncoder().encode(EmojiAtlasManifest(version: 1, fontPoints: 20, scale: 2, cellPoints: 28,
            entries: ["😀": .init(x: 0, y: 0, width: 56, height: 56)]))
            .write(to: directory.appendingPathComponent("manifest.json"))
        return directory
    }
}

private final class AtlasDecodeCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0, main = false
    private weak var created: EmojiAtlas?
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    var usedMainThread: Bool { lock.lock(); defer { lock.unlock() }; return main }
    var hasLiveAtlas: Bool { lock.lock(); defer { lock.unlock() }; return created != nil }
    func decode(_ directory: URL) throws -> EmojiAtlas {
        let atlas = try EmojiAtlas(directory: directory)
        lock.lock(); defer { lock.unlock() }
        calls += 1; main = main || Thread.isMainThread; created = atlas
        return atlas
    }
    func recordMissingResource() {
        lock.lock(); defer { lock.unlock() }
        calls += 1; main = main || Thread.isMainThread
    }
}
