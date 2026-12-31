import Foundation
import ImageIO
import UniformTypeIdentifiers

/// No full-size bitmap is decoded. Cached results use the same bounded PNG format.
enum FaviconImage {
    static func png(_ data: Data) -> Data? {
        guard data.count <= 512 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.ico.identifier, UTType.jpeg.identifier, UTType.gif.identifier].contains(type)
        else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        var frames: [(index: Int, side: Int)] = []
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 1024, height <= 1024 else { return nil }
            let side = max(width, height)
            if type != UTType.ico.identifier || side <= 256 { frames.append((index, side)) }
        }
        guard let selected = (type == UTType.ico.identifier ? frames.max(by: { $0.side < $1.side }) : frames.first),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, selected.index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 64,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
