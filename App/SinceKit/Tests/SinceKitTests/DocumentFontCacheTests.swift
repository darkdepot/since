import XCTest
import AppKit
import CoreText
import os
@testable import MarkdownEngine
@testable import MeetKit

final class DocumentFontCacheTests: XCTestCase {
    private func makeDistinctEqualFonts(size: CGFloat = 17.25) throws -> (NSFont, NSFont) {
        let first = MeetTypography.font(size: size, weight: 400) as NSFont
        let second = MeetTypography.font(size: size, weight: 400) as NSFont
        if first !== second && first == second {
            return (first, second)
        }
        let base = try XCTUnwrap(NSFont(name: "Helvetica", size: size))
        let copy1 = CTFontCreateCopyWithAttributes(base, size, nil, nil) as NSFont
        let copy2 = CTFontCreateCopyWithAttributes(base, size, nil, nil) as NSFont
        XCTAssertFalse(copy1 === copy2, "Expected two distinct NSFont instances")
        XCTAssertEqual(copy1, copy2)
        return (copy1, copy2)
    }

    func testEqualKeysWithDivergentHashesSurviveCacheGrowth() throws {
        let cache = DocumentFontCache.Storage<DocumentFontCache.Key, NSFont?>(limit: 512)
        let (first, second) = try makeDistinctEqualFonts(size: 16.5)
        let derived = documentFont(first, weight: .semibold)
        var buildCount = 0

        // Seed 6 distinct entries, then insert equal keys with divergent hashes
        // across repeated Dictionary growth boundaries (7, 16, 32, 64, 128, 256).
        for distinct in 0..<6 {
            let key = DocumentFontCache.Key(kind: distinct, weight: 600, font: first)
            let result = cache.value(for: key, hash: distinct) {
                buildCount += 1
                return derived
            }
            XCTAssertEqual(result, derived)
        }

        let repeatedKey = DocumentFontCache.Key(kind: 2, weight: 600, font: second)
        for divergentHash in 100..<260 {
            let result = cache.value(for: repeatedKey, hash: divergentHash) {
                buildCount += 1
                return derived
            }
            XCTAssertEqual(result, derived)
        }

        // Subsequent lookup with a previously stored (equal key, hash) hits the cache.
        XCTAssertEqual(cache.count, 166)
        let equalKey = DocumentFontCache.Key(kind: 2, weight: 600, font: first)
        let beforeHit = buildCount
        let hit = cache.value(for: equalKey, hash: 150) {
            buildCount += 1
            return NSFont.systemFont(ofSize: 9)
        }
        XCTAssertEqual(hit, derived)
        XCTAssertEqual(buildCount, beforeHit)

        // Repeatedly changing hashes for the same key also survives eviction boundaries.
        let smallCache = DocumentFontCache.Storage<DocumentFontCache.Key, NSFont?>(limit: 64)
        for step in 0..<150 {
            let result = smallCache.value(for: equalKey, hash: step) { derived }
            XCTAssertEqual(result, derived)
            XCTAssertLessThanOrEqual(smallCache.count, 64)
        }
    }

    func testHashCollisionsForUnequalKeysReturnIndependentCachedValues() {
        let cache = DocumentFontCache.Storage<Int, Int>(limit: 64)
        var buildCount = 0

        for id in 0..<24 {
            let value = cache.value(for: id, hash: 0) {
                buildCount += 1
                return id * 100
            }
            XCTAssertEqual(value, id * 100)
        }
        XCTAssertEqual(buildCount, 24)
        XCTAssertEqual(cache.count, 24)

        for id in 0..<24 {
            let value = cache.value(for: id, hash: 0) {
                buildCount += 1
                return -1
            }
            XCTAssertEqual(value, id * 100)
        }
        XCTAssertEqual(buildCount, 24)
    }

    func testEqualFontInNewObjectHitsCacheWithoutRebuilding() throws {
        let (first, second) = try makeDistinctEqualFonts(size: 17.5)
        XCTAssertFalse(first === second, "Cache hit must work across distinct NSFont instances")
        XCTAssertEqual(first, second)

        var fontBuilds = 0
        let expected = documentFont(first, weight: .semibold)
        let cachedFirst = DocumentFontCache.font(first, weight: NSFont.Weight.semibold.rawValue, kind: 901) {
            fontBuilds += 1
            return expected
        }
        let cachedSecond = DocumentFontCache.font(second, weight: NSFont.Weight.semibold.rawValue, kind: 901) {
            fontBuilds += 1
            return NSFont.systemFont(ofSize: 9)
        }
        XCTAssertEqual(fontBuilds, 1)
        XCTAssertEqual(cachedFirst, expected)
        XCTAssertEqual(cachedSecond, expected)
        XCTAssertEqual(cachedSecond.familyName, expected.familyName)
        XCTAssertEqual(cachedSecond.pointSize, expected.pointSize)

        // Optional nil results are also cached across equal new NSFont instances.
        var nilBuilds = 0
        let firstNil = DocumentFontCache.optionalFont(first, weight: 500, kind: 902) {
            nilBuilds += 1
            return nil
        }
        let secondNil = DocumentFontCache.optionalFont(second, weight: 500, kind: 902) {
            nilBuilds += 1
            return expected
        }
        XCTAssertNil(firstNil)
        XCTAssertNil(secondNil)
        XCTAssertEqual(nilBuilds, 1)
    }

