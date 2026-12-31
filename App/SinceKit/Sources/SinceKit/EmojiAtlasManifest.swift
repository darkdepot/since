import Foundation

/// Shared by the build-time renderer and the picker. Rects use CGImage pixel coordinates.
struct EmojiAtlasManifest: Codable, Sendable {
    static let version = 1
    static let fontPoints = 20
    static let scale = 2
    static let cellPoints = 28
    static let cellPixels = cellPoints * scale
    static let resourceDirectory = "EmojiAtlas"

    struct Rect: Codable, Equatable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    let version: Int
    let fontPoints: Int
    let scale: Int
    let cellPoints: Int
    let entries: [String: Rect]

    var isCompatible: Bool {
        version == Self.version && fontPoints == Self.fontPoints && scale == Self.scale && cellPoints == Self.cellPoints
    }

    /// The generator already applied EmojiGlyphs.isRenderable. Like the pixels,
    /// availability updates with the next app build, without a second font scan.
    static func renderableIDs(directory: URL) -> Set<String>? {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("atlas.png").path),
              let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? JSONDecoder().decode(Self.self, from: data), manifest.isCompatible,
              !manifest.entries.isEmpty else { return nil }
        return Set(manifest.entries.keys)
    }
}
