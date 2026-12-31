import AppKit

/// Source-preserving display metadata. Each styled occurrence owns its loading
/// task, so a failed lookup retries on the next document appearance, not on paint.
final class InlineLinkContent {
    let url: URL
    let label: NSAttributedString?
    private var task: Task<Void, Never>?
    private var data: Data?
    private struct ImageKey: Hashable {
        let appearance: NSAppearance.Name
        let scale: CGFloat
    }
    private enum CachedImage {
        case image(NSImage)
        case unavailable
    }
    private var images: [ImageKey: CachedImage] = [:]

    init(url: URL, label: NSAttributedString? = nil) {
        self.url = url; self.label = label
    }

    @MainActor func icon(provider: (any InlineLinkIconProvider)?, textView: NSTextView) -> NSImage? {
        guard let provider else { return nil }
        if task == nil {
            task = Task { [weak self, weak textView] in
                guard let url = self?.url else { return }
                await provider.load(for: url) { [weak self, weak textView] data in
                    self?.data = data; self?.images.removeAll()
                    textView?.needsDisplay = true
                }
            }
        }
        let appearance = textView.effectiveAppearance
        let scale = max(1, textView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
        let key = ImageKey(appearance: appearance.name, scale: scale)
        if let cached = images[key] {
            switch cached {
            case .image(let image): return image
            case .unavailable: return nil
            }
        }
        let image = provider.image(for: url, data: data, appearance: appearance, scale: scale)
        images[key] = image.map(CachedImage.image) ?? .unavailable
        return image
    }

    deinit { task?.cancel() }
}
