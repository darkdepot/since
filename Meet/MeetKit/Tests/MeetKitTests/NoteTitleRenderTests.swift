import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class NoteTitleRenderTests: XCTestCase {
    func testNativeHeaderTitleInkMatchesRestingTextExactlyInBothThemes() async throws {
        _ = NSApplication.shared
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let resting = try await capture(renaming: false, scheme: scheme)
            let editing = try await capture(renaming: true, scheme: scheme)
            XCTAssertEqual(editing.active, resting.active, "Field editor must keep the resting glyph frame: \(scheme)")
            XCTAssertEqual(editing.inactive, resting.active, "NSTextField cell must keep the resting glyph frame: \(scheme)")
        }
    }

    // SwiftUI must resolve its display scale at 2x too; scaling a 1x window
    // bitmap alone compares differently rasterized fonts instead of glyph positions.
    private final class RetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private func capture(renaming: Bool, scheme: ColorScheme) async throws -> (active: CGRect, inactive: CGRect) {
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let title = "Встреча Quarry"
        let view = MeetNoteHeader(title: title, date: "Nov 10 · 14:00", renaming: renaming, titleDraft: .constant(title))
            .environment(\.meetNativeControls, true).environment(\.colorScheme, scheme)
            .frame(width: 700, height: 200, alignment: .topLeading).padding(20).background(MeetColor.bgMain.color)
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        let window = RetinaWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 240), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host
        defer { window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 740, height: 240)
        host.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        host.layoutSubtreeIfNeeded()
        let editor = findEditor(host)
        if renaming {
            let native = try XCTUnwrap(editor, "The production native editor must be present")
            XCTAssertTrue(native.isDescendant(of: host), "Capture must include the real native editor")
            XCTAssertTrue(window.firstResponder === native, "The native editor must own focus")
        } else { XCTAssertNil(editor) }
        let active = try titleInk(host, scheme: scheme, name: renaming ? "editor" : "resting")
        window.makeFirstResponder(nil)
        host.layoutSubtreeIfNeeded()
        let inactive = try titleInk(host, scheme: scheme, name: renaming ? "cell" : "resting-inactive")
        return (active, inactive)
    }
    private func findEditor(_ view: NSView) -> MeetInPlaceTextView.TextView? {
        if let editor = view as? MeetInPlaceTextView.TextView { return editor }
        return view.subviews.compactMap { findEditor($0) }.first
    }
    private func titleInk(_ host: NSView, scheme: ColorScheme, name: String) throws -> CGRect {
        let scale = 2
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale,
            pixelsHigh: Int(host.bounds.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        // Title-only crop: Details/tabs start below it; purple caret is not neutral text ink.
        for y in 64 * scale..<112 * scale { for x in 16 * scale..<400 * scale {
            guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let low = min(c.redComponent, c.greenComponent, c.blueComponent)
            let high = max(c.redComponent, c.greenComponent, c.blueComponent)
            let text = scheme == .dark ? low > 0.55 : high < 0.45
            if text && high - low < 0.08 && c.alphaComponent > 0.9 {
                minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
            }
        } }
        XCTAssertGreaterThan(maxX, minX, "Title glyphs must actually render: \(scheme)/\(name)")
        let rect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        print("title ink 2x \(scheme)/\(name): \(rect)")
        if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("note-title-baseline")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("\(scheme)-\(name).png"))
        }
        return rect
    }
}
