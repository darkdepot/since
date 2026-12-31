import Foundation
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Invoked by the Since build phase, outside the running application's process.
@main struct GenerateEmojiAtlas {
    private struct Row: Decodable {
        let emoji: String
        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            emoji = try row.decode(String.self)
        }
    }
    private enum RenderError: Error { case emptyCatalog, bitmap, png }

    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            throw NSError(domain: "GenerateEmojiAtlas", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Usage: GenerateEmojiAtlas <emoji.json> <output-directory>"])
        }
        let input = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: input))
        let emojis = rows.map(\.emoji).filter(EmojiGlyphs.isRenderable)
        guard !emojis.isEmpty else { throw RenderError.emptyCatalog }
        let columns = 32, pixels = EmojiAtlasManifest.cellPixels
        let rowCount = (emojis.count + columns - 1) / columns
        let width = columns * pixels, height = rowCount * pixels
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw RenderError.bitmap }
        let scale = CGFloat(EmojiAtlasManifest.scale), cell = CGFloat(EmojiAtlasManifest.cellPoints)
        context.scaleBy(x: scale, y: scale)
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, CGFloat(EmojiAtlasManifest.fontPoints), nil)
        var entries: [String: EmojiAtlasManifest.Rect] = [:]
        for (index, emoji) in emojis.enumerated() {
            autoreleasepool {
                let column = index % columns, row = index / columns
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: emoji,
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                context.saveGState()
                context.clip(to: CGRect(x: CGFloat(column) * cell, y: CGFloat(rowCount - row - 1) * cell,
                    width: cell, height: cell))
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: CGFloat(column) * cell + (cell - advance) / 2,
                    y: CGFloat(rowCount - row - 1) * cell + (cell - ascent - descent) / 2 + descent)
                CTLineDraw(line, context)
                context.restoreGState()
                entries[emoji] = .init(x: column * pixels, y: row * pixels, width: pixels, height: pixels)
            }
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output.appendingPathComponent("atlas.png") as CFURL,
                UTType.png.identifier as CFString, 1, nil) else { throw RenderError.png }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RenderError.png }
        let manifest = EmojiAtlasManifest(version: EmojiAtlasManifest.version, fontPoints: EmojiAtlasManifest.fontPoints,
            scale: EmojiAtlasManifest.scale, cellPoints: EmojiAtlasManifest.cellPoints, entries: entries)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: output.appendingPathComponent("manifest.json"), options: .atomic)
        print("Emoji atlas: \(entries.count)/\(rows.count) renderable, \(width)x\(height), 20pt/2x/28pt")
    }
}
