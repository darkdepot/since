import AppKit

/// A small alpha mask and its last tinted layer image per cached icon; no NSImage is kept.
@MainActor final class PreparedLucideGlyph {
    let image: CGImage
    private var layerColor: CGColor?
    private var layerImage: CGImage?
    init?(_ assetName: String) {
        let side = MeetSize.iconMd, scale: CGFloat = 2
        let pixels = Int(side * scale)
        guard let asset = MeetIcon.bundle.image(forResource: NSImage.Name(assetName)),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                bytesPerRow: pixels * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        asset.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        self.image = image
    }
    func draw(in context: CGContext, color: NSColor) {
        let side = MeetSize.iconMd, inset = (MeetIconPickerMetrics.cell - side) / 2
        let rect = CGRect(x: inset, y: inset, width: side, height: side)
        context.saveGState()
        context.clip(to: rect, mask: image)
        context.setFillColor(color.cgColor); context.fill(rect)
        context.restoreGState()
    }
    func imageForLayer(color: NSColor) -> CGImage? {
        let color = color.usingColorSpace(.sRGB) ?? color
        if layerColor == color.cgColor, let layerImage { return layerImage }
        let side = EmojiAtlasManifest.cellPixels, scale = CGFloat(EmojiAtlasManifest.scale)
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale); draw(in: context, color: color)
        layerImage = context.makeImage(); layerColor = color.cgColor
        return layerImage
    }
}

@MainActor final class LucideGlyphCache {
    private var values: [String: PreparedLucideGlyph] = [:]
    private var order: [String] = []
    private(set) var preparationCount = 0
    var count: Int { values.count }
    func glyph(for icon: LucideIcon) -> PreparedLucideGlyph? {
        if let value = values[icon.name] { return value }
        guard let value = autoreleasepool(invoking: { PreparedLucideGlyph(icon.assetName) }) else { return nil }
        if order.count == 256 { values.removeValue(forKey: order.removeFirst()) }
        preparationCount += 1; values[icon.name] = value; order.append(icon.name)
        return value
    }
    func removeAll() { values.removeAll(keepingCapacity: false); order.removeAll(keepingCapacity: false) }
}
