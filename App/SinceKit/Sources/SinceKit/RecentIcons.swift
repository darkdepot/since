import Foundation
import Combine

/// “Frequently used” follows recency, with separate lists on this Mac.
@MainActor final class RecentIcons: ObservableObject {
    @Published private(set) var icons: [String]
    @Published private(set) var emojis: [String]
    private let defaults: UserDefaults
    private let isEmojiRenderable: (String) -> Bool
    private static let iconsKey = "meetRecentLucideIcons"
    private static let emojisKey = "meetRecentEmojis"
    init(defaults: UserDefaults = .standard, isEmojiRenderable: @escaping (String) -> Bool = EmojiGlyphs.isRenderable) {
        self.defaults = defaults
        self.isEmojiRenderable = isEmojiRenderable
        icons = Array((defaults.stringArray(forKey: Self.iconsKey) ?? []).filter(IconCatalog.shared.containsIcon).prefix(16))
        emojis = Array((defaults.stringArray(forKey: Self.emojisKey) ?? [])
            .compactMap(IconCatalog.shared.validatedEmoji).filter(isEmojiRenderable).prefix(16))
    }
    func selectIcon(_ name: String) {
        guard IconCatalog.shared.containsIcon(name) else { return }
        icons = Array(([name] + icons.filter { $0 != name }).prefix(16))
        defaults.set(icons, forKey: Self.iconsKey)
    }
    func selectEmoji(_ value: String) {
        guard let emoji = IconCatalog.shared.validatedEmoji(value), isEmojiRenderable(emoji) else { return }
        emojis = Array(([emoji] + emojis.filter { $0 != emoji }).prefix(16))
        defaults.set(emojis, forKey: Self.emojisKey)
    }
}