    func testDerivedFontHelpersPreserveTraitsAndSupportReentrantLookup() throws {
        let variable = MeetTypography.font(size: 16, weight: 400) as NSFont
        let strong = documentStrongFont(variable, weight: 600)
        let variations = try XCTUnwrap(CTFontCopyVariation(strong) as? [NSNumber: NSNumber])
        XCTAssertEqual(variations[NSNumber(value: MeetTypography.weightAxis)]?.doubleValue, 600)
        XCTAssertEqual(strong.pointSize, 16)

        let italic = try XCTUnwrap(NSFont(name: "Helvetica-Oblique", size: 15))
        let boldItalic = documentStrongFont(italic, weight: 600)
        XCTAssertTrue(boldItalic.fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertTrue(boldItalic.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(boldItalic.pointSize, 15)

        let weighted = documentFont(variable, weight: .semibold)
        XCTAssertEqual(weighted.familyName, variable.familyName)
        XCTAssertEqual(weighted.pointSize, 16)
    }

    func testCacheSizeIsBoundedUnderDistinctAndCollidingInserts() {
        let distinctCache = DocumentFontCache.Storage<Int, Int>(limit: 16)
        for i in 0..<200 {
            let value = distinctCache.value(for: i, hash: i) { i * 3 }
            XCTAssertEqual(value, i * 3)
            XCTAssertLessThanOrEqual(distinctCache.count, 16)
        }

        let collidingCache = DocumentFontCache.Storage<Int, Int>(limit: 16)
        for i in 0..<100 {
            let value = collidingCache.value(for: i, hash: 0) { i * 5 }
            XCTAssertEqual(value, i * 5)
            XCTAssertLessThanOrEqual(collidingCache.count, 16)
        }
    }

    func testConcurrentLookupsAndEvictionsAreThreadSafe() {
        let storage = DocumentFontCache.Storage<Int, Int>(limit: 32)
        DispatchQueue.concurrentPerform(iterations: 16) { worker in
            for step in 0..<300 {
                let id = (worker * 13 + step) % 48
                let hash = step % 7 == 0 ? (worker * 1000 + step) : id
                let value = storage.value(for: id, hash: hash) {
                    id * 7
                }
                XCTAssertEqual(value, id * 7)
            }
        }
        XCTAssertLessThanOrEqual(storage.count, 32)

        let sizes: [CGFloat] = [13, 14, 15, 16, 18, 20]
        let weights: [NSFont.Weight] = [.regular, .medium, .semibold, .bold]
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for step in 0..<80 {
                let size = sizes[(worker + step) % sizes.count]
                let weight = weights[(worker * 3 + step) % weights.count]
                let base = MeetTypography.font(size: size, weight: 400) as NSFont
                let weighted = documentFont(base, weight: weight)
                XCTAssertEqual(weighted.pointSize, size)
                let strong = documentStrongFont(base, weight: 600)
                XCTAssertEqual(strong.pointSize, size)
            }
        }
        XCTAssertLessThanOrEqual(DocumentFontCache.count, 512)
    }

    func testConcurrentInsertReturnsExistingValueWithoutOverwriting() {
        let storage = DocumentFontCache.Storage<Int, Int>(limit: 16)
        let enteredMake = DispatchSemaphore(value: 0)
        let releaseMake = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let racedResult = OSAllocatedUnfairLock<Int?>(initialState: nil)

        DispatchQueue.global().async {
            let value = storage.value(for: 1, hash: 1) {
                enteredMake.signal()
                releaseMake.wait()
                return 200
            }
            racedResult.withLock { $0 = value }
            finished.signal()
        }

        enteredMake.wait()
        let first = storage.value(for: 1, hash: 1) { 100 }
        releaseMake.signal()
        finished.wait()

        XCTAssertEqual(first, 100)
        XCTAssertEqual(racedResult.withLock { $0 }, 100)
        XCTAssertEqual(storage.value(for: 1, hash: 1) { 300 }, 100)
        XCTAssertEqual(storage.count, 1)
    }
}
