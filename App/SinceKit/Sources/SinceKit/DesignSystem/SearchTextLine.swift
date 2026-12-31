import SwiftUI
import CoreText

/// One CoreText line keeps highlight geometry and truncation in the same layout.
/// A row of independent Text views cannot truncate across SQLite highlight runs.
struct SearchTextLine {
    private static let match = NSAttributedString.Key("MeetSearchMatch")
    private static let leadFraction: CGFloat = 0.25
    let value: SearchText
    var title = false
    var dark = false
    private func color(_ role: MeetColor) -> CGColor {
        MeetColor.nsColor(hex: role.hex(dark: dark) ?? "#00000000").cgColor
    }
    private func attributes(matched: Bool) -> [NSAttributedString.Key: Any] {
        let type: MeetType = title ? .bodyStrong : matched ? .footnoteStrong : .footnote
        return [.font: MeetTypography.font(size: type.size, weight: type.weight), .kern: type.tracking,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(title || matched ? .textPrimary : .textSecondary),
                Self.match: matched]
    }
    func line(width: CGFloat) -> CTLine {
        let text = NSMutableAttributedString(string: "")
        var firstMatch: NSRange?, inFirst = false
        for run in value.runs {
            let clean = run.text.components(separatedBy: .newlines).joined(separator: " ")
            guard !clean.isEmpty else { continue }
            let start = text.length
            text.append(NSAttributedString(string: clean, attributes: attributes(matched: run.matched)))
            if run.matched {
                if let existing = firstMatch, inFirst { firstMatch = NSRange(location: existing.location, length: existing.length + text.length - start) }
                else if firstMatch == nil { firstMatch = NSRange(location: start, length: text.length - start); inFirst = true }
            } else { inFirst = false }
        }
        let full = CTLineCreateWithAttributedString(text)
        let fullWidth = CTLineGetTypographicBounds(full, nil, nil, nil)
        guard fullWidth > width else { return full }
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes(matched: false)))
        let truncated = CTLineCreateTruncatedLine(full, max(0, width), .end, ellipsis) ?? ellipsis
        guard width > 0, let firstMatch, firstMatch.location > 0, !Self.covers(firstMatch, in: truncated) else { return truncated }
        return shiftedLine(text: text, full: full, fullWidth: fullWidth, firstMatch: firstMatch, width: width, ellipsis: ellipsis)
    }

    private func shiftedLine(text: NSAttributedString, full: CTLine, fullWidth: CGFloat, firstMatch: NSRange, width: CGFloat, ellipsis: CTLine) -> CTLine {
        let ellipsisWidth = CTLineGetTypographicBounds(ellipsis, nil, nil, nil)
        let matchStartX = CTLineGetOffsetForStringIndex(full, firstMatch.location, nil)
        let desiredPrefix = max(width * Self.leadFraction, width - ellipsisWidth - max(0, fullWidth - matchStartX))
        let targetX = matchStartX - desiredPrefix
        let candidates = Self.wordStarts(in: text.string, beforeUTF16: firstMatch.location)
        func build(from start: Int) -> (line: CTLine, fits: Bool) {
            let sliced = NSMutableAttributedString(string: "…", attributes: attributes(matched: false))
            sliced.append(text.attributedSubstring(from: NSRange(location: start, length: text.length - start)))
            let candidate = CTLineCreateWithAttributedString(sliced)
            let line = CTLineGetTypographicBounds(candidate, nil, nil, nil) <= width ? candidate
                : (CTLineCreateTruncatedLine(candidate, max(0, width), .end, ellipsis) ?? ellipsis)
            return (line, Self.covers(NSRange(location: firstMatch.location - start + 1, length: firstMatch.length), in: line))
        }
        if !candidates.isEmpty {
            let ideal = candidates.firstIndex { CTLineGetOffsetForStringIndex(full, $0, nil) >= targetX } ?? (candidates.count - 1)
            let first = build(from: candidates[ideal])
            if first.fits { return first.line }
            var lo = ideal + 1, hi = candidates.count, best: CTLine?
            while lo < hi {
                let mid = (lo + hi) / 2, attempt = build(from: candidates[mid])
                if attempt.fits { best = attempt.line; hi = mid } else { lo = mid + 1 }
            }
            if let best { return best }
        }
        return build(from: firstMatch.location).line
    }

    private static func wordStarts(in string: String, beforeUTF16 limit: Int) -> [Int] {
        var starts: [Int] = [], offset = 0, tokenStart: Int?, hasWord = false
        for ch in string where offset < limit {
            if ch.isWhitespace {
                if let start = tokenStart, start > 0, hasWord { starts.append(start) }
                tokenStart = nil; hasWord = false
            } else {
                if tokenStart == nil { tokenStart = offset }
                if ch.isLetter || ch.isNumber { hasWord = true }
            }
            offset += ch.utf16.count
        }
        if let start = tokenStart, start > 0, hasWord { starts.append(start) }
        return starts
    }

    private static func covers(_ range: NSRange, in line: CTLine) -> Bool {
        let loTarget = range.location, hiTarget = NSMaxRange(range)
        guard hiTarget > loTarget else { return true }
        let intervals = (CTLineGetGlyphRuns(line) as! [CTRun]).compactMap { run -> (Int, Int)? in
            guard (CTRunGetAttributes(run) as NSDictionary)[Self.match] as? Bool == true else { return nil }
            let cf = CTRunGetStringRange(run)
            let lo = max(cf.location, loTarget), hi = min(cf.location + cf.length, hiTarget)
            return hi > lo ? (lo, hi) : nil
        }.sorted { $0.0 < $1.0 }
        var covered = loTarget
        for (lo, hi) in intervals {
            guard lo <= covered else { return false }
            covered = max(covered, hi)
            if covered >= hiTarget { return true }
        }
        return false
    }
    func draw(in context: CGContext, size: CGSize) {
        guard size.width > 0 else { return }
        let line = line(width: size.width)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let baseline = (size.height - ascent - descent) / 2 + descent
        let textMatrix = context.textMatrix, textPosition = context.textPosition
        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: size))
        context.translateBy(x: 0, y: size.height); context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let highlights = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard attributes[Self.match] as? Bool == true else { continue }
            var position = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
            let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
            let rect = CGRect(x: position.x - 2, y: 0, width: width + 4, height: size.height)
            highlights.addPath(CGPath(roundedRect: rect, cornerWidth: MeetSearchMetrics.highlightRadius,
                                   cornerHeight: MeetSearchMetrics.highlightRadius, transform: nil))
        }
        // Font fallback can split one match into overlapping glyph runs. Fill
        // their combined path once so the 40% accent never composites twice.
        context.setFillColor(color(.searchHighlight)); context.addPath(highlights); context.fillPath()
        context.textPosition = CGPoint(x: 0, y: baseline)
        CTLineDraw(line, context)
        context.restoreGState()
        context.textMatrix = textMatrix; context.textPosition = textPosition
    }
}
