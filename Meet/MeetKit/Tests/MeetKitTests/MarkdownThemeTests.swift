import XCTest
import AppKit
import CoreText
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class MarkdownThemeTests: XCTestCase {
    func styled(_ text: String, configuration: MarkdownEditorConfiguration) -> NSAttributedString {
        _ = NSApplication.shared
        let base = TextStylingService.makeBaseFontAndStyle(fontName: "Helvetica", fontSize: 16, configuration: configuration)
        let out = NSMutableAttributedString(string: text, attributes: [.font: base.font, .paragraphStyle: base.style])
        let ranges = MarkdownStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16,
            caretLocation: -1, activeTokenIndices: [], configuration: configuration)
        TextStylingService.applyStyledRanges(ranges, paragraphs: [NSRange(location: 0, length: out.length)],
            baseAttributes: [.font: base.font, .paragraphStyle: base.style], to: out)
        return out
    }
    func testAbsoluteHeadingAndParagraphMetricsAreIndependentAndFirstBlockHasNoTopGap() throws {
        var c = MarkdownEditorConfiguration()
        c.paragraph = .init(spacing: 12, lineHeight: 24, tracking: -0.176)
        c.headings = .init(typography: [
            .init(fontSize: 20, fontWeight: .semibold, lineHeight: 28, tracking: -0.34, topSpacing: 24, bottomSpacing: 8),
            .init(fontSize: 18, fontWeight: .semibold, lineHeight: 24, tracking: -0.252, topSpacing: 20, bottomSpacing: 8)
        ], omitTopSpacingForFirstBlock: true)
        let text = "# First\n\nParagraph\n\n## Second\n"
        let out = styled(text, configuration: c)
        for (word, size, height, tracking, top, bottom) in [
            ("First", 20.0, 28.0, -0.34, 0.0, 8.0),
            ("Paragraph", 16.0, 24.0, -0.176, 0.0, 12.0),
            ("Second", 18.0, 24.0, -0.252, 20.0, 8.0)
        ] {
            let i = (out.string as NSString).range(of: word).location
            let attrs = out.attributes(at: i, effectiveRange: nil)
            let font = try XCTUnwrap(attrs[.font] as? NSFont)
            let p = try XCTUnwrap(attrs[.paragraphStyle] as? NSParagraphStyle)
            XCTAssertEqual(font.pointSize, size, accuracy: 0.01)
            XCTAssertEqual(p.minimumLineHeight, height, accuracy: 0.01)
            XCTAssertEqual(p.paragraphSpacingBefore, top, accuracy: 0.01)
            XCTAssertEqual(p.paragraphSpacing, bottom, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(attrs[.kern] as? CGFloat), tracking, accuracy: 0.001)
        }
        c.headings.omitTopSpacingForFirstBlock = false
        let withTop = styled(text, configuration: c)
        XCTAssertEqual((withTop.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacingBefore, 24)
    }
    func testDefaultMetricsKeepUpstreamBehavior() throws {
        let c = MarkdownEditorConfiguration()
        XCTAssertNil(c.paragraph.spacing); XCTAssertNil(c.paragraph.lineHeight); XCTAssertNil(c.paragraph.tracking)
        XCTAssertTrue(c.headings.typography.isEmpty); XCTAssertFalse(c.headings.omitTopSpacingForFirstBlock)
        XCTAssertNil(c.table.bodyFill); XCTAssertEqual(c.table.borderWidth, 1); XCTAssertEqual(c.table.cornerRadius, 0)
        XCTAssertFalse(c.table.tabularDigitsInRightAlignedColumns)
        XCTAssertEqual(c.table.inlineCodeFontSizeScale, 1)
        let out = styled("# Heading\n\nParagraph", configuration: c)
        let font = try XCTUnwrap(out.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        let p = try XCTUnwrap(out.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(font.pointSize, 32)
        XCTAssertEqual(p.minimumLineHeight, ceil(font.ascender - font.descender + font.leading) + 1)
        XCTAssertEqual(p.paragraphSpacingBefore, 32 * 0.35, accuracy: 0.01)
    }
    func tableBitmap(_ text: String, _ c: MarkdownEditorConfiguration) throws -> NSBitmapImageRep {
        let out = styled(text, configuration: c)
        var image: NSImage?
        out.enumerateAttribute(.latexImage, in: NSRange(location: 0, length: out.length)) { value, _, stop in
            if let value = value as? NSImage { image = value; stop.pointee = true }
        }
        let rendered = try XCTUnwrap(image)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(rendered.size.width)),
            pixelsHigh: Int(ceil(rendered.size.height)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        rendered.draw(in: CGRect(origin: .zero, size: rendered.size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }
    func count(_ color: NSColor, in bitmap: NSBitmapImageRep) -> Int {
        let target = color.usingColorSpace(.deviceRGB)!
        var count = 0
        for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
            guard let p = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            if abs(p.redComponent-target.redComponent) < 0.03 && abs(p.greenComponent-target.greenComponent) < 0.03 && abs(p.blueComponent-target.blueComponent) < 0.03 && p.alphaComponent > 0.9 { count += 1 }
        } }
        return count
    }
    func testTablePublicStyleReachesRasterizerAndCacheTracksChanges() throws {
        let text = "| Name | Amount |\n| --- | ---: |\n| Alpha | 111 |\n| Beta | 888 |\n"
        var c = MarkdownEditorConfiguration()
        c.table = .init(bodyFill: .red, borderColor: .green, borderWidth: 2, cornerRadius: 7,
            headerFill: .blue, headerTextColor: .white, headerFontWeight: .medium,
            headerRuleColor: .cyan, rowRuleColor: .yellow, columnRuleColor: .magenta,
            tabularDigitsInRightAlignedColumns: true)
        let first = try tableBitmap(text, c)
        for color in [NSColor.red, .green, .blue, .cyan, .yellow, .magenta] {
            XCTAssertGreaterThan(count(color, in: first), 10, "Missing configured table color \(color)")
        }
        XCTAssertLessThan(try XCTUnwrap(first.colorAt(x: 0, y: 0)).alphaComponent, 0.1)
        c.table.bodyFill = .orange
        let second = try tableBitmap(text, c)
        XCTAssertEqual(count(.red, in: second), 0, "Cached image must include style settings in its key")
        XCTAssertGreaterThan(count(.orange, in: second), 100)
    }

    func testNumericTableCellsUseTabularFiguresAndConfiguredHeaderWeight() throws {
        let cell = MarkdownStyler.formattedCellString("111.88", baseFont: NSFont.systemFont(ofSize: 16), header: false,
            theme: .default, codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), tabularDigits: true)
        let font = try XCTUnwrap(cell.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let features = font.fontDescriptor.object(forKey: .featureSettings) as? [[NSFontDescriptor.FeatureKey: Int]]
        XCTAssertTrue(features?.contains { $0[.typeIdentifier] == kNumberSpacingType && $0[.selectorIdentifier] == kMonospacedNumbersSelector } == true)
        let header = MarkdownStyler.formattedCellString("Amount", baseFont: NSFont.systemFont(ofSize: 16), header: true,
            theme: .default, codeBackgroundColor: .clear, latex: NoOpLatexRenderer(),
            tableStyle: .init(headerTextColor: .red, headerFontWeight: .medium))
        XCTAssertEqual(header.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .red)
        let headerFont = try XCTUnwrap(header.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let traits = headerFont.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        XCTAssertEqual((traits?[.weight] as? NSNumber)?.doubleValue ?? 0, Double(NSFont.Weight.medium.rawValue), accuracy: 0.01)
    }

    func testCollapsedSourceSeparatorsRespectParagraphGapWithoutChangingDefaultsOrActiveEditingLine() throws {
        var c = MarkdownEditorConfiguration()
        c.paragraph = .init(spacing: 12, lineHeight: 24, collapseBlankLines: true)
        let text = "First\n\nSecond"
        let collapsed = styled(text, configuration: c)
        let blank = try XCTUnwrap(collapsed.attribute(.paragraphStyle, at: 6, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(blank.maximumLineHeight, 0.1, accuracy: 0.001)
        XCTAssertEqual(blank.paragraphSpacing, 0)
        let regular = styled(text, configuration: .default)
        XCTAssertEqual((regular.attribute(.font, at: 6, effectiveRange: nil) as? NSFont)?.pointSize, 16)
        let active = MarkdownASTStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16, caretLocation: 6, configuration: c)
        XCTAssertFalse(active.contains { $0.range.location == 6 && ($0.attributes[.font] as? NSFont)?.pointSize == 0.1 })
    }

    func testHeadingWideColorDoesNotOverrideMarkersOrInlineLinks() throws {
        var c = MarkdownEditorConfiguration()
        c.theme.headingMarker = .blue; c.theme.link = .green
        c.headings.typography = [.init(fontSize: 20, foregroundColor: .red)]
        let out = styled("# Title [Link](https://example.com)", configuration: c)
        XCTAssertEqual(out.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .blue)
        XCTAssertEqual(out.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor, .red)
        let link = (out.string as NSString).range(of: "Link").location
        XCTAssertEqual(out.attribute(.foregroundColor, at: link, effectiveRange: nil) as? NSColor, .green)
    }
    func testTableInlineCodeUsesTheSharedCodeTokenAndKeepsUpstreamDefaultSize() throws {
        let c = MeetMarkdownTheme.configuration()
        let base = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16))
        let source = "Plain `code`"
        let index = (source as NSString).range(of: "code").location
        let cell = MarkdownStyler.formattedCellString(source, baseFont: base, header: false,
            theme: c.theme, codeBackgroundColor: .clear, latex: NoOpLatexRenderer(), tableStyle: c.table)
        XCTAssertEqual((cell.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, 16)
        XCTAssertEqual((cell.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        let upstream = MarkdownStyler.formattedCellString(source, baseFont: base, header: false,
            theme: .default, codeBackgroundColor: .clear, latex: NoOpLatexRenderer())
        XCTAssertEqual((upstream.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize, 16)
    }

    func testTableCodeScaleInvalidatesImageCacheAndMeasuresTheNewFont() throws {
        let source = "| Value |\n| --- |\n| `monospaced` |\n"
        var c = MarkdownEditorConfiguration()
        let original = try tableBitmap(source, c)
        c.table.inlineCodeFontSizeScale = 14.0 / 16.0
        let smaller = try tableBitmap(source, c)
        XCTAssertLessThan(smaller.pixelsWide, original.pixelsWide,
            "The same table source must remeasure and rerender after its code font scale changes")
    }

}
