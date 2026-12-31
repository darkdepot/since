import SwiftUI
import AppKit

/// A link's 16pt slot. This intentionally does not use MeetIconView, which makes
/// every resource a template and would discard the original PNG brand colors.
struct MeetLinkIconView: View {
    let url: URL
    var store: FaviconStore? = nil
    @Environment(\.meetFaviconStore) private var environmentStore
    @Environment(\.colorScheme) private var scheme
    /// Decoded once per favicon, not on every body (it redraws on hover and theme changes).
    @State private var image: NSImage?
    private var faviconStore: FaviconStore { store ?? environmentStore }

    var body: some View {
        Group {
            if let brand = BuiltInLinkIcon.match(url) {
                let backed = brand.hasBacking(dark: scheme == .dark)
                Group {
                    if let hex = brand.hex {
                        Image(brand.assetName, bundle: .module).renderingMode(.template)
                            .resizable().scaledToFit().foregroundStyle(Color(nsColor: MeetColor.nsColor(hex: hex)))
                    } else {
                        Image(brand.assetName, bundle: .module).renderingMode(.original).resizable().scaledToFit()
                    }
                }
                .frame(width: backed ? 12 : 16, height: backed ? 12 : 16)
                .frame(width: 16, height: 16)
                .background {
                    if backed { RoundedRectangle(cornerRadius: 4).fill(MeetColor.textBody.color) }
                }
            } else if let image {
                Image(nsImage: image).renderingMode(.original).resizable().scaledToFit()
            } else {
                Image(systemName: "link").resizable().scaledToFit().foregroundStyle(MeetColor.textSecondary.color)
            }
        }
        .frame(width: 16, height: 16).accessibilityHidden(true)
        .task(id: url) {
            image = nil
            guard BuiltInLinkIcon.match(url) == nil else { return }
            guard let result = await faviconStore.icon(for: url), !Task.isCancelled else { return }
            image = FaviconImages.image(result)
            let refreshed = await faviconStore.finishRefresh(for: url)
            guard !Task.isCancelled else { return }
            if let refreshed { image = FaviconImages.image(refreshed) }
        }
    }
}

/// Decoded favicons shared by every link chip and row showing the same PNG.
@MainActor enum FaviconImages {
    private static let images = NSCache<NSData, NSImage>()
    static func image(_ data: Data) -> NSImage? {
        let key = data as NSData
        if let hit = images.object(forKey: key) { return hit }
        guard let image = NSImage(data: data) else { return nil }
        images.setObject(image, forKey: key)
        return image
    }
}
