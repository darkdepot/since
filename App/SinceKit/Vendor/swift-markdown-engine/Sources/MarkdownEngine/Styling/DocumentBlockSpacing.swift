import AppKit

/// The existing block parse supplies adjacency. Gaps are applied after table
/// raster anchors, so their paragraph styles cannot put ordinary spacing back.
enum DocumentBlockSpacing {
    static func restyleRanges(_ candidates: [NSRange], blocks: [Block], previouslyDecorated: [NSRange] = []) -> [NSRange] {
        let visible = blocks.filter { $0.kind != .blank }
        var result = candidates
        for (index, block) in visible.enumerated() {
            let wasRule = previouslyDecorated.contains { NSIntersectionRange($0, block.range).length > 0 }
            guard block.kind == .thematicBreak || wasRule else { continue }
            let start = max(0, index - 1), end = min(visible.count - 1, index + 1)
            let neighborhood = NSRange(location: visible[start].range.location,
                length: NSMaxRange(visible[end].range) - visible[start].range.location)
            if candidates.contains(where: { NSIntersectionRange($0, neighborhood).length > 0 }) { result.append(neighborhood) }
        }
        return result
    }

    static func apply(blocks: [Block], text: NSString, ranges: inout [StyledRange],
                      baseFont: NSFont, configuration: MarkdownEditorConfiguration, caretLocation: Int,
                      scopedRanges: [NSRange]? = nil, tablesOnly: Bool = false) {
        let visible = blocks.filter { $0.kind != .blank }
        let base = TextStylingService.makeBaseFontAndStyle(fontName: baseFont.fontName,
            fontSize: baseFont.pointSize, configuration: configuration).style
        func amend(_ paragraphRange: NSRange, before: CGFloat? = nil, after: CGFloat? = nil) {
            if let scopedRanges, !scopedRanges.contains(where: { NSIntersectionRange($0, paragraphRange).length > 0 }) { return }
            let inheritedStyle = ranges.last { NSLocationInRange(paragraphRange.location, $0.range) && $0.attributes[.paragraphStyle] != nil }
                .flatMap { $0.attributes[.paragraphStyle] as? NSParagraphStyle }
            // A table-only pass has no heading/list/code styles to inherit.
            // Leave those paragraphs entirely to the ordinary AST restyle.
            guard !tablesOnly || inheritedStyle != nil else { return }
            let p = (inheritedStyle ?? base).mutableCopy() as! NSMutableParagraphStyle
            if let before { p.paragraphSpacingBefore = before }
            if let after { p.paragraphSpacing = after }
            ranges.append((paragraphRange, [.paragraphStyle: p]))
        }
        // A presented extension's rule owns its entire leading gap. As with a
        // thematic break, remove the previous paragraph's ordinary after-gap.
        for (index, block) in visible.enumerated() where index > 0 {
            guard case .ext(let id) = block.kind,
                  let ext = configuration.extensionsByID[id], let fence = ext.block?.fence else { continue }
            let opening = text.lineRange(for: NSRange(location: block.range.location, length: 0))
            let info = String(text.substring(with: opening).dropFirst(fence.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard ext.blockPresentation(info: info)?.rule != nil else { continue }
            let previous = visible[index - 1]
            if !tablesOnly || previous.kind == .table {
                let anchor = ranges.last { NSIntersectionRange($0.range, previous.range).length > 0 && $0.attributes[.latexIsBlock] as? Bool == true }?.range.location
                amend(text.paragraphRange(for: NSRange(location: anchor ?? NSMaxRange(previous.range) - 1, length: 1)), after: 0)
            }
        }
        for (index, block) in visible.enumerated() where block.kind == .thematicBreak {
            // Only inactive, styled rules own a special gap; active source keeps
            // its original paragraph metrics and neighboring block spacing.
            var line = block.range
            while line.length > 0 {
                let last = text.character(at: NSMaxRange(line) - 1)
                guard last == 0x0A || last == 0x0D else { break }
                line.length -= 1
            }
            guard !NSLocationInRange(caretLocation, line), caretLocation != NSMaxRange(line),
                  let marker = text.substring(with: line).trimmingCharacters(in: .whitespaces).utf16.first,
                  configuration.thematicBreak.mark(forMarker: marker) == nil else { continue }
            if index > 0, !tablesOnly || visible[index - 1].kind == .table {
                let previous = visible[index - 1].range
                let anchor = ranges.last { NSIntersectionRange($0.range, previous).length > 0 && $0.attributes[.latexIsBlock] as? Bool == true }?.range.location
                let location = anchor ?? NSMaxRange(previous) - 1
                amend(text.paragraphRange(for: NSRange(location: location, length: 1)), after: 0)
            }
            if index + 1 < visible.count, !tablesOnly || visible[index + 1].kind == .table {
                amend(text.paragraphRange(for: NSRange(location: visible[index + 1].range.location, length: 0)), before: 0)
            }
        }
    }
}
