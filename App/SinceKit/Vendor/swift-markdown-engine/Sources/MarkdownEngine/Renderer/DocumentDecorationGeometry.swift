import AppKit

/// Draw and hit-test share these calculations; all coordinates are in the line box.
enum DocumentDecorationGeometry {
    static func bullet(columnX: CGFloat, line: CGRect, style: ListStyle) -> CGRect {
        CGRect(x: columnX + style.bulletLeading, y: line.midY - style.bulletDiameter / 2,
               width: style.bulletDiameter, height: style.bulletDiameter)
    }

    static func orderedOrigin(columnX: CGFloat, baseline: CGFloat, width: CGFloat,
                              glyphWidth: CGFloat, font: NSFont) -> CGPoint {
        CGPoint(x: columnX + (width - glyphWidth) / 2, y: baseline - font.ascender)
    }

    static func checkbox(contentX: CGFloat, line: CGRect, style: TaskCheckboxStyle,
                         fallbackColumnWidth: CGFloat = 0) -> CGRect {
        let column = style.columnWidth ?? fallbackColumnWidth
        return CGRect(x: contentX - column + (style.leading ?? (column - style.size) / 2),
               y: line.midY - style.size / 2, width: style.size, height: style.size)
    }

    struct Quote {
        let bars: [CGRect]
        let textIndent: CGFloat
    }
    static func blockquote(level: Int, line: CGRect, style: BlockquoteStyle) -> Quote {
        Quote(bars: (0..<max(0, level)).map {
            CGRect(x: line.minX + CGFloat($0) * style.indentPerLevel + style.barLeading,
                   y: line.minY, width: style.barWidth, height: line.height)
        }, textIndent: CGFloat(level) * style.indentPerLevel + style.textInset)
    }
    struct Checkbox {
        let rect: CGRect
        let borderWidth: CGFloat
        let markRect: CGRect
        let markPoints: [CGPoint]
        let markLineWidth: CGFloat
    }
    static func taskCheckbox(rect: CGRect, checked: Bool, style: TaskCheckboxStyle) -> Checkbox {
        let size = style.checkmarkSize ?? rect.width
        let mark = CGRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size)
        let points: [CGPoint]
        if style.checkmarkSize != nil {
            // Lucide check: M20 6 9 17l-5-5, viewBox 0 0 24 24.
            points = [CGPoint(x: 20, y: 6), CGPoint(x: 9, y: 17), CGPoint(x: 4, y: 12)].map {
                CGPoint(x: mark.minX + $0.x / 24 * size, y: mark.minY + $0.y / 24 * size)
            }
        } else {
            points = [CGPoint(x: rect.minX + rect.width * 0.25, y: rect.midY),
                CGPoint(x: rect.minX + rect.width * 0.43, y: rect.minY + rect.height * 0.68),
                CGPoint(x: rect.minX + rect.width * 0.76, y: rect.minY + rect.height * 0.32)]
        }
        return Checkbox(rect: rect, borderWidth: checked ? style.checkedBorderWidth ?? style.borderWidth : style.borderWidth,
                        markRect: mark, markPoints: points, markLineWidth: style.checkmarkLineWidth ?? style.borderWidth)
    }
    struct CodeCard {
        let rect: CGRect
        let label: CGRect?
        let code: CGRect
        let spacingAfter: CGFloat
    }
    static func codeCard(width: CGFloat, lines: Int, labelHeight: CGFloat?, style: CodeBlockCardStyle) -> CodeCard {
        let top = labelHeight.map { style.labelTop + $0 + style.labelGap } ?? style.plainTop
        let code = CGRect(x: style.horizontalPadding, y: top, width: max(0, width - style.horizontalPadding * 2),
                          height: CGFloat(max(0, lines)) * style.lineHeight)
        return CodeCard(rect: CGRect(x: 0, y: 0, width: width, height: code.maxY + style.bottom),
                        label: labelHeight.map { CGRect(x: style.horizontalPadding, y: style.labelTop,
                            width: code.width, height: $0) }, code: code, spacingAfter: style.spacingAfter)
    }
    /// Expand rounded paths past interior slices so only the card's outer ends round.
    static func codeCardOutline(slice: CGRect, first: Bool, last: Bool, radius: CGFloat) -> CGRect {
        CGRect(x: slice.minX, y: slice.minY - (first ? 0 : radius), width: slice.width,
               height: slice.height + (first ? 0 : radius) + (last ? 0 : radius))
    }
    static func tableCell(origin: CGPoint, columnWidth: CGFloat, contentHeight: CGFloat, style: TableStyle) -> CGRect {
        CGRect(x: origin.x + style.cellHorizontalPadding, y: origin.y + style.cellVerticalPadding,
               width: columnWidth - style.cellHorizontalPadding * 2, height: contentHeight)
    }
    static func thematicBreak(line: CGRect, thickness: CGFloat) -> CGRect {
        CGRect(x: line.minX, y: line.midY - thickness / 2, width: line.width, height: thickness)
    }

    /// `baselineY` centers the chip on the run's glyph box (ascender..descender),
    /// not on the line box, whose extra line height sits above the glyphs.
    static func chip(startX: CGFloat, endX: CGFloat, line: CGRect, font: NSFont,
                     style: InlineChipStyle, baselineY: CGFloat? = nil) -> CGRect {
        let height = style.height ?? (ceil(font.ascender - font.descender + font.leading) + style.verticalPadding * 2)
        let centerY = baselineY.map { $0 - (font.ascender + font.descender) / 2 } ?? line.midY
        return CGRect(x: min(startX, endX), y: (centerY - height / 2).rounded(),
                      width: abs(endX - startX), height: height)
    }
}

