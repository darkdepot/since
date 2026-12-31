import XCTest
import SwiftUI
import AppKit
import CoreText
import CryptoKit
@testable import SinceKit

@MainActor final class WonderFoundationTests: XCTestCase {
    func testEveryRoleAndAppearanceMatchesApprovedTokensIncludingMissingPairs() throws {
        XCTAssertEqual(DSColor.allCases.count, 58)
        XCTAssertEqual(Set(DSColor.allCases.map(\.rawValue)), Set(WonderReference.colors.keys))
        for role in DSColor.allCases {
            let source = try XCTUnwrap(WonderReference.colors[role.rawValue])
            XCTAssertEqual(role.pair.light, source["light"], role.rawValue)
            XCTAssertEqual(role.pair.dark, source["dark"], role.rawValue)
            for dark in [false, true] {
                let key = dark ? "dark" : "light"
                let exception: String?
                switch (role, dark) {
                case (.calendarBlue, true): exception = "#4ea7fc"
                case (.toggleKnob, true): exception = "#ffffff"
                case (.avatarUnknownBg, true): exception = "#232325"
                default: exception = nil
                }
                let expected = exception ?? source[key]
                XCTAssertEqual(role.hex(dark: dark), expected, "\(role.rawValue) \(key)")
                guard let expected else { continue }
                let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
                appearance.performAsCurrentDrawingAppearance {
                    guard let actual = NSColor(role.color).usingColorSpace(.sRGB) else { return XCTFail(role.rawValue) }
                    let digits = String(expected.dropFirst()), value = UInt64(digits, radix: 16)!
                    let rgba = digits.count == 8 ? value : (value << 8) | 255
                    XCTAssertEqual(actual.redComponent, CGFloat((rgba >> 24) & 255) / 255, accuracy: 0.001, role.rawValue)
                    XCTAssertEqual(actual.greenComponent, CGFloat((rgba >> 16) & 255) / 255, accuracy: 0.001, role.rawValue)
                    XCTAssertEqual(actual.blueComponent, CGFloat((rgba >> 8) & 255) / 255, accuracy: 0.001, role.rawValue)
                    XCTAssertEqual(actual.alphaComponent, CGFloat(rgba & 255) / 255, accuracy: 0.001, role.rawValue)
                }
            }
        }
    }
    // The palette keeps only roles a screen, since-mcp or the gallery reads.
    func testEveryColorRoleIsReadOutsideItsDeclaration() throws {
        let appRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var source = ""
        for root in ["SinceKit/Sources", "SinceApp", "since-mcp"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: appRoot.appendingPathComponent(root), includingPropertiesForKeys: nil))
            var readCount = 0
            for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "DSColor.swift" {
                source += try String(contentsOf: file, encoding: .utf8) + "\n"
                readCount += 1
            }
            XCTAssertGreaterThan(readCount, 0, "Expected Swift sources under \(root)")
        }
        let range = NSRange(source.startIndex..., in: source)
        let unused = try DSColor.allCases.filter { role in
            try NSRegularExpression(pattern: "\\b\(role)\\b").firstMatch(in: source, range: range) == nil
        }
        XCTAssertEqual(unused, [])
    }
    func testFourCalendarColorsAreOpaqueAndPairwiseDistinctInBothAppearances() throws {
        XCTAssertEqual(CalendarTone.allCases.count, 4)
        for dark in [false, true] {
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            var rgba = Set<[Int]>()
            appearance.performAsCurrentDrawingAppearance {
                for tone in CalendarTone.allCases {
                    guard let color = NSColor(tone.token.color).usingColorSpace(.sRGB) else { return XCTFail(tone.rawValue) }
                    XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.001, "Calendar bars must be opaque: \(tone.rawValue)")
                    rgba.insert([color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent].map { Int(($0 * 255).rounded()) })
                }
            }
            XCTAssertEqual(rgba.count, 4, "Four calendar colors must remain distinguishable in \(dark ? "dark" : "light") appearance")
        }
    }
    func testInterScaleUsesExactVariableWeightsAndTabularTimecodes() throws {
        let expected: [(DSType, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (.title1, 28, 36, 600, -0.588), (.title2, 22, 28, 600, -0.396), (.title3, 18, 28, 600, -0.252),
            (.bodyLarge, 18, 28, 450, -0.252), (.body, 16, 24, 450, -0.176), (.bodyStrong, 16, 24, 500, -0.176),
            (.footnote, 14, 20, 450, -0.08), (.footnoteStrong, 14, 20, 500, -0.08), (.caption, 13, 18, 450, -0.04),
            (.captionStrong, 13, 18, 500, -0.04), (.captionTabular, 13, 18, 450, -0.04), (.micro, 11, 14, 500, 0),
            (.numeral, 28, 36, 300, -0.588), (.initials, 9, 12, 600, 0), (.initialsSm, 8, 10, 600, 0)
        ]
        XCTAssertEqual(expected.count, DSType.allCases.count)
        XCTAssertTrue(DSTypography.registered)
        for (style, size, line, weight, tracking) in expected {
            XCTAssertEqual(style.size, size, style.rawValue); XCTAssertEqual(style.lineHeight, line, style.rawValue)
            XCTAssertEqual(style.weight, weight, style.rawValue)
            XCTAssertEqual(style.tracking, tracking, accuracy: 0.0001, style.rawValue)
            let font = DSTypography.font(size: style.size, weight: style.weight)
            XCTAssertTrue((CTFontCopyFamilyName(font) as String).contains("Inter"))
            let axes = try XCTUnwrap(CTFontCopyVariation(font) as? [NSNumber: NSNumber])
            // CoreText omits unchanged default axes from CTFontCopyVariation.
            let descriptors = try XCTUnwrap(CTFontCopyVariationAxes(font) as? [[CFString: Any]])
            let weightDescriptor = try XCTUnwrap(descriptors.first { ($0[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.uint32Value == 0x77676874 })
            let defaultWeight = try XCTUnwrap(weightDescriptor[kCTFontVariationAxisDefaultValueKey] as? NSNumber)
            let resolved = axes[NSNumber(value: 0x77676874)] ?? defaultWeight
            XCTAssertEqual(resolved.doubleValue, Double(weight), accuracy: 0.001)
            XCTAssertLessThanOrEqual(DSTypography.naturalLineHeight(size: size, weight: weight), line + 0.01)
        }
        XCTAssertEqual(DSType.title3.rawValue, "Title 3 · H3")
        XCTAssertEqual(DSType.bodyStrong.rawValue, "Body Strong")
        XCTAssertTrue(DSType.captionTabular.tabularDigits)
        XCTAssertFalse(DSType.caption.tabularDigits)
        let license = try String(contentsOf: XCTUnwrap(DSTypography.bundle.url(forResource: "Inter-OFL", withExtension: "txt")))
        XCTAssertTrue(license.contains("SIL OPEN FONT LICENSE"))
    }
    func testEveryApprovedVectorMatchesSourceChecksumAndRendersAsTintedTemplate() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let catalog = root.appendingPathComponent("Sources/SinceKit/Resources/Icons.xcassets")
        XCTAssertEqual(Set(DSIcon.allCases.map(\.rawValue)), Set(WonderReference.icons.keys))
        let expectedAssets = Set(DSIcon.allCases.map { "\($0.rawValue).imageset" })
            .union(WonderReference.linkIcons.keys.map { "\($0).imageset" })
            .union(IconCatalog.shared.icons.map { "\($0.assetName).imageset" })
            .union(DSLucideIcon.interfaceGlyphs.map { "lucide-\($0).imageset" })
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: catalog.path).filter { $0.hasSuffix(".imageset") }), expectedAssets)
        for icon in DSIcon.allCases {
            let path = catalog.appendingPathComponent("\(icon.rawValue).imageset/\(icon.rawValue).svg")
            let hash = SHA256.hash(data: try Data(contentsOf: path)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, WonderReference.icons[icon.rawValue], icon.rawValue)
            let asset = try XCTUnwrap(DSIcon.bundle.image(forResource: NSImage.Name(icon.rawValue)), icon.rawValue)
            XCTAssertTrue(asset.isTemplate, icon.rawValue)
            let renderer = ImageRenderer(content: DSIconView(icon: icon).foregroundStyle(.red))
            renderer.scale = 1
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage, icon.rawValue))
            XCTAssertEqual(bitmap.pixelsWide, 16); XCTAssertEqual(bitmap.pixelsHigh, 16)
            var colored = 0
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.1 {
                    colored += 1; XCTAssertGreaterThan(c.redComponent, c.greenComponent + 0.2, icon.rawValue)
                    XCTAssertGreaterThan(c.redComponent, c.blueComponent + 0.2, icon.rawValue)
                }
            } }
            XCTAssertGreaterThan(colored, 0, icon.rawValue)
        }
        let license = try String(contentsOf: XCTUnwrap(DSIcon.bundle.url(forResource: "Lucide-LICENSE", withExtension: "txt")))
        for text in ["ISC License", "Cole Bemis", "MIT License"] { XCTAssertTrue(license.contains(text)) }
    }
    func testScreensCannotIntroduceStyleLiteralsOrSystemIcons() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = [repo.appendingPathComponent("SinceKit/Sources/SinceKit"), repo.appendingPathComponent("SinceApp")]
        let patterns = [#"\bColor\s*\("#, #"\.font\s*\("#, #"Image\s*\(\s*systemName"#,
            #"\.padding\s*\([^\)]*\b\d+(?:\.\d+)?"#, #"\.frame\s*\([^\)]*:\s*-?\d"#,
            #"cornerRadius:\s*\d"#, #"spacing:\s*\d"#]
        for root in roots {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            var readCount = 0
            for case let file as URL in files where file.pathExtension == "swift" && !file.path.contains("/DesignSystem/") {
                readCount += 1
                let source = try String(contentsOf: file)
                for pattern in patterns {
                    XCTAssertNil(source.range(of: pattern, options: .regularExpression), "\(file.lastPathComponent) violates \(pattern)")
                }
            }
            XCTAssertGreaterThan(readCount, 0, "Expected Swift sources under \(root.path)")
        }
    }
}
