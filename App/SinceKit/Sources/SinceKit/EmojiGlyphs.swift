import Foundation
import CoreText

/// Renderability belongs to the current Mac, independently of the pinned RGI list.
enum EmojiGlyphs {
    struct Run {
        let fontName: String
        let glyphs: [CGGlyph]
    }
    typealias Source = (String) -> [Run]

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: Bool] = [:]
    }
    private static let cache = Cache()

    static func isRenderable(_ cluster: String) -> Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let value = cache.values[cluster] { return value }
        let value = isRenderable(cluster, source: coreTextRuns)
        cache.values[cluster] = value
        return value
    }

    /// Injected sources bypass the process cache, so tests cannot change live results.
    static func isRenderable(_ cluster: String, source: Source) -> Bool {
        guard cluster.count == 1 else { return false }
        let runs = source(cluster)
        return !runs.isEmpty && runs.allSatisfy {
            $0.fontName == "AppleColorEmoji" && !$0.glyphs.isEmpty && !$0.glyphs.contains(0)
        }
    }

    private static func coreTextRuns(_ cluster: String) -> [Run] {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
        let text = NSAttributedString(string: cluster, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(text)
        return (CTLineGetGlyphRuns(line) as! [CTRun]).map { run in
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = attributes[kCTFontAttributeName] as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            return Run(fontName: CTFontCopyPostScriptName(runFont) as String, glyphs: glyphs)
        }
    }
}