/// Display value and shared column width belong to one ordered run, including
/// its loose-list separators. A nested run starts again for each parent item.
struct OrderedMarkerMetrics {
    let number: String
    let columnWidth: CGFloat
}

enum DocumentListMetrics {
    /// One scope per contiguous list/blank run, excluding surrounding prose.
    /// Loose lists have one block per item; passing each as a separate scope
    /// makes scope-membership work grow quadratically during undo refresh.
    static func contiguousListRanges(blocks: [Block]) -> [NSRange] {
        var result: [NSRange] = []
        var run: NSRange?
        for block in blocks {
            switch block.kind {
            case .list:
                let start = run?.location ?? block.range.location
                run = NSRange(location: start, length: NSMaxRange(block.range) - start)
            case .blank:
                break // Include separators only when another list item follows.
            default:
                if let run { result.append(run) }
                run = nil
            }
        }
        if let run { result.append(run) }
        return result
    }

    static func ordered(blocks: [BlockNode], ns: NSString, font: NSFont,
                        style: ListStyle) -> [Int: OrderedMarkerMetrics] {
        var groups: [[(location: Int, number: String)]] = []
        var active: [Int: (group: Int, next: Int)] = [:]
        for block in blocks {
            switch block {
            case .list(_, let items):
                for item in items {
                    for depth in Array(active.keys) where depth > item.indent { active[depth] = nil }
                    guard item.ordered, item.checkbox == nil, let literal = item.number else {
                        active[item.indent] = nil
                        continue
                    }
                    let state = active[item.indent] ?? (groups.count, literal)
                    if state.0 == groups.count { groups.append([]) }
                    let punctuation = ns.substring(with: NSRange(location: NSMaxRange(item.marker) - 1, length: 1))
                    groups[state.0].append((item.marker.location, "\(state.1)\(punctuation)"))
                    active[item.indent] = (state.0, state.1 + 1)
                }
            case .blank: break
            default: active.removeAll()
            }
        }
        var result: [Int: OrderedMarkerMetrics] = [:]
        for group in groups {
            let width = group.reduce(style.orderedColumnWidth) {
                max($0, HeadingHelpers.textWidth($1.number, font: font))
            }
            for item in group { result[item.location] = .init(number: item.number, columnWidth: width) }
        }
        return result
    }

    static func itemSpacing(blocks: [BlockNode], itemSpacing: CGFloat, paragraphSpacing: CGFloat) -> [Int: CGFloat] {
        var result: [Int: CGFloat] = [:]
        var previous: Int?
        for block in blocks {
            switch block {
            case .list(_, let items):
                for item in items {
                    if let previous { result[previous] = itemSpacing }
                    result[item.marker.location] = paragraphSpacing
                    previous = item.marker.location
                }
            case .blank: break
            default: previous = nil
            }
        }
        return result
    }
}
