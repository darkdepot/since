import AppKit

extension NSView {
    /// Caches the view into a 1x bitmap, so pixel checks do not depend on the main display's backing scale.
    func oneXBitmapForCachingDisplay(in rect: NSRect) -> NSBitmapImageRep? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(rect.width), pixelsHigh: Int(rect.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = rect.size
        return bitmap
    }
}
