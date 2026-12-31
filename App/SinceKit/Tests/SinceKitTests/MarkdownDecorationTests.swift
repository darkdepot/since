import XCTest
import SwiftUI
import AppKit
import CoreText
@testable import MarkdownEngine
@testable import MeetKit

@MainActor final class MarkdownDecorationTests: XCTestCase {
    private var config: MarkdownEditorConfiguration { MeetMarkdownTheme.configuration() }

    func testWonderTextAttributesThroughRealTextKit2() async throws {
        let source = "###### Small\n\n**Strong** and ***Both*** and *PlainItalic* and ~~Gone~~ and `inline`\n\n> **Quote**\n\n- **List**\n- [x] **Done**\n\n```swift\nlet code = 1\n```\n\nTail"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable)
            defer { window.close() }
            _ = try fragments(editor)
            let storage = try XCTUnwrap(editor.textStorage)
            func attributes(_ word: String) -> [NSAttributedString.Key: Any] {
                storage.attributes(at: (source as NSString).range(of: word).location, effectiveRange: nil)
            }
            XCTAssertEqual(attributes("Small")[.foregroundColor] as? NSColor, NSColor(MeetColor.textSecondary.color))
            let plainItalic = try XCTUnwrap(attributes("PlainItalic")[.font] as? NSFont)
            XCTAssertFalse(plainItalic.fontDescriptor.symbolicTraits.contains(.bold))
            XCTAssertEqual((CTFontCopyVariation(plainItalic) as? [NSNumber: NSNumber])?[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue ?? 400, 400)
            for word in ["Strong", "Both", "List", "Quote", "Done"] {
                let font = try XCTUnwrap(attributes(word)[.font] as? NSFont)
                let variations = try XCTUnwrap(CTFontCopyVariation(font) as? [NSNumber: NSNumber])
                XCTAssertEqual(variations[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue, 600, word)
            }
            for word in ["Strong", "Both", "List"] {
                XCTAssertEqual(attributes(word)[.foregroundColor] as? NSColor, NSColor(MeetColor.textPrimary.color), word)
            }
            XCTAssertEqual(attributes("Quote")[.foregroundColor] as? NSColor, NSColor(MeetColor.textSecondary.color))
            for word in ["Gone", "Done"] {
                XCTAssertEqual(attributes(word)[.foregroundColor] as? NSColor, NSColor(MeetColor.textTertiary.color), word)
                XCTAssertEqual(attributes(word)[.strikethroughColor] as? NSColor, NSColor(MeetColor.textTertiary.color), word)
            }
            for word in ["inline", "let code"] {
                let a = attributes(word), font = try XCTUnwrap(a[.font] as? NSFont)
                XCTAssertEqual(font.familyName, "Geist Mono")
                XCTAssertEqual(font.pointSize, 14)
                XCTAssertEqual(a[.kern] as? CGFloat, 0)
            }
            XCTAssertEqual(editor.string, source)
        }
    }

