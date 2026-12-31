import XCTest
@testable import SinceKit

final class EmojiGlyphsTests: XCTestCase {
    func testNotdefIsRejectedEvenWhenTheRunUsesAppleColorEmoji() {
        XCTAssertFalse(EmojiGlyphs.isRenderable("🫫", source: { _ in [.init(fontName: "AppleColorEmoji", glyphs: [4, 0])] }))
    }

    func testEveryRunMustUseTheEmojiFontAndHaveNonzeroGlyphs() {
        for fallback in [EmojiGlyphs.Run(fontName: "Helvetica", glyphs: [4]), .init(fontName: "AppleColorEmoji", glyphs: [0])] {
            XCTAssertFalse(EmojiGlyphs.isRenderable("👩‍💻", source: { _ in [
                .init(fontName: "AppleColorEmoji", glyphs: [4]), fallback
            ] }))
        }
        XCTAssertFalse(EmojiGlyphs.isRenderable("😀", source: { _ in [] }))
    }

    func testFlagsKeycapsSkinTonesAndZWJMayHaveMultipleNonzeroGlyphsAndRuns() {
        for cluster in ["🇺🇸", "1️⃣", "👍🏽", "👩‍💻", "👩‍❤️‍💋‍👨", "👩‍❤️‍💋‍👩", "👨‍❤️‍💋‍👨", "👩‍❤️‍👨", "👩‍❤️‍👩", "👨‍❤️‍👨"] {
            XCTAssertTrue(EmojiGlyphs.isRenderable(cluster, source: { supplied in
                XCTAssertEqual(supplied, cluster)
                return [.init(fontName: "AppleColorEmoji", glyphs: [1, 2]), .init(fontName: "AppleColorEmoji", glyphs: [3])]
            }), cluster)
        }
    }

    func testProductionCoreTextSourceAcceptsSupportedClustersAndCacheDoesNotUseTestSources() {
        for cluster in ["😀", "🇺🇸", "1️⃣", "👍🏽", "👩‍💻", "👩‍❤️‍💋‍👨"] {
            XCTAssertTrue(EmojiGlyphs.isRenderable(cluster), cluster)
            XCTAssertFalse(EmojiGlyphs.isRenderable(cluster, source: { _ in [.init(fontName: "AppleColorEmoji", glyphs: [0])] }))
            XCTAssertTrue(EmojiGlyphs.isRenderable(cluster), cluster)
        }
    }

    func testCardUpdateRejectsUnrenderableEmojiButPreservesValidationAndStoredAppearance() throws {
        XCTAssertEqual(IconCatalog.shared.validatedEmoji("🫫"), "🫫")
        XCTAssertEqual(NoteIconAppearance(title: "Note", icon: "emoji:🫫", tileColor: .gray).glyph, .emoji("🫫"))
        XCTAssertThrowsError(try MeetingCardUpdate(["meeting": "note", "icon": "🫫"], isEmojiRenderable: { _ in false })) {
            XCTAssertTrue($0.localizedDescription.contains("can't be drawn on this Mac"))
        }
        let accepted = try MeetingCardUpdate(["meeting": "note", "icon": "1⃣"], isEmojiRenderable: {
            XCTAssertEqual($0, "1️⃣"); return true
        })
        guard case .emoji("1️⃣") = accepted.icon else { return XCTFail("Renderable keycap must remain accepted") }
        let cleared = try MeetingCardUpdate(["meeting": "note", "icon": ""], isEmojiRenderable: { _ in
            XCTFail("Clear must not run glyph validation"); return false
        })
        guard case .clear = cleared.icon else { return XCTFail("Empty icon must still reset") }
    }
}
