import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// Synthetic fixtures only. Check pixels in each failure row, with screenshots for visual review.
@MainActor final class PlaudFailureRenderTests: XCTestCase {
    func testOneAndFourUnreadableRecordingsRenderInBothThemes() async throws {
        for count in [1, 4] {
            let titles = ["Morning planning", "Product review", "Partner meeting", "Hidden fourth recording"]
            let records = try (0..<count).map { try syntheticRecord("failure-\($0)", String(format: "2026-11-03T%02d:00:00", 12 - $0), title: titles[$0]) }
            let source = ImportSource([records])
            for record in records { await source.failTranscript(record.id, .unreadableTranscript) }
            let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T10:00:00"))
            let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
                preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400 * 30)), timeZone: .gmt, now: { now })
            await model.sync(manual: true)
            XCTAssertEqual(model.unreadableRecordings.count, count)
            for scheme in [ColorScheme.light, .dark] {
                let host = NSHostingView(rootView: PlaudScreen(model: model)
                    .environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                    .padding(MeetSpace.s300).frame(width: 900, height: 1000, alignment: .top)
                    .background(MeetColor.bgMain.color))
                host.appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
                host.frame = NSRect(x: 0, y: 0, width: 900, height: 1000)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let image = try XCTUnwrap(bitmap.cgImage)
                XCTAssertGreaterThan(image.width * image.height, 0)
                var contentPixels = 0
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent) + abs(color.blueComponent - background.blueComponent) > 0.1 { contentPixels += 1 }
                    }
                }
                XCTAssertGreaterThan(contentPixels, 100, "Blank Settings content")
                // In this fixed top-aligned viewport, each MeetCardContent row is 56 pt (24 pt line + 32 pt vertical insets).
                // Check the right-hand text region so the automatic-sync title cannot satisfy it.
                let surface = MeetColor.nsColor(hex: try XCTUnwrap(MeetColor.bgSurface.hex(dark: scheme == .dark))).usingColorSpace(.sRGB)!
                for index in 0..<min(count, 3) {
                    var rowInk = 0
                    for y in (192 + index * 56)..<(210 + index * 56) {
                        for x in 350..<700 {
                            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                            if abs(color.redComponent - surface.redComponent) + abs(color.greenComponent - surface.greenComponent) + abs(color.blueComponent - surface.blueComponent) > 0.15 { rowInk += 1 }
                        }
                    }
                    XCTAssertGreaterThan(rowInk, 100, "Missing failure row \(index), count=\(count), theme=\(scheme)")
                }
                if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-failure-renders")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: directory.appendingPathComponent("failures-\(count)-\(scheme == .dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
