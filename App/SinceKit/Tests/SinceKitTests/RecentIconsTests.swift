import XCTest
@testable import SinceKit

@MainActor final class RecentIconsTests: XCTestCase {
    func testLoadingFiltersMissingGlyphsBeforeTheLimitAndNormalizesEmoji() throws {
        let suite = "test-recent-icons-load-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Array(repeating: "🫫", count: 16) + ["1⃣", "😀", "invalid"], forKey: "meetRecentEmojis")
        let recent = RecentIcons(defaults: defaults, isEmojiRenderable: { $0 != "🫫" })
        XCTAssertEqual(recent.emojis, ["1️⃣", "😀"])
    }

    func testAddingRejectsMissingGlyphWithoutPersistingItAndKeepsValidRecency() throws {
        let suite = "test-recent-icons-add-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recent = RecentIcons(defaults: defaults, isEmojiRenderable: { $0 != "🫫" })
        recent.selectEmoji("😀"); recent.selectEmoji("🫫"); recent.selectEmoji("invalid"); recent.selectEmoji("1⃣")
        XCTAssertEqual(recent.emojis, ["1️⃣", "😀"])
        XCTAssertEqual(defaults.stringArray(forKey: "meetRecentEmojis"), ["1️⃣", "😀"])
        XCTAssertEqual(RecentIcons(defaults: defaults, isEmojiRenderable: { $0 != "🫫" }).emojis, recent.emojis)
    }
}
