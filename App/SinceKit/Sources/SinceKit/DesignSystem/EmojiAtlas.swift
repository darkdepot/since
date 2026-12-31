import Foundation
import CoreGraphics
import ImageIO

/// One decoded bitmap owned by one open picker, never a process-wide font/image cache.
final class EmojiAtlas: Sendable {
    let image: CGImage
    let manifest: EmojiAtlasManifest

    enum LoadError: Error { case invalidManifest, invalidImage }

    static func bundled(in bundle: Bundle = .main) -> EmojiAtlas? {
        guard let resources = bundle.resourceURL else { return nil }
        return try? EmojiAtlas(directory: resources.appendingPathComponent(EmojiAtlasManifest.resourceDirectory))
    }

    init(directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        manifest = try JSONDecoder().decode(EmojiAtlasManifest.self, from: data)
        guard manifest.isCompatible else { throw LoadError.invalidManifest }
        guard let source = CGImageSourceCreateWithURL(directory.appendingPathComponent("atlas.png") as CFURL, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw LoadError.invalidImage }
        let size = EmojiAtlasManifest.cellPixels
        guard !manifest.entries.isEmpty, manifest.entries.values.allSatisfy({ rect in
            rect.width == size && rect.height == size && rect.x >= 0 && rect.y >= 0 &&
            rect.x <= decoded.width - size && rect.y <= decoded.height - size
        }) else { throw LoadError.invalidManifest }
        // Keep ImageIO's single eagerly decoded bitmap without another
        // atlas-sized render/copy and its temporary allocations.
        image = decoded
    }

    func contains(_ emoji: String) -> Bool { manifest.entries[emoji] != nil }

    func sourceRect(for emoji: String) -> CGRect? {
        guard let rect = manifest.entries[emoji] else { return nil }
        return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    func glyph(for emoji: String) -> CGImage? {
        guard let rect = manifest.entries[emoji],
              let crop = image.cropping(to: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)),
              let context = CGContext(data: nil, width: rect.width, height: rect.height,
                bitsPerComponent: 8, bytesPerRow: rect.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // CGImage.cropping retains its full parent. Give the renderer only a
        // small independent image, so a retained cell/layer cannot pin the atlas.
        context.draw(crop, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        return context.makeImage()
    }
}