    func testRestoringVariableWeightNeverAddsBoldToAStaticItalicFace() throws {
        let italic = try XCTUnwrap(NSFont(name: "Helvetica-Oblique", size: 16))
        XCTAssertTrue(italic.fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertFalse(italic.fontDescriptor.symbolicTraits.contains(.bold))
        // This is the optional transform used by adding() after face selection.
        // Its fallback is the resolved face, not the strong-font bold fallback.
        let restored = documentVariableWeightFont(italic, weight: 400) ?? italic
        XCTAssertEqual(restored.fontName, italic.fontName)
        XCTAssertFalse(restored.fontDescriptor.symbolicTraits.contains(.bold))
        let inter = MeetTypography.font(size: 16, weight: 600) as NSFont
        let regular = try XCTUnwrap(documentVariableWeightFont(inter, weight: 400))
        XCTAssertEqual((CTFontCopyVariation(regular) as? [NSNumber: NSNumber])?[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue ?? 400, 400)
    }

    func testWonderPureDocumentGeometry() throws {
        let c = config, line = CGRect(x: 0, y: 40, width: 700, height: 24)
        let quote = DocumentDecorationGeometry.blockquote(level: 1, line: line, style: c.blockquote)
        XCTAssertEqual(quote.bars, [CGRect(x: 0, y: 40, width: 2, height: 24)])
        XCTAssertEqual(quote.textIndent, 16)
        let nested = DocumentDecorationGeometry.blockquote(level: 2, line: line, style: c.blockquote)
        XCTAssertEqual(nested.bars.last?.minX, 16); XCTAssertEqual(nested.textIndent, 32)
        XCTAssertEqual(c.blockquote.barColor, NSColor(MeetColor.borderTertiary.color))
        let rect = DocumentDecorationGeometry.checkbox(contentX: 24, line: line, style: c.taskCheckbox)
        XCTAssertEqual(rect, CGRect(x: 0, y: 45, width: 14, height: 14))
        let checked = DocumentDecorationGeometry.taskCheckbox(rect: rect, checked: true, style: c.taskCheckbox)
        XCTAssertEqual(checked.borderWidth, 0); XCTAssertEqual(checked.markLineWidth, 1.25)
        XCTAssertEqual(checked.markRect, CGRect(x: 2, y: 47, width: 10, height: 10))
        XCTAssertEqual(checked.markPoints, [CGPoint(x: 2 + 20.0 / 24 * 10, y: 47 + 6.0 / 24 * 10),
            CGPoint(x: 2 + 9.0 / 24 * 10, y: 47 + 17.0 / 24 * 10), CGPoint(x: 2 + 4.0 / 24 * 10, y: 52)])
        XCTAssertEqual(DocumentDecorationGeometry.taskCheckbox(rect: rect, checked: false, style: c.taskCheckbox).borderWidth, 1)
        XCTAssertEqual(c.taskCheckbox.checkedMarkColor, NSColor(MeetColor.textPrimary.color))
        let card = try XCTUnwrap(c.codeBlock.card)
        XCTAssertEqual(card.cornerRadius, 7); XCTAssertEqual(card.borderWidth, 0.5)
        XCTAssertEqual(card.borderColor, NSColor(MeetColor.borderSubtle.color))
        let labeled = DocumentDecorationGeometry.codeCard(width: 700, lines: 2, labelHeight: 18, style: card)
        XCTAssertEqual(labeled.label, CGRect(x: 16, y: 8, width: 668, height: 18))
        XCTAssertEqual(labeled.code, CGRect(x: 16, y: 30, width: 668, height: 42))
        XCTAssertEqual(labeled.rect, CGRect(x: 0, y: 0, width: 700, height: 84))
        XCTAssertEqual(labeled.spacingAfter, 12)
        let plain = DocumentDecorationGeometry.codeCard(width: 700, lines: 2, labelHeight: nil, style: card)
        XCTAssertNil(plain.label); XCTAssertEqual(plain.code.minY, 12); XCTAssertEqual(plain.rect.height, 66)
        XCTAssertEqual(c.codeBlock.languageLabel?.font.pointSize, 13); XCTAssertEqual(c.codeBlock.languageLabel?.lineHeight, 18)
        XCTAssertEqual(c.table.cellHorizontalPadding, 12); XCTAssertEqual(c.table.cellVerticalPadding, 8)
        XCTAssertEqual(DocumentDecorationGeometry.tableCell(origin: CGPoint(x: 0.5, y: 0.5), columnWidth: 200, contentHeight: 24, style: c.table),
            CGRect(x: 12.5, y: 8.5, width: 176, height: 24))
        XCTAssertEqual(c.table.spacingBefore, 0); XCTAssertEqual(c.table.spacingAfter, 12)
        XCTAssertEqual(c.thematicBreak.spacing, 24); XCTAssertEqual(c.thematicBreak.color, NSColor(MeetColor.borderStrong.color))
        XCTAssertEqual(DocumentDecorationGeometry.thematicBreak(line: line, thickness: c.thematicBreak.thickness),
            CGRect(x: 0, y: 51.5, width: 700, height: 1))
    }

    func testWonderCodeAndRuleLayoutThroughTextKit2() async throws {
        for language in ["swift", ""] {
            let source = "Before\n\n```\(language)\nlet a = 1\nlet b = 2\n```\n\n---\n\n# After\n\nTail"
            let (window, editor) = try await mount(source, editable: false)
            defer { window.close() }
            let fs = try fragments(editor), storage = try XCTUnwrap(editor.textStorage)
            func paragraph(_ word: String) throws -> NSParagraphStyle {
                try XCTUnwrap(storage.attribute(.paragraphStyle, at: (source as NSString).range(of: word).location, effectiveRange: nil) as? NSParagraphStyle)
            }
            XCTAssertEqual(try paragraph("let a").minimumLineHeight, 21)
            XCTAssertEqual(try paragraph("let a").paragraphSpacing, 0)
            XCTAssertEqual(try paragraph("let b").paragraphSpacingBefore, 0)
            XCTAssertEqual(try paragraph("```").minimumLineHeight, language.isEmpty ? 12 : 30)
            XCTAssertEqual(try paragraph("---").minimumLineHeight, 1)
            XCTAssertEqual(try paragraph("---").paragraphSpacingBefore, 24)
            XCTAssertEqual(try paragraph("---").paragraphSpacing, 24)
            XCTAssertEqual(try paragraph("After").paragraphSpacingBefore, 0)
            let cards = fs.compactMap { $0.codeCardDecoration(at: $0.layoutFragmentFrame.origin) }
            XCTAssertEqual(cards.count, 4)
            XCTAssertEqual(cards.first?.rect.height, language.isEmpty ? 12 : 30)
            XCTAssertEqual(cards.last?.rect.height, 12)
            XCTAssertTrue(cards.first?.first == true); XCTAssertTrue(cards.last?.last == true)
            let rules = fs.flatMap { $0.thematicBreakDecorations(at: $0.layoutFragmentFrame.origin) }
            XCTAssertEqual(rules.count, 1)
            XCTAssertEqual(try XCTUnwrap(rules.first).rect.minY - (try XCTUnwrap(cards.last).rect.maxY), 24, accuracy: 0.1)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testWonderBlockSpacingSurvivesCaretRevealAndTableResize() async throws {
        let source = "Before\n\n---\n\n## Heading\n\n| A | B |\n| --- | --- |\n| C | D |\n\n---\n\nAfter"
        let (window, editor) = try await mount(source, editable: true)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage), rule = (source as NSString).range(of: "---")
        func paragraph(_ index: Int) throws -> NSParagraphStyle {
            try XCTUnwrap(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)
        }
        XCTAssertEqual(try paragraph(0).paragraphSpacing, 0)
        editor.setSelectedRange(NSRange(location: rule.location + 1, length: 0)); try await settle(editor)
        XCTAssertNil(storage.attribute(.thematicBreak, at: rule.location, effectiveRange: nil))
        XCTAssertEqual(try paragraph(0).paragraphSpacing, 12, "Revealing raw --- restores the neighboring paragraph's ordinary gap")
        editor.setSelectedRange(NSRange(location: (source as NSString).length, length: 0)); try await settle(editor)
        XCTAssertEqual(try paragraph(0).paragraphSpacing, 0)
        let heading = (source as NSString).range(of: "Heading").location
        XCTAssertEqual(try paragraph(heading).paragraphSpacingBefore, 0)
        let table = (source as NSString).range(of: "|").location
        XCTAssertEqual(try paragraph(table).paragraphSpacing, 0, "Rule owns the gap after the table")
        let tableOnly = MarkdownStyler.styleTableAttributes(text: source, fontName: MeetTypography.fontName,
            fontSize: 16, activeTokenIndices: [],
            precomputedBlocks: BlockParser.parse(source, registry: config.extensionRegistry),
            scopedRanges: [(source as NSString).paragraphRange(for: NSRange(location: table, length: 0))], configuration: config)
        XCTAssertFalse(tableOnly.contains { NSLocationInRange(heading, $0.range) && $0.attributes[.paragraphStyle] != nil },
            "The table-only producer must not emit heading overrides, even before application clips to scope")
        let before = try paragraph(heading).copy() as! NSParagraphStyle
        let fontBefore = storage.attribute(.font, at: heading, effectiveRange: nil) as? NSFont
        // A sentinel proves a table-only pass never repaints neighboring prose.
        storage.addAttribute(.kern, value: CGFloat(123), range: (source as NSString).range(of: "Heading"))
        let coordinator = try XCTUnwrap(editor.delegate as? NativeTextViewCoordinator)
        _ = coordinator.restyleTablesForWidthChange(in: editor)
        try await settle(editor)
        XCTAssertEqual(try paragraph(table).paragraphSpacing, 0)
        let after = try paragraph(heading)
        XCTAssertEqual(after.minimumLineHeight, before.minimumLineHeight)
        XCTAssertEqual(after.maximumLineHeight, before.maximumLineHeight)
        XCTAssertEqual(after.paragraphSpacingBefore, before.paragraphSpacingBefore)
        XCTAssertEqual(after.paragraphSpacing, before.paragraphSpacing)
        XCTAssertEqual(storage.attribute(.font, at: heading, effectiveRange: nil) as? NSFont, fontBefore)
        XCTAssertEqual(storage.attribute(.kern, at: heading, effectiveRange: nil) as? CGFloat, 123)
        XCTAssertEqual(editor.string, source)
    }

    func testQuoteIndentAndCodeCardRevealUseTheExistingEditablePath() async throws {
        let source = "> First\n> > Second\n\n```swift\nlet a = 1\n```\n\nTail"
        let (window, editor) = try await mount(source, editable: true)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        for (word, indent) in [("First", CGFloat(16)), ("Second", CGFloat(32))] {
            let p = try XCTUnwrap(storage.attribute(.paragraphStyle, at: (source as NSString).range(of: word).location, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(p.headIndent, indent)
        }
        let code = (source as NSString).range(of: "let a").location
        XCTAssertEqual(storage.attribute(.codeCard, at: code, effectiveRange: nil) as? Bool, true)
        editor.setSelectedRange(NSRange(location: code + 1, length: 0)); try await settle(editor)
        XCTAssertNil(storage.attribute(.codeCard, at: code, effectiveRange: nil))
        let fenceFont = try XCTUnwrap(storage.attribute(.font, at: (source as NSString).range(of: "```").location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(fenceFont.pointSize, 14, "Active code keeps visible raw fences")
        editor.setSelectedRange(NSRange(location: (source as NSString).length, length: 0)); try await settle(editor)
        XCTAssertEqual(storage.attribute(.codeCard, at: code, effectiveRange: nil) as? Bool, true)
        XCTAssertEqual(editor.string, source)
    }

    func testSummaryFooterUsesDocumentLabelWithoutChangingInterfaceFootnote() {
        let geometry = MeetDocumentGeometry.footer(documentBottom: 100, width: 700)
        XCTAssertEqual(geometry.rule, CGRect(x: 0, y: 132, width: 700, height: 0.5))
        XCTAssertEqual(geometry.label, CGRect(x: 0, y: 144.5, width: 700, height: 20))
        XCTAssertEqual(geometry.labelType.size, 14); XCTAssertEqual(geometry.labelType.weight, 400)
        XCTAssertEqual(geometry.labelType.tracking, -0.13)
        XCTAssertEqual(MeetType.footnote.size, 14); XCTAssertEqual(MeetType.footnote.lineHeight, 20)
        XCTAssertEqual(MeetType.footnote.weight, 450); XCTAssertEqual(MeetType.footnote.tracking, -0.08)
        XCTAssertEqual(MeetType.caption.size, 13); XCTAssertEqual(MeetType.caption.tracking, -0.04)
    }

    func testGeistMonoRegistersFromMeetKitResources() throws {
        XCTAssertNotNil(MeetTypography.bundle.url(forResource: "GeistMonoVariable", withExtension: "ttf"))
        XCTAssertTrue(MeetTypography.monoRegistered)
        let font = MeetTypography.monoFont(size: 14)
        XCTAssertEqual(font.familyName, "Geist Mono")
        XCTAssertTrue(font.isFixedPitch)
    }

    func testTableCellsUseZeroTrackingSemiboldAndInheritedHeaderColor() async throws {
        let source = "Before\n\n| **Header** | Other |\n| --- | --- |\n| **Cell** | ~~**Gone**~~ |\n\nAfter"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable)
            defer { window.close() }
            _ = try fragments(editor)
            let storage = try XCTUnwrap(editor.textStorage)
            var raster: RenderedTableImage?
            storage.enumerateAttribute(.latexImage, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                if let image = value as? RenderedTableImage { raster = image }
            }
            let image = try XCTUnwrap(raster, "Inspect the cells actually drawn by the mounted TextKit table raster")
            for cell in image.headerCells + image.bodyCells.flatMap({ $0 }) {
                if cell.length > 0 { XCTAssertEqual(cell.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat, 0) }
            }
            let tableIndex = (source as NSString).range(of: "|").location
            let p = try XCTUnwrap(storage.attribute(.paragraphStyle, at: tableIndex, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(p.paragraphSpacingBefore, 0); XCTAssertEqual(p.paragraphSpacing, 12)
            XCTAssertEqual(editor.string, source)
        }
        let c = config
        for header in [false, true] {
            let cell = MarkdownStyler.formattedCellString("**Cell** and ***Both*** and ~~**Gone**~~ and `code`",
                baseFont: MeetTypography.font(size: 16, weight: 400) as NSFont, header: header, theme: c.theme,
                codeBackgroundColor: c.services.syntaxHighlighter.backgroundColor(), latex: c.services.latex,
                extensions: c.extensions, tableStyle: c.table, tracking: -0.176, lineHeight: 24)
            for word in ["Cell", "Both", "Gone"] {
                let attrs = cell.attributes(at: (cell.string as NSString).range(of: word).location, effectiveRange: nil)
                let font = try XCTUnwrap(attrs[.font] as? NSFont)
                XCTAssertEqual((CTFontCopyVariation(font) as? [NSNumber: NSNumber])?[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue, 600)
                XCTAssertEqual(attrs[.kern] as? CGFloat, 0)
                XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor((word == "Gone" ? MeetColor.textTertiary : header ? MeetColor.textSecondary : MeetColor.textPrimary).color))
            }
            let font = try XCTUnwrap(cell.attribute(.font, at: (cell.string as NSString).range(of: "code").location, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.familyName, "Geist Mono"); XCTAssertEqual(font.pointSize, 14)
        }
    }

    private func mount(_ source: String, editable: Bool, width: CGFloat = 700,
                       configuration: MarkdownEditorConfiguration? = nil) async throws -> (NSWindow, NativeTextView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeTextViewWrapper(text: .constant(source), configuration: configuration ?? config,
            fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size, isEditable: editable)
            .frame(width: width, height: 600, alignment: .top).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua); window.contentView = host
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let editor = try XCTUnwrap(NotesEditorTests().findEditor(host) as? NativeTextView)
        editor.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
        try await settle(editor)
        return (window, editor)
    }

    private func settle(_ editor: NSTextView) async throws {
        for _ in 0..<3 { editor.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
    }

    private func fragments(_ editor: NSTextView) throws -> [MarkdownTextLayoutFragment] {
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        var result: [MarkdownTextLayoutFragment] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let fragment = fragment as? MarkdownTextLayoutFragment { result.append(fragment) }
            return true
        }
        XCTAssertFalse(result.isEmpty, "Must exercise the real engine TextKit 2 delegate")
        return result
    }

    private func chips(_ editor: NSTextView) throws -> [MarkdownTextLayoutFragment.InlineChipDecoration] {
        try fragments(editor).flatMap { $0.inlineChipDecorations(at: $0.layoutFragmentFrame.origin) }
    }

    func testUnconfiguredBareLinksKeepTheUpstreamColorAndUnderline() async throws {
        let c = MarkdownEditorConfiguration.default
        let source = "https://example.com\n\nTail"
        let (window, editor) = try await mount(source, editable: false, configuration: c)
        defer { window.close() }
        XCTAssertEqual(editor.linkTextAttributes?[.foregroundColor] as? NSColor, c.theme.link)
        XCTAssertEqual(editor.linkTextAttributes?[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertNotNil(editor.textStorage?.attribute(.link, at: 0, effectiveRange: nil))
        XCTAssertTrue(try chips(editor).isEmpty)
        XCTAssertEqual(editor.string, source)
    }

    func testLinkChipsKeepInheritedEmphasisAtBodySizeThroughTextKit() async throws {
        let cases: [(String, String, Bool, Bool)] = [
            ("**[Bold](https://example.com)**", "Bold", true, false),
            ("*[Italic](https://example.com)*", "Italic", false, true),
            ("***[Both](https://example.com)***", "Both", true, true),
            ("[**InnerBold**](https://example.com)", "InnerBold", true, false),
            ("**https://bold.example.com**", "https://bold.example.com", true, false),
            ("*https://italic.example.com*", "https://italic.example.com", false, true),
            ("***https://both.example.com***", "https://both.example.com", true, true),
            ("# [Heading](https://example.com)", "Heading", true, false),
            ("# *https://heading.example.com*", "https://heading.example.com", true, true)
        ]
        let source = cases.map { $0.0 }.joined(separator: "\n\n") + "\n\nTail"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable)
            defer { window.close() }
            let storage = try XCTUnwrap(editor.textStorage), ns = source as NSString
            for (_, label, bold, italic) in cases {
                let index = ns.range(of: label).location
                // Bare URLs now paint a domain label while preserving source.
                // Assert typography on that displayed label rather than hidden syntax.
                let domain = (storage.attribute(.markdownInlineChip, at: index, effectiveRange: nil) as? InlineLinkContent)?.label
                let displayAttributes = domain?.attributes(at: 0, effectiveRange: nil) ?? storage.attributes(at: index, effectiveRange: nil)
                let font = try XCTUnwrap(displayAttributes[.font] as? NSFont)
                XCTAssertEqual(font.pointSize, 16, accuracy: 0.01, label)
                XCTAssertEqual(font.fontDescriptor.symbolicTraits.contains(.bold), bold, label)
                XCTAssertEqual(CTFontGetMatrix(font).c, italic ? 0.2 : 0, accuracy: 0.0001, label)
                // Titled and domain-only links share the body text color.
                XCTAssertEqual(displayAttributes[.foregroundColor] as? NSColor, NSColor(MeetColor.textBody.color), label)
                XCTAssertEqual(storage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int, 0, label)
                XCTAssertNotNil(storage.attribute(.link, at: index, effectiveRange: nil), label)
                XCTAssertNotNil(storage.attribute(.markdownInlineChip, at: index, effectiveRange: nil), label)
            }
            let decorations = try chips(editor)
            XCTAssertEqual(decorations.count, cases.count)
            XCTAssertTrue(decorations.allSatisfy { $0.rect.height == 23 })
            XCTAssertEqual(editor.string, source)
        }
    }

    func testLinkChipResizingPreservesNativeItalicAndBoldTraits() throws {
        let source = "# ***[Link](https://example.com)***\n\n# ***https://example.org***"
        let output = NSMutableAttributedString(string: source)
        for (range, attributes) in MarkdownASTStyler.styleAttributes(text: source, fontName: "Helvetica",
            fontSize: 16, configuration: config) { output.addAttributes(attributes, range: range) }
        for label in ["Link", "https://example.org"] {
            let index = (source as NSString).range(of: label).location
            let domain = (output.attribute(.markdownInlineChip, at: index, effectiveRange: nil) as? InlineLinkContent)?.label
            let font = try XCTUnwrap((domain?.attribute(.font, at: 0, effectiveRange: nil)
                ?? output.attribute(.font, at: index, effectiveRange: nil)) as? NSFont)
            XCTAssertEqual(font.pointSize, 16, accuracy: 0.01)
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold))
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.italic))
            XCTAssertTrue(CTFontGetMatrix(font).isIdentity, "Native italic must not acquire synthetic shear")
        }
        XCTAssertEqual(output.string, source)
    }

    func testPureGeometryUsesMeetTokensForDotRingNumbersCheckboxAndChip() throws {
        let c = config, line = CGRect(x: 0, y: 40, width: 200, height: 24)
        let bullet = DocumentDecorationGeometry.bullet(columnX: 48, line: line, style: c.lists)
        XCTAssertEqual(bullet, CGRect(x: 53, y: 50, width: 4, height: 4))
        XCTAssertEqual(c.lists.bulletRingWidth, 1)
        XCTAssertEqual(c.lists.markerColor, NSColor(MeetColor.textSecondary.color))
        let checkbox = DocumentDecorationGeometry.checkbox(contentX: 24, line: line, style: c.taskCheckbox)
        XCTAssertEqual(checkbox, CGRect(x: 0, y: 45, width: 14, height: 14))
        XCTAssertEqual(c.taskCheckbox.cornerRadius, 4)
        XCTAssertEqual(c.taskCheckbox.borderColor, NSColor(MeetColor.toggleOff.color), "The empty checkbox shares the off toggle")
        XCTAssertEqual(c.taskCheckbox.checkedMarkColor, NSColor(MeetColor.textPrimary.color))
        let font = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16))
        let number = DocumentDecorationGeometry.orderedOrigin(columnX: 0, baseline: 58, width: 14, glyphWidth: 10, font: font)
        XCTAssertEqual(number.x, 2)
        XCTAssertEqual(number.y, 58 - font.ascender)
        let link = try XCTUnwrap(c.link.chip)
        XCTAssertEqual(DocumentDecorationGeometry.chip(startX: 10, endX: 80, line: line, font: font, style: link),
            CGRect(x: 10, y: 41, width: 70, height: 23))
        XCTAssertEqual(link.borderWidth, 0.5); XCTAssertEqual(link.cornerRadius, MeetRadius.xs)
        XCTAssertEqual(link.fillColor, NSColor(MeetColor.chipBg.color))
        XCTAssertEqual(link.hoverFillColor, NSColor(MeetColor.chipHover.color))
        let code = try XCTUnwrap(c.inlineCode.chip)
        XCTAssertEqual(code.fillColor, NSColor(MeetColor.codeBg.color)); XCTAssertEqual(code.borderWidth, 0); XCTAssertEqual(code.cornerRadius, 3)
        XCTAssertEqual(code.horizontalPadding, 3.5); XCTAssertEqual(code.verticalPadding, 0.5)
        XCTAssertEqual(code.foregroundColor, NSColor(MeetColor.textBody.color))
    }

    func testRealTextKitListColumnsDepthSpacingAndIndependentOrderedRuns() async throws {
        let source = "- First\n  - Second\n    - Third\n\n" + (1...10).map { _ in "1. Number" }.joined(separator: "\n")
            + "\n\nProse\n\n1. Separate\n\nProse again\n\n1. Next\n\n- [ ] Task\n- [x] Done\n\nTail"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable)
            defer { window.close() }
            let fs = try fragments(editor)
            let markers = fs.flatMap { $0.listMarkerDecorations(at: $0.layoutFragmentFrame.origin) }
            let bullets = markers.filter { if case .bullet = $0.kind { return true }; return false }
            XCTAssertEqual(bullets.count, 3)
            for (index, bullet) in bullets.enumerated() {
                XCTAssertEqual(bullet.rect.minX, CGFloat(index) * 24 + 5, accuracy: 0.15)
                XCTAssertEqual(bullet.rect.width, 4); XCTAssertEqual(bullet.rect.height, 4)
                XCTAssertEqual(bullet.color, NSColor(MeetColor.textSecondary.color))
                if case .bullet(let ring) = bullet.kind { XCTAssertEqual(ring, index > 0) }
            }
            let ns = source as NSString, storage = try XCTUnwrap(editor.textStorage)
            let firstNumber = ns.range(of: "1. Number").location
            let separate = ns.range(of: "1. Separate").location
            let wide = try XCTUnwrap(storage.attribute(.orderedMarkerColumn, at: firstNumber, effectiveRange: nil) as? CGFloat)
            XCTAssertGreaterThan(wide, 14)
            XCTAssertEqual(storage.attribute(.orderedMarkerColumn, at: separate, effectiveRange: nil) as? CGFloat, 14)
            let font = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16))
            XCTAssertEqual(wide, HeadingHelpers.textWidth("10.", font: font), accuracy: 0.01)
            let numbers = markers.filter { if case .ordered = $0.kind { return true }; return false }
            XCTAssertEqual(numbers.count, 12)
            for number in numbers {
                XCTAssertEqual(number.font.pointSize, 16); XCTAssertEqual(number.color, NSColor(MeetColor.textSecondary.color))
            }
            XCTAssertEqual(numbers[0].rect.midX, wide / 2, accuracy: 0.15)
            XCTAssertEqual(numbers[9].rect.midX, wide / 2, accuracy: 0.15)
            XCTAssertEqual(numbers[10].rect.midX, 7, accuracy: 0.15)
            func paragraph(_ word: String) throws -> NSParagraphStyle {
                try XCTUnwrap(storage.attribute(.paragraphStyle, at: ns.range(of: word).location, effectiveRange: nil) as? NSParagraphStyle)
            }
            XCTAssertEqual(try paragraph("First").headIndent, 20)
            XCTAssertEqual(try paragraph("Second").headIndent, 44)
            XCTAssertEqual(try paragraph("Third").headIndent, 68)
            XCTAssertEqual(try paragraph("Number").headIndent, wide + 6, accuracy: 0.01)
            XCTAssertEqual(try paragraph("Separate").headIndent, 20)
            XCTAssertEqual(try paragraph("Task").headIndent, 24)
            XCTAssertEqual(try paragraph("First").paragraphSpacing, 8)
            XCTAssertEqual(try paragraph("Done").paragraphSpacing, 12)
            XCTAssertEqual(try paragraph("Task").minimumLineHeight, 24)
            let boxes = markers.filter { if case .checkbox = $0.kind { return true }; return false }
            XCTAssertEqual(boxes.count, 2)
            XCTAssertEqual(boxes.first?.rect.width, 14)
            XCTAssertEqual(try XCTUnwrap(boxes.first).rect.minX, 0, accuracy: 0.15)
            if let first = boxes.first {
                XCTAssertNotNil(editor.taskCheckboxHit(at: CGPoint(x: first.rect.midX, y: first.rect.midY)))
            }
            let firstFrame = try XCTUnwrap(fs.first(where: { $0.listMarkerDecorations(at: .zero).contains { if case .ordered("1.") = $0.kind { return true }; return false } }))
            let nextIndex = try XCTUnwrap(fs.firstIndex(where: { $0 === firstFrame })) + 1
            if nextIndex < fs.count, let lastLine = firstFrame.textLineFragments.last, let nextLine = fs[nextIndex].textLineFragments.first {
                let bottom = firstFrame.layoutFragmentFrame.minY + lastLine.typographicBounds.maxY
                let top = fs[nextIndex].layoutFragmentFrame.minY + nextLine.typographicBounds.minY
                XCTAssertEqual(top - bottom, 8, accuracy: 0.15)
            }
            let done = ns.range(of: "Done").location
            XCTAssertEqual(storage.attribute(.foregroundColor, at: done, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textTertiary.color))
            XCTAssertEqual(storage.attribute(.strikethroughColor, at: done, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textTertiary.color))
            XCTAssertEqual(storage.attribute(.strikethroughStyle, at: done, effectiveRange: nil) as? Int, 1)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testRealChipsWrapAndReserveSourceSyntaxWithoutChangingMarkdown() async throws {
        let label = String(repeating: "A link label that wraps onto several lines with more words ", count: 3)
        let source = "`code` [\(label)](https://example.com)\nhttps://example.org\n\nTail"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable, width: 240)
            defer { window.close() }
            let decorations = try chips(editor)
            let codes = decorations.filter { $0.kind == "code" }, links = decorations.filter { $0.kind == "link" }
            XCTAssertEqual(codes.count, 1); XCTAssertGreaterThanOrEqual(links.count, 3)
            XCTAssertTrue(links.allSatisfy { $0.rect.height == 23 })
            let storage = try XCTUnwrap(editor.textStorage), ns = source as NSString
            let code = ns.range(of: "code").location, link = ns.range(of: label).location, bare = ns.range(of: "https://example.org").location
            let font = try XCTUnwrap(storage.attribute(.font, at: code, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.pointSize, 14); XCTAssertTrue(font.isFixedPitch)
            XCTAssertNil(storage.attribute(.backgroundColor, at: code, effectiveRange: nil))
            XCTAssertEqual(codes[0].rect.width, HeadingHelpers.textWidth("code", font: font) + 7, accuracy: 0.2)
            XCTAssertEqual(storage.attribute(.underlineStyle, at: link, effectiveRange: nil) as? Int, 0)
            XCTAssertEqual(storage.attribute(.underlineStyle, at: bare, effectiveRange: nil) as? Int, 0)
            XCTAssertEqual(editor.linkTextAttributes?[.underlineStyle] as? Int, 0)
            XCTAssertNil(editor.linkTextAttributes?[.foregroundColor])
            XCTAssertEqual(storage.attribute(.link, at: link, effectiveRange: nil) as? URL, URL(string: "https://example.com"))
            XCTAssertEqual(storage.attribute(.link, at: bare, effectiveRange: nil) as? URL, URL(string: "https://example.org"))
            XCTAssertEqual(storage.attribute(.foregroundColor, at: link, effectiveRange: nil) as? NSColor, NSColor(MeetColor.textBody.color))
            // The URL remains in source while its display is the domain plus icon.
            let bareFont = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16)) // label keeps the body weight
            let bareWidth = ("example.org" as NSString).size(withAttributes: [.font: bareFont, .kern: MeetType.docBody.tracking]).width + 27.5
            XCTAssertEqual(try XCTUnwrap(links.last).rect.width, bareWidth, accuracy: 0.3)
            // Verify that removing decoration alone changes actual TextKit 2 ink.
            let before = try ink(editor)
            storage.removeAttribute(.markdownInlineChip, range: NSRange(location: 0, length: storage.length))
            let after = try ink(editor)
            XCTAssertNotEqual(before, after)
            XCTAssertEqual(editor.string, source)
        }
    }

    private func ink(_ editor: NSTextView) throws -> Data {
        let manager = try XCTUnwrap(editor.textLayoutManager)
        manager.invalidateLayout(for: manager.documentRange); manager.ensureLayout(for: manager.documentRange)
        editor.layoutSubtreeIfNeeded(); editor.needsDisplay = true
        let bounds = CGRect(x: 0, y: 0, width: 240, height: min(300, editor.bounds.height))
        let bitmap = try XCTUnwrap(editor.oneXBitmapForCachingDisplay(in: bounds))
        let pixels = try XCTUnwrap(bitmap.bitmapData), length = bitmap.bytesPerRow * bitmap.pixelsHigh
        pixels.initialize(repeating: 0, count: length); editor.cacheDisplay(in: bounds, to: bitmap)
        return Data(bytes: pixels, count: length)
    }

    func testCaretRevealsRawInlineSyntaxAndSelectionRevealsOrderedSourceOnly() async throws {
        let source = "- Bullet\n1. One\n1. Two\n- [x] Done\n`code` [label](https://example.com) https://example.org\n\nTail"
        let (window, editor) = try await mount(source, editable: true)
        defer { window.close() }
        let ns = source as NSString
        for word in ["code", "label", "https://example.org"] {
            let loc = ns.range(of: word).location
            XCTAssertNotNil(editor.textStorage?.attribute(.markdownInlineChip, at: loc, effectiveRange: nil))
            editor.setSelectedRange(NSRange(location: loc + 1, length: 0)); try await settle(editor)
            XCTAssertNil(editor.textStorage?.attribute(.markdownInlineChip, at: loc, effectiveRange: nil), word)
            if word != "https://example.org" {
                let marker = word == "code" ? loc - 1 : loc - 1
                XCTAssertEqual((editor.textStorage?.attribute(.font, at: marker, effectiveRange: nil) as? NSFont)?.pointSize,
                               word == "code" ? 14 : 16)
            }
            editor.setSelectedRange(NSRange(location: ns.length, length: 0)); try await settle(editor)
            XCTAssertNotNil(editor.textStorage?.attribute(.markdownInlineChip, at: loc, effectiveRange: nil))
        }
        editor.setSelectedRange(NSRange(location: 0, length: 0)); try await settle(editor)
        XCTAssertNil(editor.textStorage?.attribute(.bulletMarker, at: 0, effectiveRange: nil))
        let ordered = ns.range(of: "1. Two").location
        editor.setSelectedRange(NSRange(location: ordered, length: 0)); try await settle(editor)
        XCTAssertEqual(editor.textStorage?.attribute(.orderedMarker, at: ordered, effectiveRange: nil) as? String, "2.")
        editor.setSelectedRange(NSRange(location: ordered, length: 2)); try await settle(editor)
        XCTAssertNil(editor.textStorage?.attribute(.orderedMarker, at: ordered, effectiveRange: nil))
        XCTAssertEqual((editor.textStorage?.attribute(.font, at: ordered, effectiveRange: nil) as? NSFont)?.pointSize, 16)
        let task = ns.range(of: "- [x]").location
        editor.setSelectedRange(NSRange(location: task + 3, length: 0)); try await settle(editor)
        XCTAssertNil(editor.textStorage?.attribute(.taskCheckbox, at: task + 2, effectiveRange: nil))
        XCTAssertEqual(editor.string, source)
    }

    func testBareURLChipRestoresWhileSteppingAcrossBothCaretBoundariesInNotes() async throws {
        let url = "https://example.org"
        for suffix in [" tail", ""] {
            let source = "Prefix🙂 " + url + suffix, ns = source as NSString
            let range = ns.range(of: url), end = NSMaxRange(range)
            let db = try MeetDatabase(url: nil), id = UUID()
            let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
            defer { window.close() }
            window.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: range.location - 1, length: 0)); try await settle(editor)
            XCTAssertEqual(try chips(editor).count, 1)
            func assertPosition(_ expected: Int) throws {
                XCTAssertEqual(editor.selectedRange(), NSRange(location: expected, length: 0))
                let active = expected >= range.location && expected <= end
                XCTAssertEqual(try chips(editor).count, active ? 0 : 1,
                    "Chip visibility must follow the inclusive URL boundary at caret \(expected), suffix \(suffix)")
                XCTAssertEqual(editor.string, source)
            }
            let last = min(end + 1, ns.length)
            for expected in range.location...last {
                editor.moveRight(nil); try await settle(editor)
                try assertPosition(expected)
            }
            for expected in stride(from: last - 1, through: range.location - 1, by: -1) {
                editor.moveLeft(nil); try await settle(editor)
                try assertPosition(expected)
            }
            if suffix.isEmpty {
                // Directly entering the inclusive boundary at document end
                // must not read an attribute one character past storage.
                editor.setSelectedRange(NSRange(location: end, length: 0)); try await settle(editor)
                try assertPosition(end)
                editor.setSelectedRange(NSRange(location: range.location - 1, length: 0)); try await settle(editor)
                try assertPosition(range.location - 1)
            }
            try db.notesModel.closeEditor()
            XCTAssertEqual(try db.notesModel.body(for: id), source)
        }
    }

    func testCheckboxClickUsesTheActuallyPaintedSquareWithInsetsAndCenteredReadingColumn() async throws {
        var c = config; c.textInsets.horizontal = 37; c.textInsets.vertical = 21
        try await assertPaintedCheckboxCanBeClicked(configuration: c)
    }

    func testMixedCheckboxColumnOptInsKeepPaintAndHitTestingTogether() async throws {
        for (listColumn, taskColumn) in [(CGFloat(20), nil), (nil, CGFloat(24))] as [(CGFloat?, CGFloat?)] {
            var c = config; c.lists.bulletColumnWidth = listColumn; c.taskCheckbox.columnWidth = taskColumn
            c.textInsets.horizontal = 37; c.textInsets.vertical = 21
            try await assertPaintedCheckboxCanBeClicked(configuration: c)
        }
    }

    private func assertPaintedCheckboxCanBeClicked(configuration c: MarkdownEditorConfiguration) async throws {
        let (window, editor) = try await mount("- [x] Hit\n\nTail", editable: true, width: 1100, configuration: c)
        defer { window.close() }
        let bounds = CGRect(x: 0, y: 0, width: 250, height: 100)
        let bitmap = try XCTUnwrap(editor.oneXBitmapForCachingDisplay(in: bounds))
        editor.cacheDisplay(in: bounds, to: bitmap)
        let target = try XCTUnwrap(MeetColor.nsColor(hex: MeetColor.accentDefault.hex(dark: true)!).usingColorSpace(.deviceRGB))
        var painted = CGRect.null
        for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
            guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                abs(pixel.redComponent - target.redComponent) < 0.02,
                abs(pixel.greenComponent - target.greenComponent) < 0.02,
                abs(pixel.blueComponent - target.blueComponent) < 0.02 else { continue }
            painted = painted.union(CGRect(x: x, y: y, width: 1, height: 1))
        } }
        XCTAssertFalse(painted.isNull, "Find the checkbox from actual accent ink, independently of decoration geometry")
        for x in [painted.minX + 2, painted.midX, painted.maxX - 2] {
            let point = CGPoint(x: x - editor.textContainerOrigin.x, y: painted.midY - editor.textContainerOrigin.y)
            XCTAssertNotNil(editor.taskCheckboxHit(at: point), "Every painted horizontal region must be clickable")
        }
        let inWindow = editor.convert(CGPoint(x: painted.midX, y: painted.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: inWindow,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertEqual(editor.toggleTaskCheckboxIfHit(event: event), true)
        XCTAssertEqual(editor.string, "- [ ] Hit\n\nTail")
    }

    func testChipOnlyNativeUndoRestoresMarkdownAndChips() async throws {
        let source = "Prefix `code` [link](https://example.com)\n\nTail"
        let db = try MeetDatabase(url: nil), id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 0, length: 0)); try await settle(editor)
        editor.insertText("New ", replacementRange: editor.selectedRange()); try await settle(editor)
        editor.undoManager?.undo(); try await settle(editor)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(try chips(editor).map(\.kind), ["code", "link"])
        let marker = (source as NSString).range(of: "`code`").location
        XCTAssertGreaterThan(try XCTUnwrap(editor.textStorage?.attribute(.kern, at: marker, effectiveRange: nil) as? CGFloat), 0)
        try db.notesModel.closeEditor(); XCTAssertEqual(try db.notesModel.body(for: id), source)
    }

    func testChipOnlyUndoNotificationRestylesAffectedParagraphWithoutTouchingProse() async throws {
        let source = "First `code` [link](https://example.com)\n\nUntouched prose\n\nTail"
        for trackedEdit in [false, true] {
            var c = config; c.lists.bulletColumnWidth = nil; c.lists.itemSpacing = nil
            let (window, editor) = try await mount(source, editable: true, configuration: c)
            defer { window.close() }
            let coordinator = try XCTUnwrap(editor.delegate as? NativeTextViewCoordinator)
            let storage = try XCTUnwrap(editor.textStorage), ns = source as NSString
            let paragraph = ns.paragraphRange(for: ns.range(of: "First")), marker = ns.range(of: "`code`").location
            let untouched = ns.range(of: "Untouched prose")
            editor.setSelectedRange(NSRange(location: trackedEdit ? ns.length : 0, length: 0)); try await settle(editor)
            storage.removeAttribute(.markdownInlineChip, range: paragraph)
            storage.addAttribute(.kern, value: CGFloat(0), range: paragraph)
            storage.addAttribute(.kern, value: CGFloat(123), range: untouched)
            coordinator.pendingEditedRange = trackedEdit ? paragraph : nil
            let manager = try XCTUnwrap(editor.undoManager)
            NotificationCenter.default.post(name: .NSUndoManagerDidUndoChange, object: manager)
            try await settle(editor)
            XCTAssertEqual(try chips(editor).map(\.kind), ["code", "link"])
            XCTAssertGreaterThan(try XCTUnwrap(storage.attribute(.kern, at: marker, effectiveRange: nil) as? CGFloat), 0)
            XCTAssertEqual(storage.attribute(.kern, at: untouched.location, effectiveRange: nil) as? CGFloat, 123,
                           "Undo refresh must remain scoped to the affected paragraph")
            XCTAssertEqual(editor.string, source)
        }
    }

    func testChipsInsideNestedAndWrappedListItemsStayAtTheirContentIndent() async throws {
        let source = "- `code` [" + String(repeating: "wrapped link label ", count: 12)
            + "](https://example.com)\n  - `nested` https://example.org\n- [x] `task`\n\nTail"
        for editable in [false, true] {
            let (window, editor) = try await mount(source, editable: editable)
            defer { window.close() }
            let decorations = try chips(editor)
            let codes = decorations.filter { $0.kind == "code" }, links = decorations.filter { $0.kind == "link" }
            XCTAssertEqual(codes.count, 3)
            for (chip, expected) in zip(codes, [CGFloat(20), 44, 24]) {
                XCTAssertEqual(chip.rect.minX, expected, accuracy: 0.1, "Hidden 0.1 pt syntax may retain subpixel rounding")
            }
            XCTAssertGreaterThan(links.count, 2)
            XCTAssertTrue(links.allSatisfy { $0.rect.minX >= 20 && $0.rect.maxX <= MeetLayout.content + 0.5 }) // glyph-edge rounding
            XCTAssertTrue(links.contains { abs($0.rect.minX - 20) < 0.1 }, "Wrapped link continues at the hanging content indent")
            XCTAssertEqual(editor.string, source)
        }
    }

    func testItemSpacingOnlyKeepsTheMiddleItemGapDuringScopedRestyle() throws {
        var c = MarkdownEditorConfiguration.default
        c.lists.itemSpacing = 8
        c.paragraph.spacing = 12
        XCTAssertNil(c.lists.bulletColumnWidth)
        let source = "- First\n- Middle\n- Last\n\nTail", ns = source as NSString
        let full = MarkdownThemeTests().styled(source, configuration: c)
        for (word, gap) in [("Middle", CGFloat(8)), ("Last", CGFloat(12))] {
            let location = ns.range(of: word).location
            let paragraph = ns.paragraphRange(for: NSRange(location: location, length: 0))
            let scoped = NSMutableAttributedString(string: source)
            for (range, attributes) in MarkdownASTStyler.styleAttributes(text: source, fontName: "Helvetica", fontSize: 16,
                caretLocation: location + 1, scopedRanges: [paragraph], configuration: c) {
                scoped.addAttributes(attributes, range: range)
            }
            let fullStyle = try XCTUnwrap(full.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)
            let scopedStyle = try XCTUnwrap(scoped.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(fullStyle.paragraphSpacing, gap)
            XCTAssertEqual(scopedStyle.paragraphSpacing, gap, "Typing in a middle item must preserve its inter-item gap")
        }
    }

    func testPrefixOnlyListContextKeepsSeparateRunsWithoutParsingUnrelatedInlineContent() throws {
        let source = "1. `one`\n\n1. [two](https://example.com)\n\n**body** [link](https://example.org)\n\n1. `fresh`"
        let blocks = BlockParser.parse(source)
        let metadata = DocumentAST.parse(source, precomputedBlocks: blocks, parseInlines: false)
        for block in metadata {
            switch block {
            case .list(_, let items): XCTAssertTrue(items.allSatisfy { $0.inlines.isEmpty })
            case .paragraph(_, let inlines): XCTAssertTrue(inlines.isEmpty)
            default: break
            }
        }
        let font = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16))
        let ns = source as NSString
        let metrics = DocumentListMetrics.ordered(blocks: metadata, ns: ns, font: font, style: config.lists)
        XCTAssertEqual(metrics[ns.range(of: "1. [two]").location]?.number, "2.")
        XCTAssertEqual(metrics[ns.range(of: "1. `fresh`").location]?.number, "1.")
        let full = DocumentListMetrics.ordered(blocks: DocumentAST.parse(source), ns: ns, font: font, style: config.lists)
        for (location, value) in metrics {
            XCTAssertEqual(value.number, full[location]?.number)
            XCTAssertEqual(value.columnWidth, full[location]?.columnWidth)
        }
    }

    func testSummaryDocumentAndNotesUseTheSameActualListAndChipRenderer() async throws {
        let source = "- First\n  - Nested\n- [x] Done\n`code` [label](https://example.com)\n\nTail"
        let summary = NoteSummary(id: UUID(), body: source, writtenAt: "2026-11-13T09:00:00.000")
        let host = NSHostingView(rootView: SummaryDocument(summary: summary, signature: "Test")
            .frame(width: 700, height: 600, alignment: .top).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let summaryEditor = try XCTUnwrap(NotesEditorTests().findEditor(host))
        let db = try MeetDatabase(url: nil), id = UUID()
        let (notesWindow, notes) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
        defer { notesWindow.close() }
        notes.setSelectedRange(NSRange(location: source.utf16.count, length: 0)); try await settle(notes)
        XCTAssertFalse(summaryEditor.isEditable); XCTAssertTrue(notes.isEditable)
        let summaryChips = try chips(summaryEditor), notesChips = try chips(notes)
        XCTAssertEqual(summaryChips.map(\.kind), ["code", "link"])
        XCTAssertEqual(summaryChips.map { $0.rect.size }, notesChips.map { $0.rect.size })
        let summaryMarkers = try fragments(summaryEditor).flatMap { $0.listMarkerDecorations(at: .zero) }
        let notesMarkers = try fragments(notes).flatMap { $0.listMarkerDecorations(at: .zero) }
        XCTAssertEqual(summaryMarkers.count, 3)
        XCTAssertEqual(summaryMarkers.map(\.rect), notesMarkers.map(\.rect))
        XCTAssertEqual(summary.body, source)
        try db.notesModel.closeEditor(); XCTAssertEqual(try db.notesModel.body(for: id), source)
    }

    func testLooseListWidensEarlierItemsWhenTenthItemIsInsertedAndRestoresOnUndo() async throws {
        let source = (1...9).map { _ in "1. Item" }.joined(separator: "\n\n") + "\n\nTail"
        let db = try MeetDatabase(url: nil), id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
        defer { window.close() }
        window.makeFirstResponder(editor)
        let before = try XCTUnwrap(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat)
        let insertion = (source as NSString).range(of: "Tail").location
        editor.setSelectedRange(NSRange(location: insertion, length: 0))
        editor.insertText("1. Item\n\n", replacementRange: editor.selectedRange()); try await settle(editor)
        let after = try XCTUnwrap(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat)
        XCTAssertGreaterThan(after, before)
        editor.undoManager?.undo(); try await settle(editor)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat, before)
    }

    func testLongLooseListScopesMergeSeparatorsAndStopAtProse() {
        let loose = (0..<800).map { _ in "1. Item" }.joined(separator: "\n\n")
        let source = "Intro\n\n" + loose + "\n\nBetween\n\n- Task\n\n- Next\n\nTail"
        let blocks = BlockParser.parse(source), ns = source as NSString
        XCTAssertGreaterThanOrEqual(blocks.filter { $0.kind == .list }.count, 800)
        let scopes = DocumentListMetrics.contiguousListRanges(blocks: blocks)
        XCTAssertEqual(scopes, [ns.range(of: loose + "\n"), ns.range(of: "- Task\n\n- Next\n")])
        XCTAssertFalse(scopes.contains { NSIntersectionRange($0, ns.range(of: "Between")).length > 0 })
        XCTAssertTrue(DocumentListMetrics.contiguousListRanges(blocks: BlockParser.parse("Only prose\n")).isEmpty)
    }

    func testLongLooseListUndoRestoresAllColumnsAndTheOriginalMarkdown() async throws {
        let source = (0..<799).map { $0 == 0 ? "201. Item" : "1. Item" }.joined(separator: "\n\n") + "\n\nTail"
        let db = try MeetDatabase(url: nil), id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
        defer { window.close() }
        window.makeFirstResponder(editor)
        let before = try XCTUnwrap(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat)
        let insertion = (source as NSString).range(of: "Tail").location
        editor.setSelectedRange(NSRange(location: insertion, length: 0))
        editor.insertText("1. Item\n\n", replacementRange: editor.selectedRange()); try await settle(editor)
        XCTAssertEqual(editor.textStorage?.attribute(.orderedMarker, at: insertion, effectiveRange: nil) as? String, "1000.")
        XCTAssertGreaterThan(try XCTUnwrap(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat), before)
        editor.undoManager?.undo(); try await settle(editor)
        XCTAssertEqual(editor.string, source)
        let last = (source as NSString).range(of: "1. Item", options: .backwards).location
        XCTAssertEqual(editor.textStorage?.attribute(.orderedMarker, at: last, effectiveRange: nil) as? String, "999.")
        XCTAssertEqual(editor.textStorage?.attribute(.orderedMarkerColumn, at: 0, effectiveRange: nil) as? CGFloat, before)
        try db.notesModel.closeEditor(); XCTAssertEqual(try db.notesModel.body(for: id), source)
    }

    func testItemSpacingOnlyRestoresTheFinalGapAfterUndo() async throws {
        var c = MarkdownEditorConfiguration.default
        c.lists.itemSpacing = 8; c.paragraph.spacing = 12
        let source = "- First\n\n- Last\n\nTail", ns = source as NSString
        let (window, editor) = try await mount(source, editable: true, configuration: c)
        defer { window.close() }
        window.makeFirstResponder(editor)
        let last = ns.range(of: "Last").location
        func gap() throws -> CGFloat {
            try XCTUnwrap(editor.textStorage?.attribute(.paragraphStyle, at: last, effectiveRange: nil) as? NSParagraphStyle).paragraphSpacing
        }
        XCTAssertEqual(try gap(), 12)
        editor.setSelectedRange(NSRange(location: ns.range(of: "Tail").location, length: 0))
        editor.insertText("- New\n\n", replacementRange: editor.selectedRange()); try await settle(editor)
        XCTAssertEqual(try gap(), 8)
        editor.undoManager?.undo(); try await settle(editor)
        XCTAssertEqual(try gap(), 12)
        XCTAssertEqual(editor.string, source)
    }

    func testOrderedMetricsKeepNestedRunsAndScopedRestylesIndependent() throws {
        let source = "1. Parent\n  9. Child\n  1. Child\n1. Parent\n  1. New child\n\nProse\n\n1. Fresh"
        let ns = source as NSString, c = config
        let blocks = DocumentAST.parse(source)
        let font = try XCTUnwrap(NSFont(name: MeetTypography.fontName, size: 16))
        let metrics = DocumentListMetrics.ordered(blocks: blocks, ns: ns, font: font, style: c.lists)
        let child = ns.range(of: "9. Child").location, second = ns.range(of: "1. Child").location
        let newChild = ns.range(of: "1. New child").location, fresh = ns.range(of: "1. Fresh").location
        XCTAssertEqual(metrics[child]?.number, "9."); XCTAssertEqual(metrics[second]?.number, "10.")
        XCTAssertGreaterThan(try XCTUnwrap(metrics[child]?.columnWidth), 14)
        XCTAssertEqual(metrics[newChild]?.number, "1."); XCTAssertEqual(metrics[newChild]?.columnWidth, 14)
        XCTAssertEqual(metrics[fresh]?.number, "1."); XCTAssertEqual(metrics[fresh]?.columnWidth, 14)
        let styled = NSMutableAttributedString(string: source)
        for (range, attrs) in MarkdownASTStyler.styleAttributes(text: source, fontName: MeetTypography.fontName,
            fontSize: 16, scopedRanges: [ns.paragraphRange(for: NSRange(location: child, length: 0))], configuration: c) {
            styled.addAttributes(attrs, range: range)
        }
        XCTAssertEqual(styled.attribute(.orderedMarkerColumn, at: child, effectiveRange: nil) as? CGFloat, metrics[child]?.columnWidth)
    }

    func testNotesRenderingAndCaretTransitionsPersistTheOriginalMarkdown() async throws {
        let source = "- [x] Done\n`code` [link](https://example.com)\n\nTail"
        let db = try MeetDatabase(url: nil), id = UUID()
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: id, text: source)
        defer { window.close() }
        editor.setSelectedRange(NSRange(location: source.utf16.count, length: 0)); try await settle(editor)
        XCTAssertEqual(try chips(editor).count, 2)
        editor.setSelectedRange(NSRange(location: (source as NSString).range(of: "code").location, length: 0)); try await settle(editor)
        XCTAssertEqual(try chips(editor).count, 1)
        try db.notesModel.closeEditor()
        XCTAssertEqual(try db.notesModel.body(for: id), source)
    }
}
