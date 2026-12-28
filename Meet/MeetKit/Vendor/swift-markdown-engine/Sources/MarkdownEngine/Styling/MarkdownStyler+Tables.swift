//
//  MarkdownStyler+Tables.swift
//  MarkdownEngine
//
//  GFM tables. The block is rendered to a single NSImage and emitted via
//  the same collapsedSource path block-LaTeX uses, so the source stays
//  in sync with the document but the user only sees the rendered grid
//  when the caret is outside the table.
//

import AppKit
import CoreText
import Foundation

/// The raster keeps the exact formatted strings it draws for typography diagnostics.
/// Arrays share the attributed strings already retained by NSImage's drawing closure.
final class RenderedTableImage: NSImage {
    var headerCells: [NSAttributedString] = []
    var bodyCells: [[NSAttributedString]] = []
    var columnWidths: [CGFloat] = []
    var rowContentHeights: [CGFloat] = []
}

extension MarkdownStyler {

    enum TableAlignment {
        case left
        case center
        case right
    }

    struct ParsedTable {
        let header: [String]
        let alignments: [TableAlignment]
        let rows: [[String]]
    }

    /// Rendered-table image cache. A table's pixels depend only on its source,
    /// font, colors, and appearance — so identical keys can reuse the NSImage
    /// instead of re-rendering every inactive table on every keystroke.
    private static let tableImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // Must exceed a document's unique-table count or a full restyle (load /
        // theme / font change) re-renders every table (same thrash class as the
        // metadata cap). NSCache still auto-evicts under memory pressure.
        cache.countLimit = 2048
        return cache
    }()

    /// Pixel-level fingerprint of a theme color: its sRGB components resolved
    /// under `appearance`. NSColor descriptions are not sound identities —
    /// named dynamic colors describe by name only (two providers collide),
    /// unnamed ones by per-instance UUID (never hit) — so key on what actually
    /// reaches the bitmap.
    private static func colorKey(_ color: NSColor, under appearance: NSAppearance) -> String {
        var srgb: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            srgb = color.usingColorSpace(.sRGB)
        }
        guard let c = srgb else { return "\(color)" }
        return String(format: "%.4f,%.4f,%.4f,%.4f",
                      c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }

    /// Resolving six colors per table per keystroke is measurable (10 tables ×
    /// 6 appearance-scoped resolutions). The resolved prefix depends only on
    /// the color INSTANCES + appearance + font, so memoize it by identity —
    /// theme copies keep the same NSColor references across keystrokes.
    private static let themeKeyLock = NSLock()
    private static var themeKeyCache: [String: String] = [:]

    private static func themeKeyPrefix(ctx: StylingContext, appearance: NSAppearance) -> String {
        let theme = ctx.configuration.theme
        let style = ctx.configuration.table
        let styleColors = [style.bodyFill, style.borderColor, style.headerFill, style.headerTextColor,
                           style.headerRuleColor, style.rowRuleColor, style.columnRuleColor, style.strongTextColor, theme.strikethroughTextColor, theme.strikethroughColor]
        let scalarKey = "\(style.cellHorizontalPadding)|\(style.cellVerticalPadding)|\(String(describing: style.tracking))|\(String(describing: style.strongWeight))|\(String(describing: style.italicObliqueness))|\(String(describing: style.codeFont))|\(style.fillsAvailableWidth)|\(style.inlineCodeFontSizeScale)|\(style.borderWidth)|\(style.cornerRadius)|\(String(describing: style.headerFontWeight?.rawValue))|\(style.tabularDigitsInRightAlignedColumns)|\(String(describing: ctx.configuration.paragraph.lineHeight))|\(String(describing: ctx.configuration.paragraph.tracking))"
        let colorIdentity = styleColors.map { $0.map { String(describing: ObjectIdentifier($0)) } ?? "upstream" }.joined(separator: "|")
        let shortCellKey = String(describing: style.nonWrappingCharacterLimit)
        let identity = shortCellKey + "|" + scalarKey + "|" + colorIdentity + "|" + "\(ctx.baseFont.fontName)|\(ctx.baseFont.pointSize)|\(appearance.name.rawValue)|"
            + "\(ObjectIdentifier(theme.bodyText))|\(ObjectIdentifier(theme.mutedText))|"
            + "\(ObjectIdentifier(theme.highlightColor))|\(ObjectIdentifier(ctx.codeBackgroundColor))|"
            + "\(ObjectIdentifier(theme.latexLightModeText))|\(ObjectIdentifier(theme.latexDarkModeText))|"
            + "\(ObjectIdentifier(type(of: ctx.services.latex)))"

        themeKeyLock.lock()
        if let cached = themeKeyCache[identity] {
            themeKeyLock.unlock()
            return cached
        }
        themeKeyLock.unlock()

        // Every input renderTable reads must be in the key: fonts, all theme
        // colors it draws with, and the latex renderer (by type — a NoOp and a
        // real renderer must not share entries).
        let styleKey = styleColors.map { $0.map { colorKey($0, under: appearance) } ?? "upstream" }.joined(separator: "|")
        let prefix = shortCellKey + "|" + scalarKey + "|" + styleKey + "|" + [
            ctx.baseFont.fontName,
            "\(ctx.baseFont.pointSize)",
            appearance.name.rawValue,
            colorKey(theme.bodyText, under: appearance),
            colorKey(theme.mutedText, under: appearance),
            colorKey(theme.highlightColor, under: appearance),
            colorKey(ctx.codeBackgroundColor, under: appearance),
            colorKey(theme.latexLightModeText, under: appearance),
            colorKey(theme.latexDarkModeText, under: appearance),
            "\(ObjectIdentifier(type(of: ctx.services.latex)))",
        ].joined(separator: "|")

        themeKeyLock.lock()
        if themeKeyCache.count > 32 { themeKeyCache.removeAll() }
        themeKeyCache[identity] = prefix
        themeKeyLock.unlock()
        return prefix
    }

    /// Parse + content-hash for a table source, memoized: both are pure in
    /// the source text but were recomputed for every table on every keystroke
    /// (the non-render share of styleTables). FIFO-capped like the block token
    /// memo — the cap MUST exceed a document's table count, else cyclic access
    /// over the full table set is Bélády-pessimal under FIFO (~100% miss) and
    /// every table re-parses+re-hashes every keystroke.
    private static let tableMetaCap = 8192
    private static let tableMetaLock = NSLock()
    private static var tableMetaCache: [String: (parsed: ParsedTable?, hash: Int)] = [:]
    private static var tableMetaOrder: [String] = []

    static func tableMeta(for source: String) -> (parsed: ParsedTable?, hash: Int) {
        tableMetaLock.lock()
        if let cached = tableMetaCache[source] {
            tableMetaLock.unlock()
            return cached
        }
        tableMetaLock.unlock()

        let computed = (parseTableSource(source), stableTableContentHash(for: source))

        tableMetaLock.lock()
        if tableMetaCache[source] == nil {
            tableMetaCache[source] = computed
            tableMetaOrder.append(source)
            if tableMetaOrder.count > tableMetaCap {
                tableMetaCache[tableMetaOrder.removeFirst()] = nil
            }
        }
        tableMetaLock.unlock()
        return computed
    }

    /// Returns the rendered image for `source`, from cache when possible.
    /// `rendered` is true only when a fresh render actually happened.
    /// `availableWidth` caps the table's width (cells wrap onto extra lines);
    /// it is part of the cache key because the layout depends on it.
    static func tableImage(
        for source: String,
        parsed: ParsedTable,
        ctx: StylingContext,
        appearance: NSAppearance,
        availableWidth: CGFloat
    ) -> (image: NSImage, rendered: Bool) {
        // Rendering consumes the exact point width. Key it losslessly as well:
        // fractional SwiftUI/split-view widths can differ by more than 0.5 pt
        // while rounding to the same integer, which would otherwise reuse a
        // stale image with the wrong wrapping, height, or right inset.
        let widthKey = Double(availableWidth).bitPattern
        // The extension registry is part of the key: `==x==` in a cell renders
        // highlighted under one config and literal under another — those must
        // never share a cached image.
        let extensionKey = ctx.configuration.extensionRegistry.fingerprint
        let key = (themeKeyPrefix(ctx: ctx, appearance: appearance) + "|x\(extensionKey)|w\(widthKey)|" + source) as NSString
        if let cached = tableImageCache.object(forKey: key) {
            return (cached, false)
        }
        let image = renderTable(
            parsed,
            baseFont: ctx.baseFont,
            theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor,
            latex: ctx.services.latex,
            appearance: appearance,
            availableWidth: availableWidth,
            extensions: ctx.configuration.extensions,
            style: ctx.configuration.table,
            paragraph: ctx.configuration.paragraph
        )
        tableImageCache.setObject(image, forKey: key)
        return (image, true)
    }

    static func styleTables(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        // Per-content occurrence counter so identical tables get distinct sourceIDs.
        var occurrenceByContentHash: [Int: Int] = [:]
        var tableCount = 0
        var renderedCount = 0
        let tablesT0 = DispatchTime.now().uptimeNanoseconds
        // Iterate the pre-classified table array (not all document tokens).
        // The occurrence counter exists for stable duplicate-table sourceIDs,
        // and a sourceID is only CONSUMED by a table that renders this pass
        // (inactive + in scope). Equal content implies equal source length,
        // so only tables sharing a length with a rendering table can affect
        // its occurrence index — every other inactive table skips the
        // substring + parse/hash AND the .spellingState write (applied
        // UNCLIPPED, it used to touch every table in the document on every
        // keystroke). Typing prose renders no table → all tables skip.
        let tableIndexed = ctx.tableIndexed
        var neededLengths: Set<Int> = []
        for (idx, token) in tableIndexed
        where !ctx.activeTokenIndices.contains(idx) && !ctx.outsideScope(token.range) {
            neededLengths.insert(token.range.length)
        }
        var skippedCount = 0
        var metaNanos: UInt64 = 0
        for (idx, token) in tableIndexed {
            tableCount += 1
            if !ctx.activeTokenIndices.contains(idx),
               !neededLengths.contains(token.range.length) {
                skippedCount += 1
                continue
            }
            // Tokenizer already drops tables overlapping fenced code, so no re-check here.
            attrs.append((token.range, [.spellingState: 0]))

            let metaT0 = DispatchTime.now().uptimeNanoseconds
            let source = ctx.nsText.substring(with: token.range)
            let meta = tableMeta(for: source)
            metaNanos &+= DispatchTime.now().uptimeNanoseconds - metaT0
            guard let parsed = meta.parsed else { continue }

            // Advance occurrence index even for active/out-of-scope tables so
            // inactive duplicates keep stable sourceIDs.
            let occurrenceIndex = occurrenceByContentHash[meta.hash, default: 0]
            occurrenceByContentHash[meta.hash] = occurrenceIndex + 1

            let isActive = ctx.activeTokenIndices.contains(idx)
            if isActive {
                // Caret inside the table — show editable source, pipes muted like other syntax.
                let muted = ctx.configuration.theme.mutedText
                let body = ctx.configuration.theme.bodyText
                attrs.append((token.range, [.foregroundColor: body, .font: ctx.baseFont]))
                // Mute each `|` so the structure stays legible while editing.
                let end = NSMaxRange(token.range)
                var i = token.range.location
                while i < end {
                    if ctx.nsText.character(at: i) == 0x7C {   // '|'
                        attrs.append((NSRange(location: i, length: 1), [.foregroundColor: muted]))
                    }
                    i += 1
                }
                continue
            }

            // Outside the restyle scope the anchor attrs would be clipped away
            // at application time — skip the render lookup and anchor build
            // (occurrence bookkeeping above already ran, keeping IDs stable).
            if ctx.outsideScope(token.range) { continue }

            if let tracking = ctx.configuration.table.tracking { attrs.append((token.range, [.kern: tracking])) }
            // See renderTable: resolve table colors under the text view's real appearance.
            let renderAppearance = ctx.layoutBridge?.firstTextContainer?.textView?.effectiveAppearance
                ?? NSApp.effectiveAppearance
            // Cells wrap to the container width (Obsidian-style); the render
            // only exceeds it when the per-column floors genuinely don't fit,
            // in which case the scrollable overlay below takes over.
            let containerWidth = effectiveContainerWidth(for: ctx)
            let (image, rendered) = tableImage(
                for: source,
                parsed: parsed,
                ctx: ctx,
                appearance: renderAppearance,
                availableWidth: containerWidth
            )
            if rendered { renderedCount += 1 }
            let imageBounds = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
            // Wide tables → scrollable mode (NSScrollView overlay); narrow → collapsed.
            // Geometry is fractional in split-view and SwiftUI layouts. Use
            // only a floating-point noise allowance here; a real sub-point
            // overflow still needs horizontal scrolling.
            let widthEpsilon = max(
                image.size.width.ulp,
                containerWidth.ulp
            ) * 8
            let isWide = image.size.width - containerWidth > widthEpsilon
            let computedSourceID = stableTableSourceID(
                for: source,
                occurrenceIndex: occurrenceIndex
            )
            let mode: RenderedStandaloneBlockMode = isWide
                ? .collapsedSourceScrollable(
                    markerTexts: [],
                    displayWidth: containerWidth,
                    sourceID: computedSourceID
                )
                : .collapsedSource(markerTexts: [])
            _ = appendRenderedStandaloneBlock(
                for: token,
                rawContent: source,
                image: image,
                imageBounds: imageBounds,
                paragraphSpacingBefore: ctx.configuration.table.spacingBefore ?? ctx.baseDefaultLineHeight * 0.5,
                paragraphSpacing: ctx.configuration.table.spacingAfter ?? ctx.baseDefaultLineHeight * 0.5,
                alignment: .left,
                mode: mode,
                restyleOnWidthChange: true,
                ctx: ctx,
                attrs: &attrs
            )
        }
        if tableCount > 0 {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - tablesT0) / 1_000_000
            let metaMs = Double(metaNanos) / 1_000_000
            PerfTrace.note { "styleTables scanned=\(tableCount) tables (skipped=\(skippedCount)), re-rendered=\(renderedCount) NSImage in \(String(format: "%.2f", ms))ms (substring+meta=\(String(format: "%.2f", metaMs))ms)" }
        }
        return attrs
    }

    // MARK: - Parsing

    static func parseTableSource(_ source: String) -> ParsedTable? {
        let rawLines = source.components(separatedBy: CharacterSet.newlines)
        let lines = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2 else { return nil }

        let header = parseTableRow(lines[0])
        let alignments = parseTableAlignments(lines[1])
        guard !header.isEmpty, !alignments.isEmpty else { return nil }

        let columnCount = max(header.count, alignments.count)
        let bodyLines = Array(lines.dropFirst(2))

        func pad<T>(_ array: [T], to count: Int, with fill: T) -> [T] {
            if array.count == count { return array }
            if array.count > count { return Array(array.prefix(count)) }
            return array + Array(repeating: fill, count: count - array.count)
        }

        let paddedHeader = pad(header, to: columnCount, with: "")
        let paddedAlign = pad(alignments, to: columnCount, with: .left)
        let rows = bodyLines.map { pad(parseTableRow($0), to: columnCount, with: "") }

        return ParsedTable(header: paddedHeader, alignments: paddedAlign, rows: rows)
    }

    /// Splits on UNESCAPED `|` only. GFM escapes the delimiter as `\\|`, and
    /// the escape wins over every inline context (a table row is split before
    /// inline parsing runs) — so a cell holding `` `a \\| b` `` is one cell, not
    /// two. Splitting on the raw character silently truncated such a row to the
    /// header's column count.
    private static func parseTableRow(_ line: String) -> [String] {
        var s = Substring(line.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("|") { s = s.dropFirst() }
        if s.hasSuffix("|"), !s.dropLast().hasSuffix("\\") { s = s.dropLast() }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in s {
            if escaped {
                // Only the delimiter escape is resolved here; every other `\x`
                // stays intact so inline parsing still owns its own escapes.
                if ch == "|" { current.append("|") } else { current.append("\\"); current.append(ch) }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseTableAlignments(_ line: String) -> [TableAlignment] {
        let cells = parseTableRow(line)
        return cells.map { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            let leading = trimmed.hasPrefix(":")
            let trailing = trimmed.hasSuffix(":")
            switch (leading, trailing) {
            case (true, true): return .center
            case (false, true): return .right
            default: return .left
            }
        }
    }

    // MARK: - Inline-formatted cell strings

    /// `<br>` → a real newline. A GFM row IS one source line, so `<br>` is the
    /// only in-cell line break the format has; without this it drew literally.
    static func expandCellLineBreaks(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"<br\s*/?>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    /// Raw cell → `NSAttributedString`: inline markdown applied, markers stripped, LaTeX as attachments.
    static func formattedCellString(
        _ raw: String,
        baseFont: NSFont,
        header: Bool,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        extensions: [any MarkdownExtension] = [],
        tableStyle: TableStyle = .default,
        tabularDigits: Bool = false,
        tracking: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        let descriptor = baseFont.fontDescriptor
        let pointSize = baseFont.pointSize
        let codeFont = tableStyle.codeFont ?? NSFont.monospacedSystemFont(ofSize: pointSize * tableStyle.inlineCodeFontSizeScale, weight: .regular)
        let startFont = header
            ? tableStyle.headerFontWeight.map { documentFont(baseFont, weight: $0) }
                ?? (NSFont(descriptor: descriptor.withSymbolicTraits(.bold), size: pointSize) ?? baseFont)
            : baseFont
        var cellTheme = theme
        if header, let color = tableStyle.headerTextColor { cellTheme.bodyText = color }
        let out = NSMutableAttributedString()
        var extensionsByID: [String: any MarkdownExtension] = [:]
        for ext in extensions { extensionsByID[ext.id] = ext }
        // Substituted BEFORE inline parsing so the AST offsets index the same
        // string that gets drawn.
        let raw = expandCellLineBreaks(raw)
        appendInlineCell(
            InlineParser.parse(raw, registry: ExtensionRegistry(extensions: extensions)),
            in: raw as NSString, into: out,
            font: startFont, baseDescriptor: descriptor, pointSize: pointSize,
            codeFont: codeFont, theme: cellTheme, codeBackgroundColor: codeBackgroundColor, latex: latex,
            extensionsByID: extensionsByID, strongWeight: tableStyle.strongWeight,
            strongTextColor: header ? nil : tableStyle.strongTextColor, italicObliqueness: tableStyle.italicObliqueness
        )
        let full = NSRange(location: 0, length: out.length)
        if let tracking = tableStyle.tracking ?? tracking { out.addAttribute(.kern, value: tracking, range: full) }
        if let lineHeight {
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = lineHeight; paragraph.maximumLineHeight = lineHeight
            paragraph.lineBreakMode = .byWordWrapping
            out.addAttribute(.paragraphStyle, value: paragraph, range: full)
        }
        if tabularDigits {
            out.enumerateAttribute(.font, in: full) { value, range, _ in
                guard let font = value as? NSFont else { return }
                let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: [
                    [NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                     NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]
                ]])
                if let tabular = NSFont(descriptor: descriptor, size: font.pointSize) { out.addAttribute(.font, value: tabular, range: range) }
            }
        }
        return out
    }

    /// Compose `current`'s bold/italic traits with `kind` so nested emphasis stacks (italic+bold).
    private static func composeEmphasis(
        _ current: NSFont, _ kind: EmphasisKind,
        baseDescriptor: NSFontDescriptor, pointSize: CGFloat, strongWeight: CGFloat?, italicObliqueness: CGFloat?
    ) -> NSFont {
        let strong = kind == .bold || kind == .boldItalic
        let weighted = strong && strongWeight != nil ? documentStrongFont(current, weight: strongWeight) : current
        var traits: NSFontDescriptor.SymbolicTraits = []
        if strong && strongWeight == nil { traits.insert(.bold) }
        if kind == .italic || kind == .boldItalic { traits.insert(.italic) }
        return MarkdownASTStyler.adding(traits, to: weighted, italicObliqueness: italicObliqueness)
    }

    /// Walk the inline AST into marker-stripped runs; LaTeX as attachments, links/embeds emitted raw.
    private static func appendInlineCell(
        _ nodes: [InlineNode],
        in ns: NSString,
        into out: NSMutableAttributedString,
        font: NSFont,
        baseDescriptor: NSFontDescriptor,
        pointSize: CGFloat,
        codeFont: NSFont,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        extensionsByID: [String: any MarkdownExtension] = [:], strongWeight: CGFloat? = nil,
        strongTextColor: NSColor? = nil, italicObliqueness: CGFloat? = nil
    ) {
        func recurse(_ children: [InlineNode], _ f: NSFont, color: NSColor? = nil) {
            var childTheme = theme
            if let color { childTheme.bodyText = color }
            appendInlineCell(children, in: ns, into: out, font: f, baseDescriptor: baseDescriptor,
                             pointSize: pointSize, codeFont: codeFont, theme: childTheme,
                             codeBackgroundColor: codeBackgroundColor, latex: latex,
                             extensionsByID: extensionsByID, strongWeight: strongWeight,
                             strongTextColor: strongTextColor, italicObliqueness: italicObliqueness)
        }
        func appendPlain(_ range: NSRange, _ f: NSFont) {
            out.append(NSAttributedString(string: ns.substring(with: range),
                                          attributes: [.font: f, .foregroundColor: theme.bodyText]))
        }
        for node in nodes {
            switch node {
            case .text(let r):
                appendPlain(r, font)
            case .escape(_, let character, _):
                appendPlain(character, font)
            case .emphasis(let kind, _, _, let children):
                recurse(children, composeEmphasis(font, kind, baseDescriptor: baseDescriptor, pointSize: pointSize,
                    strongWeight: strongWeight, italicObliqueness: italicObliqueness),
                    color: kind == .italic ? nil : strongTextColor)
            case .ext(let extNode):
                let start = out.length
                if extNode.children.isEmpty {
                    appendPlain(extNode.contentRange, font)
                } else {
                    recurse(extNode.children, font)
                }
                if out.length > start, let ext = extensionsByID[extNode.extensionID] {
                    let span = NSRange(location: start, length: out.length - start)
                    var attributes = ext.contentAttributes(theme: theme)
                    // A cell rasterizes through NSAttributedString drawing, which
                    // knows nothing of the line-box fill the layout fragment paints
                    // — fall back to the glyph-box background so a highlight inside
                    // a table still has one.
                    if let fill = attributes.removeValue(forKey: .markdownBlockBackground) {
                        attributes[.backgroundColor] = fill
                    }
                    out.addAttributes(attributes, range: span)
                }
            case .code(_, let content):
                out.append(NSAttributedString(string: ns.substring(with: content), attributes: [
                    .font: codeFont, .backgroundColor: codeBackgroundColor, .foregroundColor: theme.bodyText
                ]))
            case .inlineLatex(let range, let content, _):
                if let entry = latex.render(
                    latex: ns.substring(with: content),
                    mode: .inline,
                    fontSize: pointSize,
                    theme: theme
                ) {
                    let attachment = NSTextAttachment()
                    attachment.image = entry.image
                    attachment.bounds = CGRect(x: 0, y: entry.baselineOffset,
                                               width: entry.size.width, height: entry.size.height)
                    out.append(NSAttributedString(attachment: attachment))
                } else {
                    appendPlain(range, font)   // renderer unavailable → keep raw `$…$`
                }
            case .link(let range, _, _, _, _),
                 .image(let range, _, _, _),
                 .wikiLink(let range, _, _, _),
                 .imageEmbed(let range, _, _):
                appendPlain(range, font)
            }
        }
    }

    // MARK: - Rendering

    static func renderTable(
        _ table: ParsedTable,
        baseFont: NSFont,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        appearance: NSAppearance,
        availableWidth: CGFloat,
        extensions: [any MarkdownExtension] = [],
        style: TableStyle = .default,
        paragraph: ParagraphStyle = .default
    ) -> NSImage {
        let columnCount = table.alignments.count
        let cellHPadding = style.cellHorizontalPadding
        let cellVPadding = style.cellVerticalPadding
        let borderWidth = max(0, style.borderWidth)
        // Resolve under the real appearance: `.withAlphaComponent()` freezes a dynamic color otherwise.
        func mutedColor(alpha: CGFloat) -> NSColor {
            var resolved: NSColor = theme.mutedText
            appearance.performAsCurrentDrawingAppearance {
                resolved = theme.mutedText.usingColorSpace(.sRGB) ?? theme.mutedText
            }
            return resolved.withAlphaComponent(alpha)
        }
        let borderColor = style.borderColor ?? mutedColor(alpha: 0.5)
        let baseLineHeight = paragraph.lineHeight ?? ceil(baseFont.ascender - baseFont.descender + baseFont.leading)
        let minColumnContentWidth: CGFloat = 16

        // Pre-format every cell so width measurement and drawing share one NSAttributedString.
        func isNumericColumn(_ column: Int) -> Bool {
            guard style.tabularDigitsInRightAlignedColumns, table.alignments.indices.contains(column) else { return false }
            if case .right = table.alignments[column] { return true }
            return false
        }
        let headerCells = table.header.enumerated().map { column, cell in
            formattedCellString(cell, baseFont: baseFont, header: true, theme: theme,
                codeBackgroundColor: codeBackgroundColor, latex: latex, extensions: extensions,
                tableStyle: style, tabularDigits: isNumericColumn(column), tracking: paragraph.tracking, lineHeight: paragraph.lineHeight)
        }
        let bodyCells = table.rows.map { row in
            row.enumerated().map { column, cell in
                formattedCellString(cell, baseFont: baseFont, header: false, theme: theme,
                    codeBackgroundColor: codeBackgroundColor, latex: latex, extensions: extensions,
                    tableStyle: style, tabularDigits: isNumericColumn(column), tracking: paragraph.tracking, lineHeight: paragraph.lineHeight)
            }
        }

        // CSS automatic table layout (W3C 17.5.2.2), which is what browser-based
        // editors like Obsidian get for free: each column has a MAXIMUM width
        // (content on one line) and a MINIMUM width (MCW — content may wrap but
        // must not overflow, i.e. the widest unbreakable whitespace-separated
        // segment). Measured segment-by-segment: a too-narrow boundingRect
        // would emergency-break INSIDE words and understate the minimum.
        func widestUnbreakableSegment(
            _ cell: NSAttributedString,
            breakableThreshold: CGFloat? = nil,
            breakableFloor: CGFloat = 0
        ) -> CGFloat {
            let str = cell.string as NSString
            let whitespace = CharacterSet.whitespacesAndNewlines
            var widest: CGFloat = 0
            var segStart = -1
            for i in 0...str.length {
                let isBreak = i == str.length || {
                    guard let scalar = Unicode.Scalar(str.character(at: i)) else { return false }
                    return whitespace.contains(scalar)
                }()
                if isBreak {
                    if segStart >= 0 {
                        let segment = cell.attributedSubstring(from: NSRange(location: segStart, length: i - segStart))
                        let width = ceil(segment.size().width)
                        let demand = if let threshold = breakableThreshold, width > threshold { breakableFloor } else { width }
                        widest = max(widest, demand)
                        segStart = -1
                    }
                } else if segStart < 0 {
                    segStart = i
                }
            }
            return widest
        }
        var maxWidths = [CGFloat](repeating: minColumnContentWidth, count: columnCount)
        var minWidths = [CGFloat](repeating: minColumnContentWidth, count: columnCount)
        var textColumns = Set<Int>()
        // `size()` lays a cell out as ONE line, so a cell broken by `<br>`
        // would report the sum of its lines as its natural width.
        func naturalWidth(_ cell: NSAttributedString) -> CGFloat {
            guard cell.string.contains("\n") else { return ceil(cell.size().width) }
            return ceil(cell.boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            ).width)
        }
        let longTokenBreakThreshold: CGFloat = 200
        let longTokenMinFloor: CGFloat = 120
        func considerCell(_ cell: NSAttributedString, col: Int) {
            let natural = naturalWidth(cell)
            maxWidths[col] = max(maxWidths[col], natural)
            if let limit = style.nonWrappingCharacterLimit {
                if cell.string.count <= limit {
                    minWidths[col] = max(minWidths[col], natural)
                } else {
                    // Long prose keeps ordinary words (<= 200 pt) unbroken while
                    // long unbreakable tokens (> 200 pt, e.g. URLs) demand 120 pt
                    // and wrap inside the cell.
                    textColumns.insert(col)
                    let floor = widestUnbreakableSegment(
                        cell,
                        breakableThreshold: longTokenBreakThreshold,
                        breakableFloor: longTokenMinFloor
                    )
                    minWidths[col] = max(minWidths[col], min(natural, floor))
                }
            } else {
                minWidths[col] = max(minWidths[col], widestUnbreakableSegment(cell))
            }
        }
        for (i, cell) in headerCells.enumerated() where i < columnCount {
            considerCell(cell, col: i)
        }
        for row in bodyCells {
            for (i, cell) in row.enumerated() where i < columnCount {
                considerCell(cell, col: i)
            }
        }

        // Distribute the available width:
        // - everything fits on one line → natural (maximum) widths;
        // - too wide → shrink to the available width, but never below a
        //   column's longest unbreakable word; the slack above the minimums is
        //   distributed proportionally to each column's (max − min) stretch;
        // - even the minimums don't fit (many-column tables) → columns stay at
        //   their minimums, the table renders wider than the container, and
        //   the horizontal-scroll overlay takes over as before.
        let chrome = CGFloat(columnCount) * 2 * cellHPadding
            + CGFloat(columnCount + 1) * borderWidth
        let contentAvailable = availableWidth - chrome
        let sumMax = maxWidths.reduce(0, +)
        let sumMin = minWidths.reduce(0, +)
        var columnWidths = maxWidths
        if style.fillsAvailableWidth, contentAvailable > sumMax, columnCount > 0 {
            let flexible = textColumns.isEmpty ? Set(0..<columnCount) : textColumns
            let extra = (contentAvailable - sumMax) / CGFloat(flexible.count)
            columnWidths = maxWidths.enumerated().map { $0.element + (flexible.contains($0.offset) ? extra : 0) }
        } else if contentAvailable > 0, sumMax > contentAvailable {
            if sumMin >= contentAvailable {
                columnWidths = minWidths
            } else {
                let extra = contentAvailable - sumMin
                let totalStretch = sumMax - sumMin
                columnWidths = zip(minWidths, maxWidths).map { mn, mx in
                    mn + (mx - mn) / totalStretch * extra
                }
            }
        }

        // Per-row heights: each row is as tall as its tallest (wrapped) cell.
        func cellHeight(_ cell: NSAttributedString, col: Int) -> CGFloat {
            let bounds = cell.boundingRect(
                with: NSSize(width: columnWidths[col], height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            )
            return ceil(bounds.height)
        }
        let rowCount = 1 + table.rows.count // header + body rows
        var rowContentHeights = [CGFloat](repeating: baseLineHeight, count: rowCount)
        for (i, cell) in headerCells.enumerated() where i < columnCount {
            rowContentHeights[0] = max(rowContentHeights[0], cellHeight(cell, col: i))
        }
        for (rowIdx, row) in bodyCells.enumerated() {
            for (i, cell) in row.enumerated() where i < columnCount {
                rowContentHeights[rowIdx + 1] = max(rowContentHeights[rowIdx + 1], cellHeight(cell, col: i))
            }
        }

        let totalWidth = columnWidths.reduce(0, +)
            + CGFloat(columnCount) * 2 * cellHPadding
            + CGFloat(columnCount + 1) * borderWidth
        let totalHeight = rowContentHeights.reduce(0) { $0 + $1 + 2 * cellVPadding }
            + CGFloat(rowCount + 1) * borderWidth

        let size = NSSize(width: totalWidth, height: totalHeight)

        // Pre-compute layout offsets (top-down coords; drawing runs flipped).
        var columnLeft = [CGFloat](repeating: 0, count: columnCount + 1)
        columnLeft[0] = borderWidth
        for i in 0..<columnCount {
            columnLeft[i + 1] = columnLeft[i] + columnWidths[i] + 2 * cellHPadding + borderWidth
        }
        var rowTop = [CGFloat](repeating: 0, count: rowCount + 1)
        rowTop[0] = borderWidth
        for i in 0..<rowCount {
            rowTop[i + 1] = rowTop[i] + rowContentHeights[i] + 2 * cellVPadding + borderWidth
        }

        let alignments = table.alignments
        let paragraphLineHeight = paragraph.lineHeight
        let headerFill = style.headerFill ?? mutedColor(alpha: 0.08)

        // Flipped image so AppKit handles the y-flip; a manual transform mirror would flip glyphs too.
        let image = RenderedTableImage(size: size, flipped: true) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let radius = max(0, min(style.cornerRadius, min(size.width, size.height) / 2))
            if radius > 0 { NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: radius, yRadius: radius).addClip() }
            if let fill = style.bodyFill {
                fill.setFill()
                NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
            }
            // Header row fill
            headerFill.setFill()
            NSBezierPath(rect: NSRect(
                x: borderWidth,
                y: borderWidth,
                width: size.width - 2 * borderWidth,
                height: rowContentHeights[0] + 2 * cellVPadding
            )).fill()

            // Outer border
            borderColor.setStroke()
            let borderRect = NSRect(x: borderWidth / 2, y: borderWidth / 2,
                width: size.width - borderWidth, height: size.height - borderWidth)
            let outer = radius > 0
                ? NSBezierPath(roundedRect: borderRect, xRadius: radius, yRadius: radius)
                : NSBezierPath(rect: borderRect)
            if borderWidth > 0 { outer.lineWidth = borderWidth; outer.stroke() }

            // Internal separators
            if borderWidth > 0, style.columnRuleColor == nil, style.rowRuleColor == nil, style.headerRuleColor == nil {
                // Keep upstream's single stroke (including translucent intersections)
                // when no separate rule colors were requested.
                let separators = NSBezierPath()
                separators.lineWidth = borderWidth
                for i in 1..<columnCount {
                    let x = columnLeft[i] - borderWidth / 2
                    separators.move(to: NSPoint(x: x, y: 0)); separators.line(to: NSPoint(x: x, y: size.height))
                }
                for i in 1..<rowCount {
                    let y = rowTop[i] - borderWidth / 2
                    separators.move(to: NSPoint(x: 0, y: y)); separators.line(to: NSPoint(x: size.width, y: y))
                }
                separators.stroke()
            } else if borderWidth > 0 {
                let columns = NSBezierPath()
                columns.lineWidth = borderWidth
                for i in 1..<columnCount {
                    let x = columnLeft[i] - borderWidth / 2
                    columns.move(to: NSPoint(x: x, y: 0))
                    columns.line(to: NSPoint(x: x, y: size.height))
                }
                (style.columnRuleColor ?? borderColor).setStroke()
                columns.stroke()
                for i in 1..<rowCount {
                    let row = NSBezierPath()
                    row.lineWidth = borderWidth
                    let y = rowTop[i] - borderWidth / 2
                    row.move(to: NSPoint(x: 0, y: y))
                    row.line(to: NSPoint(x: size.width, y: y))
                    (i == 1 ? style.headerRuleColor ?? style.rowRuleColor ?? borderColor : style.rowRuleColor ?? borderColor).setStroke()
                    row.stroke()
                }
            }

            func drawCell(_ s: NSAttributedString, col: Int, row: Int) {
                guard col < columnCount else { return }
                let cellLeft = columnLeft[col] + cellHPadding
                let cellRight = columnLeft[col + 1] - borderWidth - cellHPadding
                let cellContentWidth = cellRight - cellLeft
                // Align via NSParagraphStyle; word-wrap fills the row height
                // measured above (long words fall back to character breaks).
                let paragraph = NSMutableParagraphStyle()
                switch alignments[col] {
                case .left:   paragraph.alignment = .left
                case .center: paragraph.alignment = .center
                case .right:  paragraph.alignment = .right
                }
                paragraph.lineBreakMode = .byWordWrapping
                if let lineHeight = paragraphLineHeight { paragraph.minimumLineHeight = lineHeight; paragraph.maximumLineHeight = lineHeight }
                let aligned = NSMutableAttributedString(attributedString: s)
                aligned.addAttribute(
                    .paragraphStyle,
                    value: paragraph,
                    range: NSRange(location: 0, length: aligned.length)
                )
                let drawRect = DocumentDecorationGeometry.tableCell(
                    origin: CGPoint(x: columnLeft[col], y: rowTop[row]),
                    columnWidth: cellContentWidth + 2 * cellHPadding, contentHeight: rowContentHeights[row], style: style)
                aligned.draw(with: drawRect, options: [.usesLineFragmentOrigin], context: nil)
            }

            for (col, cell) in headerCells.enumerated() {
                drawCell(cell, col: col, row: 0)
            }
            for (rowIdx, row) in bodyCells.enumerated() {
                for (col, cell) in row.enumerated() {
                    drawCell(cell, col: col, row: rowIdx + 1)
                }
            }
            return true
        }
        image.headerCells = headerCells; image.bodyCells = bodyCells
        image.columnWidths = columnWidths; image.rowContentHeights = rowContentHeights
        return image
    }

    // MARK: - Scrollable table helpers

    /// Container width with fallback chain for "styler runs before layout" case.
    static func effectiveContainerWidth(for ctx: StylingContext) -> CGFloat {
        if let container = ctx.layoutBridge?.firstTextContainer {
            // During SwiftUI-hosted window resizing, NSTextView bounds can be
            // updated before a width-tracking NSTextContainer publishes its
            // derived size. The view is the width owner in this mode, so use
            // its live geometry instead of rerasterizing tables at a stale
            // container width. Fixed reading columns do not track the view and
            // continue to use their explicit container width below.
            if container.widthTracksTextView, let textView = container.textView {
                let inset = textView.textContainerInset
                let usable = textView.bounds.width - inset.width * 2
                if usable.isFinite, usable > 0 { return usable }
            }
            let raw = container.size.width
            if raw.isFinite, raw > 0, raw < 100_000 { return raw }
            if let textView = container.textView {
                let inset = textView.textContainerInset
                let usable = textView.bounds.width - inset.width * 2
                if usable.isFinite, usable > 0 { return usable }
                let frameUsable = textView.frame.width - inset.width * 2
                if frameUsable.isFinite, frameUsable > 0 { return frameUsable }
            }
        }
        return 500
    }

    /// Content-only hash; intentionally collides for identical tables — disambiguated by occurrence index.
    static func stableTableContentHash(for source: String) -> Int {
        var hasher = Hasher()
        hasher.combine("table-overlay-v1")
        hasher.combine(source)
        return hasher.finalize()
    }

    /// Per-instance ID = (content, nth-occurrence); stable across re-styles so scroll offsets persist.
    static func stableTableSourceID(for source: String, occurrenceIndex: Int) -> Int {
        var hasher = Hasher()
        hasher.combine("table-overlay-v2")
        hasher.combine(source)
        hasher.combine(occurrenceIndex)
        return hasher.finalize()
    }
}
