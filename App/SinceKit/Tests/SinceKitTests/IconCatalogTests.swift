import XCTest
import AppKit
@testable import MeetKit

final class IconCatalogTests: XCTestCase {
    func testExactFireNamesLeadPrefixMatchesInBothLanguages() {
        XCTAssertEqual(IconCatalog.shared.searchEmojis("fire").first?.emoji, "🔥")
        XCTAssertEqual(IconCatalog.shared.searchEmojis("огонь").first?.emoji, "🔥")
    }
    func testSearchTiersPreferExactNamesThenKeywordsThenNameWordsAndPreserveCatalogOrder() {
        let catalog = IconCatalog.shared
        XCTAssertEqual(catalog.searchIcons("calendar").first?.name, "calendar")
        // "check" appears as a whole name, a keyword, a name word and a prefix.
        XCTAssertEqual(catalog.searchIcons("check").map(\.name), [
            "check", "receipt", "receipt-text", "calendar-check", "check-check", "circle-check", "shield-check", "scan", "scan-line"
        ])
        XCTAssertEqual(catalog.searchIcons("file").map(\.name).prefix(3), ["file", "paperclip", "bookmark"])
        XCTAssertEqual(catalog.searchIcons(" "), catalog.icons)
        XCTAssertEqual(catalog.searchEmojis(" "), catalog.emojis)
    }
    func testEmptyIconSearchHintUsesAnEnglishCatalogNameOnlyWhenRelatedToQuery() {
        XCTAssertEqual(IconCatalog.shared.iconSearchHint("квитанция"), "Icon names are in English. Try “receipt”.")
        XCTAssertEqual(IconCatalog.shared.iconSearchHint("камера"), "Icon names are in English. Try “camera”.")
        XCTAssertEqual(IconCatalog.shared.iconSearchHint("zzqx"), "Icon names are in English.")
    }
    @MainActor func testPickerAssetsAndLicenseNoticesAreBundled() throws {
        for icon in IconCatalog.shared.icons {
            let image = try XCTUnwrap(MeetIcon.bundle.image(forResource: NSImage.Name(icon.assetName)), icon.name)
            XCTAssertTrue(image.isTemplate, icon.name)
        }
        let unicode = try String(contentsOf: XCTUnwrap(MeetIcon.bundle.url(forResource: "Unicode-LICENSE", withExtension: "txt")))
        XCTAssertTrue(unicode.contains("UNICODE LICENSE V3"))
        XCTAssertTrue(unicode.contains("SPDX-License-Identifier: Unicode-3.0"))
        let lucide = try String(contentsOf: XCTUnwrap(MeetIcon.bundle.url(forResource: "Lucide-LICENSE", withExtension: "txt")))
        XCTAssertTrue(lucide.contains("ISC License"))
    }
    func testPinnedRGIListAcceptsEverySequenceAndPreservesFullForm() {
        let catalog = IconCatalog.shared
        XCTAssertEqual(catalog.validEmojis.count, 3963)
        XCTAssertEqual(Set(catalog.validEmojis).count, 3963)
        for emoji in catalog.validEmojis {
            XCTAssertEqual(catalog.validatedEmoji(emoji), emoji, emoji)
            let withoutSelector = String(String.UnicodeScalarView(emoji.unicodeScalars.filter { $0.value != 0xFE0F }))
            XCTAssertEqual(catalog.validatedEmoji(withoutSelector), emoji, emoji)
        }
        for value in ["", "1", "#", "ab", "😀😀", "a\u{FE0F}", "🏻", "🇺", "👩‍x"] {
            XCTAssertNil(catalog.validatedEmoji(value), value)
        }
        XCTAssertEqual(catalog.validatedEmoji("1⃣"), "1️⃣")
        XCTAssertEqual(catalog.validatedEmoji("🫫"), "🫫")
        XCTAssertEqual(catalog.validatedEmoji("🫱🏻‍🫲🏼"), "🫱🏻‍🫲🏼")
    }
    func testCLDRPrefixSearchMatchesPinnedEnglishAndRussianCounts() {
        let catalog = IconCatalog.shared
        XCTAssertEqual(catalog.emojis.count, 1923)
        for (query, count) in [("meeting", 1), ("money", 17), ("call", 3), ("деньги", 19), ("звонок", 2), ("квитанция", 1), ("чек", 1), ("встреча", 1)] {
            XCTAssertEqual(catalog.searchEmojis(query).count, count, query)
            XCTAssertEqual(catalog.searchEmojis(query.uppercased()).count, count, query)
        }
        XCTAssertEqual(catalog.searchEmojis("ёлка"), catalog.searchEmojis("елка"))
        XCTAssertEqual(catalog.searchEmojis("meeting"), catalog.searchEmojis("meet"))
        XCTAssertTrue(catalog.searchEmojis("eeting").isEmpty)
        XCTAssertTrue(catalog.searchEmojis("!!!").isEmpty)
    }
    func testCuratedIconsSearchNamesAndTagsAndSuggestAtMostEightRealNames() {
        let catalog = IconCatalog.shared
        XCTAssertEqual(catalog.icons.count, 256)
        XCTAssertEqual(Set(catalog.icons.map(\.category)), ["Meetings", "Work & finance", "Objects", "Nature & travel", "Activity"])
        XCTAssertEqual(Set(catalog.icons.map(\.name)).count, catalog.icons.count)
        for name in ["calendar", "audio-lines", "settings", "file-text", "image", "trash-2", "corner-down-left"] {
            XCTAssertTrue(catalog.containsIcon(name))
            XCTAssertTrue(catalog.searchIcons(name).contains { $0.name == name })
        }
        XCTAssertTrue(catalog.searchIcons("currency").contains { $0.name == "banknote" })
        XCTAssertEqual(catalog.nearestIconNames("calendr").first, "calendar")
        let names = catalog.nearestIconNames("currency")
        XCTAssertEqual(names.count, 8)
        XCTAssertTrue(names.allSatisfy(catalog.containsIcon))
        XCTAssertTrue(names.contains("banknote"))
        XCTAssertLessThanOrEqual(catalog.nearestIconNames("money", limit: 100).count, 8)
    }
}
