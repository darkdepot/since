import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class IconPickerPreparationTests: XCTestCase {
    func testTypingKeepsTheCompletedGridAndItsGroupingUntilTheNextSnapshotIsReady() async throws {
        let catalog = IconCatalog.shared
        let smile = try XCTUnwrap(catalog.emojis.first { $0.emoji == "😀" })
        let fire = try XCTUnwrap(catalog.emojis.first { $0.emoji == "🔥" })
        let icons = Array(catalog.icons.prefix(2))
        let suite = "test-picker-query-transition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        for tab in NoteIconTab.allCases {
            // Cover both entering search from grouped results and clearing search.
            for (completedQuery, typedQuery) in [(" ", "next"), ("ready", "")] {
                let started = expectation(description: "query pending \(tab) \(completedQuery)")
                let blocker = PreparationBlocker(started)
                let preparation = NoteIconPickerPreparation(searchSource: { query in
                    if query == typedQuery { blocker.wait() }
                    return .init(query: query, icons: icons, emojis: [smile, fire], iconHint: IconCatalog.defaultIconSearchHint)
                }, emojiSource: { ["😀", "🔥"] }, atlasSource: { nil })
                await preparation.prepareEmojis()
                await preparation.updateQuery(completedQuery)
                let before = MeetNoteIconPicker(recents: recents, tab: tab, query: completedQuery, preparation: preparation)
                let expectedBody = try bodyPixels(before)
                await drainRenderedViewTasks()
                let pending = Task { await preparation.updateQuery(typedQuery) }
                await fulfillment(of: [started], timeout: 3)
                let during = MeetNoteIconPicker(recents: recents, tab: tab, query: typedQuery, preparation: preparation)
                let actualBody = try? bodyPixels(during)
                blocker.release()
                await pending.value
                await drainRenderedViewTasks()
                await preparation.updateQuery(typedQuery)
                XCTAssertTrue(actualBody == expectedBody, "Typing must preserve the completed grid, its labels and grouping, without a spinner")
                XCTAssertEqual(preparation.state.query, typedQuery, "The new snapshot must replace the old one after completion")
            }
        }
    }

    func testTypingKeepsTheCompletedEmptyTitleAndHintUntilTheNextSnapshotIsReady() async throws {
        let suite = "test-picker-empty-transition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for tab in NoteIconTab.allCases {
            let started = expectation(description: "empty query pending \(tab)")
            let blocker = PreparationBlocker(started)
            let preparation = NoteIconPickerPreparation(searchSource: { query in
                if query == "next" { blocker.wait() }
                return .init(query: query, icons: [], emojis: [], iconHint: "Previous prepared hint")
            }, emojiSource: { [] }, atlasSource: { nil })
            await preparation.prepareEmojis()
            await preparation.updateQuery("zzqx")
            let pending = Task { await preparation.updateQuery("next") }
            await fulfillment(of: [started], timeout: 3)
            let text = try? pdfText(MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), tab: tab,
                                                     query: "next", preparation: preparation))
            blocker.release()
            await pending.value
            await drainRenderedViewTasks()
            await preparation.updateQuery("next")
            XCTAssertTrue(text?.contains(tab == .icons ? "No icons for “zzqx”" : "No emoji for “zzqx”") == true,
                          "Empty-state text must use the completed snapshot's query")
            if tab == .icons { XCTAssertTrue(text?.contains("Previous prepared hint") == true) }
        }
    }

    func testHintIsPreparedOffMainOncePerChangedQueryAndRenderingOnlyReadsTheSnapshot() async throws {
        let calls = PreparationCalls()
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            calls.record(query)
            return .init(query: query, icons: [], emojis: [], iconHint: "Prepared English hint")
        }, emojiSource: { [] }, atlasSource: { nil })
        await preparation.prepareEmojis()
        await preparation.updateQuery("квитанция")
        let suite = "test-picker-hint-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), query: "квитанция", preparation: preparation)
        for _ in 0..<3 {
            XCTAssertTrue(try pdfText(picker).contains("Prepared English hint"), "The real picker must render the prepared hint")
        }
        await drainRenderedViewTasks()
        await preparation.updateQuery("квитанция")
        XCTAssertEqual(calls.values, ["квитанция"], "Repeated rendering and unchanged query must not repeat catalog work")
        await preparation.updateQuery("zzqx")
        XCTAssertEqual(calls.values, ["квитанция", "zzqx"])
        XCTAssertFalse(calls.usedMainThread, "Search and hint lookup must execute outside the main thread")
        XCTAssertEqual(preparation.state.query, "zzqx")
    }

    func testClosingPickerOrCancellingItsViewTaskStopsTheGlyphLoopBeforeTheNextCluster() async {
        for closeModel in [true, false] {
            let entered = expectation(description: "first glyph started \(closeModel)")
            let release = DispatchSemaphore(value: 0)
            let visited = PreparationCalls()
            let preparation = NoteIconPickerPreparation(emojiSource: {
                try NoteIconPickerPreparation.renderableIDs(["😀", "🫫", "👍"], isRenderable: { emoji in
                    visited.record(emoji)
                    if emoji == "😀" { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
                    return emoji == "😀"
                })
            })
            let viewTask = Task { await preparation.prepareEmojis() }
            await fulfillment(of: [entered], timeout: 3)
            XCTAssertNil(preparation.state.emojis, "Unfiltered or partial results must never be published")
            if closeModel { preparation.cancel() } else { viewTask.cancel() }
            release.signal()
            await viewTask.value
            XCTAssertEqual(visited.values, ["😀"], "Cancellation must stop work, not only suppress its final assignment")
            XCTAssertFalse(visited.usedMainThread)
            XCTAssertNil(preparation.state.emojis)
            XCTAssertNil(preparation.state.renderableEmojiIDs)
        }
    }

    func testAnOldQueryCannotReplaceTheNewHintEvenIfItsProducerIgnoresCancellation() async {
        let oldStarted = expectation(description: "old query started")
        let release = DispatchSemaphore(value: 0)
        let calls = PreparationCalls()
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            calls.record(query)
            if query == "old" { oldStarted.fulfill(); _ = release.wait(timeout: .now() + 5) }
            return .init(query: query, icons: [], emojis: [], iconHint: query)
        })
        let old = Task { await preparation.updateQuery("old") }
        await fulfillment(of: [oldStarted], timeout: 3)
        await preparation.updateQuery("new")
        release.signal()
        await old.value
        XCTAssertEqual(preparation.state.query, "new")
        XCTAssertEqual(preparation.state.iconHint, "new")
        XCTAssertEqual(calls.values, ["old", "new"])
    }

    func testEmojiSnapshotStaysLoadingUntilIDsExistAndThenContainsOnlyRenderableMatches() async throws {
        let catalog = IconCatalog.shared
        let smile = try XCTUnwrap(catalog.emojis.first { $0.emoji == "😀" })
        let missing = try XCTUnwrap(catalog.emojis.first { $0.emoji == "🫫" })
        let preparation = NoteIconPickerPreparation(searchSource: { query in
            .init(query: query, icons: [], emojis: [smile, missing], iconHint: IconCatalog.defaultIconSearchHint)
        }, emojiSource: { ["😀"] })
        XCTAssertNil(preparation.state.emojis)
        await preparation.updateQuery("face")
        XCTAssertNil(preparation.state.emojis, "The query result alone must not expose unfiltered emoji")
        await preparation.prepareEmojis()
        XCTAssertEqual(preparation.state.emojis?.map(\.emoji), ["😀"])
        XCTAssertEqual(preparation.state.renderableEmojiIDs, ["😀"])
    }

    func testEmojiPreparationShowsTheExistingSpinnerInsteadOfABlankBody() throws {
        let suite = "test-picker-loading-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preparation = NoteIconPickerPreparation(emojiSource: { [] }, atlasSource: { nil })
        defer { preparation.cancel() }
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), tab: .emojis, preparation: preparation)
        let renderer = ImageRenderer(content: picker.environment(\.meetNativeControls, false)
            .environment(\.colorScheme, .dark).frame(width: 412, height: 672))
        renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let background = try XCTUnwrap(bitmap.colorAt(x: 100, y: 350)?.usingColorSpace(.sRGB))
        var ink = 0
        // The body center contains only the loading glyph; tabs and borders are outside.
        for y in 280..<400 { for x in 194..<218 {
            let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            if abs(pixel.redComponent - background.redComponent)
                + abs(pixel.greenComponent - background.greenComponent)
                + abs(pixel.blueComponent - background.blueComponent) > 0.06 { ink += 1 }
        } }
        XCTAssertGreaterThan(ink, 5, "The emoji body must show a visible loading glyph before IDs are prepared")
    }

    /// Lets SwiftUI `.task` blocks enqueued by `ImageRenderer` settle before the
    /// test mutates `preparation` to a new query, so an older render task cannot
    /// cancel or overwrite the next query's generation.
    private func drainRenderedViewTasks() async {
        RunLoop.main.run(mode: .default, before: Date())
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        await Task.yield()
    }

    private func bodyPixels<V: View>(_ view: V) throws -> [UInt8] {
        let width = 412, height = 672
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        try XCTUnwrap(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.meetNativeControls, false)
                .environment(\.colorScheme, .dark).frame(width: CGFloat(width), height: CGFloat(height), alignment: .top))
            renderer.scale = 1
            renderer.render { _, render in render(context) }
        }
        var pixels: [UInt8] = []
        pixels.reserveCapacity((400 - 140) * (398 - 14) * 3)
        // Exclude the editable search field and compare actual rendered grid/labels.
        for y in 140..<400 { for x in 14..<398 {
            let offset = (y * width + x) * 4
            pixels.append(contentsOf: [bytes[offset], bytes[offset + 1], bytes[offset + 2]])
        } }
        return pixels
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

private final class PreparationCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var mainThread = false
    func record(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(value); mainThread = mainThread || Thread.isMainThread
    }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    var usedMainThread: Bool { lock.lock(); defer { lock.unlock() }; return mainThread }
}

// ImageRenderer may start the view task too; all producers share the same gate.
private final class PreparationBlocker: @unchecked Sendable {
    private let condition = NSCondition()
    private let started: XCTestExpectation
    private var notified = false
    private var released = false
    init(_ started: XCTestExpectation) { self.started = started }
    func wait() {
        condition.lock(); defer { condition.unlock() }
        if !notified { notified = true; started.fulfill() }
        let deadline = Date().addingTimeInterval(5)
        while !released { if !condition.wait(until: deadline) { break } }
    }
    func release() {
        condition.lock(); defer { condition.unlock() }
        released = true; condition.broadcast()
    }
}
