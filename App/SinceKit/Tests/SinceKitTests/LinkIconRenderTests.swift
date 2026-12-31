import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class LinkIconRenderTests: XCTestCase {
    func testAllFourteenBrandsAndPlaceholderRenderAt1xOnMainAndHoverInBothThemes() throws {
        let output = ProcessInfo.processInfo.environment["MEET_LINK_ICON_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("Meet-link-icon-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let rowCount = BuiltInLinkIcon.all.count + 1
        XCTAssertEqual(rowCount, 15)
        for scheme in [ColorScheme.dark, .light] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            for background in [MeetColor.bgMain, .bgHover] {
                var result: Result<CGImage, Error>!
                appearance.performAsCurrentDrawingAppearance {
                    result = Result {
                        let samples: [(String, URL)] = BuiltInLinkIcon.all.map {
                            ($0.name, URL(string: "https://\($0.domains[0])/\($0.pathSegment ?? "")")!)
                        } + [("placeholder", URL(string: "https://localhost/")!)]
                        let content = VStack(alignment: .leading, spacing: 0) {
                            ForEach(samples, id: \.0) { name, url in
                                HStack(spacing: 12) {
                                    MeetLinkIconView(url: url)
                                    Text(name).font(.system(size: 12)).foregroundStyle(MeetColor.textBody.color)
                                }.frame(width: 240, height: 28, alignment: .leading)
                            }
                        }.padding(16).background(background.color).environment(\.colorScheme, scheme)
                        let renderer = ImageRenderer(content: content)
                        renderer.scale = 1
                        return try XCTUnwrap(renderer.cgImage, "1x link icon rendering unavailable")
                    }
                }
                let cg = try result.get()
                XCTAssertEqual(cg.width, 272)
                XCTAssertEqual(cg.height, 32 + rowCount * 28)
                let bitmap = NSBitmapImageRep(cgImage: cg)
                // Every slot must contain a visible sign, including the placeholder.
                for index in 0..<rowCount {
                    var colors = Set<String>()
                    for y in (16 + index * 28 + 6)..<(16 + index * 28 + 22) {
                        for x in 16..<32 {
                            let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                            colors.insert(String(format: "%.3f/%.3f/%.3f", c.redComponent, c.greenComponent, c.blueComponent))
                        }
                    }
                    XCTAssertGreaterThan(colors.count, 1, "Missing brand at index \(index), \(scheme), \(background)")
                }
                let theme = scheme == .dark ? "dark" : "light"
                let surface = background == .bgMain ? "main" : "hover"
                let path = output.appendingPathComponent("link-icons-\(theme)-\(surface).png")
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path)
                print("Link icon render: \(path.path)")
            }
        }
    }

    func testAllMonochromeBrandContrastsAgainstActualThemeSurfaceMeetThreeToOne() throws {
        func luminance(_ hex: String) -> Double {
            let color = MeetColor.nsColor(hex: hex)
            let linear = [color.redComponent, color.greenComponent, color.blueComponent].map { v in
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        for brand in BuiltInLinkIcon.all {
            guard let hex = brand.hex else { continue }
            for dark in [false, true] {
                for surface in [MeetColor.bgMain, .bgHover] {
                    let bg = try XCTUnwrap((brand.hasBacking(dark: dark) ? MeetColor.textBody : surface).hex(dark: dark))
                    let a = luminance(hex), b = luminance(bg)
                    let ratio = (max(a,b) + 0.05) / (min(a,b) + 0.05)
                    XCTAssertGreaterThanOrEqual(ratio, 3, "\(brand.name), dark=\(dark), \(surface.rawValue): \(ratio)")
                }
            }
        }
    }
}
