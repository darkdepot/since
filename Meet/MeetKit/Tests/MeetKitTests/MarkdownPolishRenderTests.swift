import XCTest
import SwiftUI
import AppKit
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class MarkdownPolishRenderTests: XCTestCase {
    private func render(_ source: String, configuration: MarkdownEditorConfiguration) async throws -> (NSWindow, NSTextView, NSBitmapImageRep) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(source), configuration: configuration,
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size, isEditable: false)
            .frame(width: 805, height: 300, alignment: .top).background(MeetColor.bgMain.color).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 805, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua); window.contentView = host
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let text = try XCTUnwrap(NotesEditorTests().findEditor(host))
        text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent(source.hasPrefix("- ") ? "i202-task.png" : (source.hasPrefix("```") ? "i202-code-\(configuration.codeBlock.languageLabel == nil ? "plain" : "label").png" : "i202-table.png")))
        return (window, text, bitmap)
    }
    func testShortTableRasterFillsTheSevenHundredPointColumn() async throws {
        let c = MeetMarkdownTheme.configuration()
        let (window, text, _) = try await render("| Name | Value |\n| --- | ---: |\n| A | 1 |\n\nTail", configuration: c)
        defer { window.close() }
        var table: NSImage?
        let storage = try XCTUnwrap(text.textStorage)
        storage.enumerateAttribute(.latexImage, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let image = value as? NSImage { table = image }
        }
        XCTAssertEqual(try XCTUnwrap(table).size.width, MeetLayout.content, accuracy: 0.1)
        XCTAssertFalse(TableStyle.default.fillsAvailableWidth)
    }
    func testCheckedTaskRendersAccentFill() async throws {
        let (window, _, bitmap) = try await render("- [x] Done\n\nTail", configuration: MeetMarkdownTheme.configuration())
        defer { window.close() }
        XCTAssertGreaterThan(count(.accentDefault, in: bitmap, width: 45, height: 60), 20,
            "The checked task must paint accent pixels in its checkbox slot")
        XCTAssertNil(MarkdownEditorConfiguration.default.taskCheckbox.checkedFillColor)
    }
    func testFencedLanguageRendersTertiaryCaptionAtTopLeft() async throws {
        let c = MeetMarkdownTheme.configuration()
        let source = "```csv\na,b\n1,2\n```\n\nTail"
        let (window, editor, bitmap) = try await render(source, configuration: c)
        XCTAssertEqual(editor.textStorage?.attribute(.codeLanguageLabel, at: 0, effectiveRange: nil) as? String, "csv")
        defer { window.close() }
        XCTAssertGreaterThan(count(.textTertiary, in: bitmap, width: 120, height: 20), 3)
        var withoutCaption = c; withoutCaption.codeBlock.languageLabel = nil
        let (plainWindow, plainEditor, plain) = try await render(source, configuration: withoutCaption)
        defer { plainWindow.close() }
        XCTAssertNil(plainEditor.textStorage?.attribute(.codeLanguageLabel, at: 0, effectiveRange: nil))
        XCTAssertGreaterThan(count(.textTertiary, in: bitmap, width: 120, height: 20),
                             count(.textTertiary, in: plain, width: 120, height: 20))
        XCTAssertEqual(c.codeBlock.languageLabel?.font.pointSize, 13)
        XCTAssertNil(MarkdownEditorConfiguration.default.codeBlock.languageLabel)
    }
    private func count(_ role: MeetColor, in bitmap: NSBitmapImageRep, width: Int, height: Int) -> Int {
        let target = MeetColor.nsColor(hex: role.hex(dark: true)!).usingColorSpace(.deviceRGB)!
        var matches = 0
        for y in 0..<min(height, bitmap.pixelsHigh) { for x in 0..<min(width, bitmap.pixelsWide) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            if color.alphaComponent > 0.9 && abs(color.redComponent - target.redComponent) < 0.035
                && abs(color.greenComponent - target.greenComponent) < 0.035
                && abs(color.blueComponent - target.blueComponent) < 0.035 { matches += 1 }
        } }
        return matches
    }
}
