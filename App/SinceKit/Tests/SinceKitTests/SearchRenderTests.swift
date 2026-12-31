import XCTest
import SwiftUI
import AppKit
import Combine
@testable import MeetKit

@MainActor final class SearchRenderTests: XCTestCase {
    func testSearchStatesRenderAtTopAndWidthInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let database = try MeetDatabase(url: nil)
            for index in 0..<5 {
                _ = try database.save(recording: syntheticRecord("render-\(index)", "2026-11-05T11:00:00Z", title: index == 2 ? "Card fees" : "Providers"), transcript: "The provider has lower card fees but slower payouts")
            }
            let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()), timeZone: .gmt)
            model.openSearch()
            for (name, query) in [("q1", ""), ("q2", "card fees"), ("q3", "quarterly roadmap")] {
                model.searchQuery = query
                if name == "q2" { await waitForResults(model, count: 5) }
                if name == "q3" { await waitForDelivery(model) }
                let image = try capture(SearchScreen(model: model), scheme: scheme, name: name, height: 900)
                let surface = try swatch(.bgSurface, scheme: scheme)
                // Width 640, centered at x720; top140. Border is inside these bounds.
                XCTAssertEqual(pixel(image, 720, 146), surface, name)
                XCTAssertNotEqual(pixel(image, 390, 150), surface, name)
                XCTAssertNotEqual(pixel(image, 1050, 150), surface, name)
                XCTAssertNotEqual(pixel(image, 720, 130), surface, name)
                let panelBottom = name == "q1" ? 232 : name == "q3" ? 352 : 620
                // Real text, icons and surface boundaries must produce several colors.
                var values = Set<[Int]>()
                for y in stride(from: 150, to: panelBottom, by: 2) {
                    for x in stride(from: 410, to: 1030, by: 2) { values.insert(pixel(image, x, y)) }
                }
                XCTAssertGreaterThan(values.count, 20, name)
                if name == "q2" {
                    // search/highlight is translucent, so compare it composited over each row fill.
                    let highlights = try [MeetColor.bgSurface, .bgHover].map { try swatch(.searchHighlight, over: $0, scheme: scheme) }
                    var highlightedPixels = 0
                    for y in 240..<500 { for x in 450..<950 where highlights.contains(pixel(image, x, y)) { highlightedPixels += 1 } }
                    XCTAssertGreaterThan(highlightedPixels, 40, "Title/snippet highlights must be visible")
                }
            }
        }
    }
    func testPendingQueryKeepsListGeometryUntilConfirmedEmptyInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let database = try MeetDatabase(url: nil)
            for index in 0..<5 {
                _ = try database.save(recording: syntheticRecord("pending-render-\(index)", "2026-11-05T11:00:00Z", title: "Card fees"), transcript: "fees")
            }
            let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
            let surface = try swatch(.bgSurface, scheme: scheme)
            model.openSearch(); model.searchQuery = "car"
            XCTAssertTrue(model.searchPending)
            let initial = try capture(SearchScreen(model: model), scheme: scheme, name: "initial-pending", height: 900)
            XCTAssertNotEqual(pixel(initial, 720, 300), surface, "No notes match must not render before the first delivery")
            await waitForDelivery(model)
            model.searchQuery = "card"
            XCTAssertTrue(model.searchPending)
            XCTAssertEqual(model.searchResults.count, 5)
            let pending = try capture(SearchScreen(model: model), scheme: scheme, name: "pending", height: 900)
            XCTAssertEqual(pixel(pending, 720, 500), surface, "Pending query must keep the result list, not collapse to Q3")
            model.searchQuery = "nothing matches"
            await waitForDelivery(model)
            XCTAssertTrue(model.searchResults.isEmpty)
            let empty = try capture(SearchScreen(model: model), scheme: scheme, name: "confirmed-empty", height: 900)
            XCTAssertEqual(pixel(empty, 720, 300), surface)
            XCTAssertNotEqual(pixel(empty, 720, 400), surface, "Confirmed zero results must use the Q3 panel height")
        }
    }
    func testLongResultListStaysAboveBottomMarginAndActuallyScrolls() async throws {
        let database = try MeetDatabase(url: nil)
        for index in 0..<30 {
            _ = try database.save(recording: syntheticRecord("scroll-\(index)", "2026-11-05T11:00:00Z", title: "Card \(index)"), transcript: "fees")
        }
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "card"
        await waitForResults(model, count: 30)
        let host = host(SearchScreen(model: model), scheme: .dark, height: 640)
        let scroll = try XCTUnwrap(scrollViews(host).first)
        // Panel max height 640-140-40=460; footer at560...600; scrim below600.
        let image = try bitmap(host)
        // SwiftUI hosts lazy content outside the NSScrollView document bounds (zero
        // in image-only hosting). Prove scrolling through offset and changed pixels below.
        XCTAssertNotNil(scroll.documentView)
        XCTAssertEqual(pixel(image, 720, 570), try swatch(.bgSurface, scheme: .dark))
        XCTAssertNotEqual(pixel(image, 720, 620), try swatch(.bgSurface, scheme: .dark))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 800))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        XCTAssertNotEqual(image.tiffRepresentation, try bitmap(host).tiffRepresentation)
    }
    func testSearchResultAndGalleryFollowTheSharedTypeScale() throws {
        let expected = MeetType.bodyStrong.lineHeight + 2 + MeetType.footnote.lineHeight + 2 * MeetSpace.s125
        XCTAssertEqual(MeetSearchMetrics.resultHeight, expected, "Search rows must fit the shared title/snippet line heights")
        let row = MeetSearchResult(result: .init(id: UUID(), title: SearchText("Card fees"), snippet: SearchText("A transcript match"), start: "2026-11-05T08:00:00Z"), day: "Today", time: "08:00")
        let host = NSHostingView(rootView: row.frame(width: 624))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.height, expected, "The actual row must fit both lines at the current type scale")
        for sample in MeetComponentSamples.all where sample.family == "Search Result" {
            XCTAssertEqual(sample.height, expected, "Gallery must not clip the shared text scale")
        }
        for sample in MeetComponentSamples.all where sample.family == "Search Count" {
            XCTAssertEqual(sample.height, MeetType.captionStrong.lineHeight + 8)
        }
    }
    func testResultViewportClampsNegativeAvailableHeightToZero() {
        let view = MeetSearchResults(count: 1, maxHeight: -72, scrollRequest: nil) {
            Text("A result that must not expand the viewport").frame(height: 61)
        }.frame(width: 640)
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.height, 0)
    }
    func testNativeFieldRoutesEditingAndKeyboardCommandsToSearchModel() async throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("input-a", "2026-11-05T11:00:00Z", title: "Card fees"), transcript: "fees")
        _ = try database.save(recording: syntheticRecord("input-b", "2026-11-05T11:00:00Z", title: "Card fees"), transcript: "fees")
        let model = MeetModel(source: ImportSource([[]]), database: database, preferences: MemoryFeedPreferences(Date()))
        model.openSearch()
        let input = MeetSearchField(query: Binding(get: { model.searchQuery }, set: { model.searchQuery = $0 }),
            move: model.moveSearchHighlight, open: { model.openSearchResult() }, close: model.closeSearch)
        let coordinator = input.makeCoordinator(), field = NSTextField(), editor = NSTextView()
        field.stringValue = "card"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(model.searchQuery, "card")
        await waitForResults(model, count: 2)
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertEqual(model.highlightedSearchID, model.searchResults[1].id)
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        let selected = model.searchResults[0].id
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(model.selectedID, selected); XCTAssertFalse(model.searchPresented)
        model.openSearch()
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(model.searchPresented)
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
    }
    func testSourcesHaveNoSearchPlaceholderPopoverOrCursor() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file)
            XCTAssertFalse(source.contains("Search is coming soon"), file.lastPathComponent)
            XCTAssertFalse(source.contains("MeetSearchSoonButton"), file.lastPathComponent)
            XCTAssertFalse(source.contains("NSCursor"), file.lastPathComponent)
        }
    }
    private func waitForDelivery(_ model: MeetModel) async {
        let delivered = observedExpectation("current query ready for rendering") { !model.searchPending }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertFalse(model.searchPending)
    }
    private func waitForResults(_ model: MeetModel, count: Int) async {
        let delivered = observedExpectation("Search results ready for rendering") { model.searchResults.count == count }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(model.searchResults.count, count)
    }
    private func host<V: View>(_ view: V, scheme: ColorScheme, height: CGFloat) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme).frame(width: 1440, height: height))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 1440, height: height)
        host.layoutSubtreeIfNeeded()
        return host
    }
    private func capture<V: View>(_ view: V, scheme: ColorScheme, name: String, height: CGFloat) throws -> NSBitmapImageRep {
        let image = try bitmap(host(view, scheme: scheme, height: height))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("search-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
        return image
    }
    private func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }
    private func swatch(_ role: MeetColor, over base: MeetColor, scheme: ColorScheme) throws -> [Int] {
        let image = try bitmap(host(Rectangle().fill(role.color).background(base.color), scheme: scheme, height: 8))
        return pixel(image, 720, 4)
    }
    private func swatch(_ role: MeetColor, scheme: ColorScheme) throws -> [Int] {
        let image = try bitmap(host(Rectangle().fill(role.color), scheme: scheme, height: 8))
        return pixel(image, 720, 4)
    }
    private func pixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(($0 * 255).rounded()) }
    }
    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
}
