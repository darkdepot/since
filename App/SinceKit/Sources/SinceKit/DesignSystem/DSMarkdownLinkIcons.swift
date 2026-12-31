import AppKit
import SwiftUI
import MarkdownEngine

/// Uses the Links row's brand view and favicon store for the TextKit renderer.
/// A `meet://document/<uuid>` link shows its document's icon.
struct MeetMarkdownLinkIcons: InlineLinkIconProvider {
    var store: FaviconStore = .shared
    var documents: MeetDocumentLinks? = nil

    @MainActor func image(for url: URL, data: Data?, appearance: NSAppearance, scale: CGFloat) -> NSImage? {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // One rendered chip icon per source, theme and scale for every chip and every
        // restyle: each paragraph restyle creates new link occurrences with empty caches.
        if let id = MeetDocumentLinks.documentID(url), let entry = documents?.entry(id) {
            let size = MeetSize.iconMd
            return Self.rendered("doc|\(entry.icon ?? "")|\(entry.iconColor ?? "")", dark: dark, scale: scale) {
                let renderer = ImageRenderer(content: MeetDocumentGlyph(icon: MeetDocumentIcon(icon: entry.icon, iconColor: entry.iconColor), size: size)
                    .environment(\.colorScheme, dark ? .dark : .light))
                renderer.scale = scale
                return renderer.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: size, height: size)) }
            }
        }
        if let data, !data.isEmpty {
            return Self.rendered("png|\(url.host ?? "")|\(data.count)|\(Self.digest(data))", dark: dark, scale: scale) {
                guard let image = FaviconImages.image(data) else { return nil }
                let renderer = ImageRenderer(content: Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: 16, height: 16))
                renderer.scale = scale
                return renderer.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: 16, height: 16)) }
            }
        }
        // The placeholder URL has no host: ImageRenderer renders the same
        // fallback without starting another favicon lookup.
        let brand = BuiltInLinkIcon.match(url)
        let iconURL = brand == nil ? URL(fileURLWithPath: "/") : url
        return Self.rendered("brand|\(brand?.assetName ?? "")", dark: dark, scale: scale) {
            let renderer = ImageRenderer(content: MeetLinkIconView(url: iconURL)
                .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale
            return renderer.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: 16, height: 16)) }
        }
    }

    private static let images = NSCache<NSString, NSImage>()
    @MainActor private static func rendered(_ source: String, dark: Bool, scale: CGFloat, render: () -> NSImage?) -> NSImage? {
        let key = "\(source)|\(dark ? "dark" : "light")|\(scale)" as NSString
        if let hit = images.object(forKey: key) { return hit }
        guard let image = render() else { return nil }
        images.setObject(image, forKey: key)
        return image
    }
    /// FNV-1a over the favicon bytes: a refreshed favicon of the same host gets a new key.
    private static func digest(_ data: Data) -> UInt64 {
        data.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }

    func load(for url: URL, update: @escaping @MainActor @Sendable (Data) -> Void) async {
        if url.scheme?.lowercased() == MeetDocumentLinks.scheme {
            // No favicon lookup for in-app links; redraw when the document changes.
            guard let documents, let id = MeetDocumentLinks.documentID(url) else { return }
            for await _ in await documents.changes(of: id) where !Task.isCancelled { await update(Data()) }
            return
        }
        guard BuiltInLinkIcon.match(url) == nil else { return }
        guard let data = await store.icon(for: url), !Task.isCancelled else { return }
        await update(data)
        if let refreshed = await store.finishRefresh(for: url), !Task.isCancelled {
            await update(refreshed)
        }
    }
}
