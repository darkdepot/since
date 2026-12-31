import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Promise comments rendered in light and dark.
/// MEET_CAPTURE_SCREENSHOTS=1 writes PNGs to $MEET_PROMISES_RENDER_DIR (or TMPDIR/promises-renders).
@MainActor final class PromiseCommentsUITests: XCTestCase {
    func testCommentCardsRepliesAndComposerRenderInBothThemes() throws {
        let promises = PromisesPreview.commentsModel()
        let promise = try XCTUnwrap(promises.selectedPromise)
        let column = PromiseColumn(promises: promises, promise: promise).frame(width: 700).padding(.horizontal, 48).padding(.vertical, 32)
            .background(MeetColor.bgMain.color)
        try capture(column, name: "promises-15-comments-pr6", width: 796, height: 1060)
        let text = try renderedText(PromiseColumn(promises: promises, promise: promise).frame(width: 700))
        for expected in ["Activity", "heard it again at Кофе с Эммой", "You", "Nov 20", "Скинул ссылку на альбом. Подписи пока не все",
                         "Dot", "Nov 21", "Проверил: альбом открыт", "Ок, допишу подписи и закрою.",
                         "Leave a reply…", "Leave a comment…"] {
            XCTAssertTrue(text.contains(expected), "Missing \(expected): \(text)")
        }
        // The mention (Nov 19) comes before the first comment (Nov 20), the reply after the agent's comment.
        let order = ["heard it again", "Скинул ссылку", "Проверил: альбом", "Ок, допишу", "Leave a comment…"].map { text.range(of: $0)?.lowerBound }
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted())
        XCTAssertEqual(order.compactMap { $0 }.count, 5)
        XCTAssertEqual(text.components(separatedBy: "Leave a reply…").count - 1, 1, "only the thread with replies shows its reply field")
    }

    func testEmptyStateIsTheComposerOnlyAndEditedMarkerShows() throws {
        let empty = PromisesPreview.pageModel()
        let promise = try XCTUnwrap(empty.selectedPromise)
        let text = try renderedText(PromiseColumn(promises: empty, promise: promise).frame(width: 700))
        XCTAssertTrue(text.contains("Leave a comment…"))
        XCTAssertFalse(text.contains("Leave a reply…"))
        try capture(PromiseColumn(promises: empty, promise: promise).frame(width: 700).padding(48).background(MeetColor.bgMain.color),
                    name: "promises-16-comments-empty-pr6", width: 796, height: 900, checkContent: false)

        let promises = PromisesPreview.commentsModel()
        let page = try XCTUnwrap(promises.selectedPromise)
        let own = try XCTUnwrap(promises.threads(page).first?.comment)
        XCTAssertTrue(promises.editComment(own, body: "Скинул ссылку. **README** допишу к [понедельнику](https://linear.app/x), а `since-mcp` _уже_ в репо.\n\n- раз\n- два"))
        let edited = try renderedText(PromiseColumn(promises: promises, promise: page).frame(width: 700))
        XCTAssertTrue(edited.contains("(edited)"), edited)
        for expected in ["README", "понедельнику", "since-mcp", "раз", "два"] { XCTAssertTrue(edited.contains(expected), "Missing \(expected)") }
        XCTAssertFalse(edited.contains("**README**"), "markdown is rendered, not shown")
        try capture(PromiseColumn(promises: promises, promise: page).frame(width: 700).padding(48).background(MeetColor.bgMain.color),
                    name: "promises-17-comments-markdown-pr6", width: 796, height: 1160)
    }

    func testCommentCardSurfaceUsesTheCardTokens() throws {
        let promises = PromisesPreview.commentsModel()
        let promise = try XCTUnwrap(promises.selectedPromise)
        for (scheme, card) in [(NSAppearance.Name.aqua, "#ffffff"), (.darkAqua, "#1a1a1b")] {
            let thread = try XCTUnwrap(promises.threads(promise).first)
            let view = PromiseActivitySection(promises: promises, promise: promise).frame(width: 600).padding(20)
                .background(MeetColor.bgMain.color).environment(\.meetNativeControls, false)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: scheme)
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 900)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let expected = MeetColor.nsColor(hex: card)
            var matching = 0
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) { for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.redComponent - expected.redComponent) < 0.02, abs(color.greenComponent - expected.greenComponent) < 0.02,
                   abs(color.blueComponent - expected.blueComponent) < 0.02 { matching += 1 }
            } }
            XCTAssertGreaterThan(matching, 5000, "\(scheme.rawValue): cards and composer on bg/surface (\(thread.comment.body.prefix(8)))")
        }
    }

    // MARK: Helpers

    private func capture<V: View>(_ view: V, name: String, width: CGFloat, height: CGFloat, checkContent: Bool = true) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height, alignment: .top).background(MeetColor.bgMain.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) { for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                        + abs(color.blueComponent - background.blueComponent) > 0.1 { content += 1 }
                } }
                XCTAssertGreaterThan(content, 200, "Blank: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment["MEET_PROMISES_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("promises-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }

    private func renderedText<V: View>(_ view: V) throws -> String {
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
