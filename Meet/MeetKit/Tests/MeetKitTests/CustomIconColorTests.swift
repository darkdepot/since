import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class CustomIconColorTests: XCTestCase {
    func testHexAppearanceRemainsLucideInsteadOfFallingBackToLetter() {
        let appearance = NoteIconAppearance(title: "Weekly", icon: "lucide:calendar:#12ab34", tileColor: .teal)
        XCTAssertEqual(appearance.glyph, .lucide("calendar"))
        XCTAssertEqual(appearance.color.rawValue, "#12ab34")
    }

    func testMCPAdvertisesExactHexPatternInsteadOfEnum() throws {
        let db = try MeetDatabase(url: nil)
        let server = MeetMCPServer(database: db)
        let wire = try XCTUnwrap(server.handle(MCPJSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        let tools = try XCTUnwrap((response["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let tool = try XCTUnwrap(tools.first { $0["name"] as? String == "update_meeting" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        let color = try XCTUnwrap(properties["iconColor"] as? [String: Any])
        XCTAssertNil(color["enum"])
        XCTAssertEqual(color["pattern"] as? String, "^(gray|slate|indigo|blue|teal|green|yellow|purple|red|#[0-9A-Fa-f]{6})$")
    }
    func testParserAcceptsOnlyExactPresetsOrSixASCIIHexDigits() throws {
        for preset in NoteTileColor.allCases {
            XCTAssertEqual(NoteIconColor(rawValue: preset.rawValue)?.preset, preset)
        }
        for raw in ["#ABCDEF", "#000000", "#ffffff", "#12aB34"] {
            XCTAssertEqual(try XCTUnwrap(NoteIconColor(rawValue: raw)).rawValue, raw.lowercased())
        }
        for raw in ["#12", "#gggggg", "rgb(1,2,3)", "#12345678", "TEAL", "#123456\n", "#123456 ", "#１２３４５６", "#123456:gray"] {
            XCTAssertNil(NoteIconColor(rawValue: raw), raw)
        }
    }

    func testCustomColorSurvivesDatabaseReopenAndPickerRestoresItWithoutChangingSchemaOrTilePreset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let id: UUID
        let schema: [String]
        do {
            let db = try MeetDatabase(url: url, profileColor: { .teal })
            id = try XCTUnwrap(db.save(recording: syntheticRecord("hex-reopen", "2026-11-09T08:00:00"), transcript: "Text")).id
            schema = try db.writer.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name") }
            let intent = try MeetingCardUpdate(["meeting": id.uuidString, "icon": "calendar", "iconColor": "#12AB34"])
            try db.updateCard(id, icon: intent.icon)
        }
        let reopened = try MeetDatabase(url: url)
        let card = try MeetingCardResolver(snapshot: reopened.meetingSnapshot()).resolve(id.uuidString)
        XCTAssertEqual(card.icon, "lucide:calendar:#12ab34")
        XCTAssertEqual(card.tileColor, .teal)
        XCTAssertEqual(try reopened.writer.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name") }, schema)
        let suite = "test-icon-color-reopen-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let picker = MeetNoteIconPicker(recents: RecentIcons(defaults: defaults), currentIcon: card.icon, tileColor: card.tileColor)
        XCTAssertEqual(picker.color.rawValue, "#12ab34")
        XCTAssertNil(picker.color.preset)
        for preset in NoteTileColor.allCases {
            let old = NoteIconAppearance(title: "Title", icon: "lucide:calendar:" + preset.rawValue, tileColor: .gray)
            XCTAssertEqual(old.glyph, .lucide("calendar"))
            XCTAssertEqual(old.color.rawValue, preset.rawValue)
        }
        XCTAssertEqual(NoteIconAppearance(title: "Title", icon: "lucide:calendar", tileColor: .teal).glyph, .lucide("calendar"))
    }

    func testPanelConvertsToOpaqueRoundedSRGBAndDetachesAfterClosing() throws {
        let source = NSColor(displayP3Red: 0.2, green: 0.6, blue: 0.8, alpha: 0.2)
        let rgb = try XCTUnwrap(source.usingColorSpace(.sRGB))
        let expected = String(format: "#%02x%02x%02x", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        XCTAssertEqual(NoteIconColor(nsColor: source)?.rawValue, expected)
        XCTAssertEqual(NoteIconColor(nsColor: NSColor(srgbRed: 18.0 / 255, green: 171.0 / 255, blue: 52.0 / 255, alpha: 0.1))?.rawValue, "#12ab34")
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 412, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let controller = NoteIconColorPanel()
        let colorAnchor = NoteIconColorAnchorView(controller: controller)
        parent.contentView?.addSubview(colorAnchor)
        var saved: [NoteIconColor] = []
        controller.open(initial: try XCTUnwrap(NoteIconColor(rawValue: "#12ab34"))) { saved.append($0) }
        defer { controller.close() }
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertTrue(panel.parent === parent)
        XCTAssertFalse(panel.showsAlpha)
        XCTAssertFalse(panel.isContinuous)
        XCTAssertEqual(NoteIconColor(nsColor: panel.color)?.rawValue, "#12ab34")
        // The AppKit color setter sends the real action; do not inject a second selection.
        panel.color = source
        XCTAssertEqual(saved.last?.rawValue, expected)
        XCTAssertEqual(try XCTUnwrap(NSColor(saved[0].color).usingColorSpace(.sRGB)).alphaComponent, 1)
        controller.close()
        XCTAssertNil(controller.panel)
        XCTAssertNil(panel.parent)
        controller.colorChanged(panel)
        XCTAssertEqual(saved.count, 1, "A closed panel must not write to the previous note")
        controller.open(initial: .teal) { saved.append($0) }
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: panel)
        XCTAssertNil(controller.panel)
        controller.colorChanged(panel)
        XCTAssertEqual(saved.count, 1)
        panel.orderOut(nil)
    }

    func testPanelUsesItsAnchorWindowAcrossReopenAndRestoresSharedOptionsOnTeardown() throws {
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 412, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let shared = NSColorPanel.shared
        let oldAlpha = shared.showsAlpha, oldContinuous = shared.isContinuous
        defer { shared.showsAlpha = oldAlpha; shared.isContinuous = oldContinuous; shared.orderOut(nil) }
        shared.showsAlpha = true; shared.isContinuous = true
        var controller: NoteIconColorPanel? = NoteIconColorPanel()
        weak var released = controller
        let anchor = NoteIconColorAnchorView(controller: try XCTUnwrap(controller))
        parent.contentView?.addSubview(anchor)
        var writes = 0
        controller?.open(initial: .teal) { _ in writes += 1 }
        XCTAssertEqual(writes, 0, "Opening the panel must not persist programmatic initialization")
        XCTAssertTrue(shared.parent === parent, "The real anchor window owns the panel regardless of key focus")
        controller?.open(initial: .red) { _ in writes += 1 }
        XCTAssertEqual(writes, 0, "Reopening must not persist programmatic color changes")
        XCTAssertTrue(shared.parent === parent, "Reopening must preserve the original picker parent")
        XCTAssertFalse(shared.isContinuous)
        anchor.removeFromSuperview()
        XCTAssertNil(shared.parent)
        XCTAssertNil(controller?.panel)
        XCTAssertTrue(shared.showsAlpha); XCTAssertTrue(shared.isContinuous)
        parent.contentView?.addSubview(anchor)
        controller?.open(initial: .purple) { _ in }
        XCTAssertTrue(shared.parent === parent)
        controller = nil // Deliberately bypass onDisappear and explicit close.
        XCTAssertNil(released)
        XCTAssertNil(shared.parent)
        XCTAssertTrue(shared.showsAlpha); XCTAssertTrue(shared.isContinuous)
    }

    func testCustomCheckmarkUsesPageBackgroundWhenReadableAndContrastsAtLeastThreeToOneInBothThemes() throws {
        for dark in [false, true] {
            let bg = dark ? "#121213" : "#f9f9fa"
            for hex in ["#121213", "#151516", "#f9f9fa", "#ffffff", "#000000", "#808080", "#12ab34", "#ffff00"] {
                let color = try XCTUnwrap(NoteIconColor(rawValue: hex))
                let check = color.checkmarkColor(dark: dark)
                XCTAssertGreaterThanOrEqual(contrast(check, MeetColor.nsColor(hex: hex)), 3, hex)
                let preferred = MeetColor.nsColor(hex: bg)
                if contrast(preferred, MeetColor.nsColor(hex: hex)) >= 3 {
                    XCTAssertEqual(NoteIconColor(nsColor: check)?.rawValue, bg)
                }
                let scale = 2
                let bitmap = try render(CustomIconColorSwatch(color: color), dark: dark, scale: CGFloat(scale))
                XCTAssertEqual(bitmap.pixelsWide, 22 * scale); XCTAssertEqual(bitmap.pixelsHigh, 22 * scale)
                let ink = try render(Rectangle().fill(Color(nsColor: check)).frame(width: 1, height: 1), dark: dark)
                let reference = try XCTUnwrap(ink.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                var matches = 0
                for y in (5 * scale)..<(17 * scale) { for x in (5 * scale)..<(17 * scale) {
                    let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    if zip([pixel.redComponent, pixel.greenComponent, pixel.blueComponent], [reference.redComponent, reference.greenComponent, reference.blueComponent]).allSatisfy({ abs($0 - $1) < 2.0 / 255 }) { matches += 1 }
                } }
                XCTAssertGreaterThan(matches, 2, "The selected Custom swatch must actually render its contrasting checkmark")
            }
        }
    }

    func testPresetSwatchesUseContrastingLucideCheckmarkInBothThemes() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/DesignSystem")
        let pickerSource = try String(contentsOf: sources.appendingPathComponent("NoteIconPicker.swift"), encoding: .utf8)
        let colorSource = try String(contentsOf: sources.appendingPathComponent("NoteIconColor.swift"), encoding: .utf8)
        for (name, source) in [("NoteIconPicker.swift", pickerSource), ("NoteIconColor.swift", colorSource)] {
            XCTAssertFalse(source.contains("systemName:"), "\(name) must not use SF Symbols for swatch checkmarks")
            XCTAssertTrue(source.contains("NoteIconColorCheckmark("), "\(name) must use the shared Lucide swatch checkmark")
        }
        XCTAssertTrue(colorSource.contains("MeetIconView(icon: .check, size: MeetSize.iconXs)"))
        XCTAssertTrue(colorSource.contains("color.checkmarkColor(dark:"))

        let scale = 2
        let actualCheck = try render(NoteIconColorCheckmark(color: .yellow), dark: false, scale: CGFloat(scale))
        let lucideCheck = try render(MeetIconView(icon: .check, size: MeetSize.iconXs)
            .foregroundStyle(Color(nsColor: NoteIconColor.yellow.checkmarkColor(dark: false))), dark: false, scale: CGFloat(scale))
        let sfCheck = try render(Image(systemName: "checkmark").font(.system(size: MeetSize.iconXs, weight: .medium))
            .frame(width: MeetSize.iconXs, height: MeetSize.iconXs)
            .foregroundStyle(Color(nsColor: NoteIconColor.yellow.checkmarkColor(dark: false))), dark: false, scale: CGFloat(scale))
        XCTAssertEqual(actualCheck.tiffRepresentation, lucideCheck.tiffRepresentation, "Swatch checkmark must render the Lucide check icon")
        XCTAssertNotEqual(actualCheck.tiffRepresentation, sfCheck.tiffRepresentation, "Swatch checkmark must differ from SF Symbols checkmark")

        let suite = "test-preset-checkmarks-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentIcons(defaults: defaults)
        for dark in [false, true] {
            let bg = dark ? "#121213" : "#f9f9fa"
            let preferred = MeetColor.nsColor(hex: bg)
            for (index, preset) in NoteTileColor.allCases.enumerated() {
                let iconColor = NoteIconColor(preset)
                let swatchHex = try XCTUnwrap(preset.token.hex(dark: dark))
                let swatchNSColor = MeetColor.nsColor(hex: swatchHex)
                let check = iconColor.checkmarkColor(dark: dark)
                XCTAssertGreaterThanOrEqual(contrast(check, swatchNSColor), 3, "\(preset.rawValue) dark=\(dark)")
                if contrast(preferred, swatchNSColor) >= 3 {
                    XCTAssertEqual(NoteIconColor(nsColor: check)?.rawValue, bg, "\(preset.rawValue) dark=\(dark)")
                } else {
                    XCTAssertNotEqual(NoteIconColor(nsColor: check)?.rawValue, bg, "\(preset.rawValue) dark=\(dark)")
                }
                if !dark && preset == .yellow {
                    XCTAssertEqual(NoteIconColor(nsColor: check)?.rawValue, "#000000")
                }

                let bitmap = try render(MeetNoteIconPicker(recents: recents, tileColor: preset, query: "no-matching-icon"),
                                        dark: dark, scale: CGFloat(scale))
                let ink = try render(Rectangle().fill(Color(nsColor: check)).frame(width: 1, height: 1), dark: dark)
                let reference = try XCTUnwrap(ink.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                // 412 pt width - 2 * 14 pt inset = 384 pt; 10 swatches (22 pt) + 1 pt divider leave 10 spacers of 16.3 pt.
                let centerX = Int((25.0 + Double(index) * 38.3).rounded())
                let centerY = 32 + 26
                var matches = 0
                for y in ((centerY - 6) * scale)..<((centerY + 6) * scale) {
                    for x in ((centerX - 6) * scale)..<((centerX + 6) * scale) {
                        let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        if zip([pixel.redComponent, pixel.greenComponent, pixel.blueComponent],
                               [reference.redComponent, reference.greenComponent, reference.blueComponent])
                            .allSatisfy({ abs($0 - $1) < 2.0 / 255 }) {
                            matches += 1
                        }
                    }
                }
                XCTAssertGreaterThan(matches, 2, "Selected preset \(preset.rawValue) (dark=\(dark)) must render contrasting checkmark")
            }
        }
    }

    func testCustomLucideTileRendersQuarterOpacityWithFullStrengthGlyphInBothThemes() throws {
        for dark in [false, true] {
            let bitmap = try render(MeetNoteIcon(title: "Color", icon: "lucide:calendar:#12ab34").background(MeetColor.bgMain.color), dark: dark)
            let bg = dark ? [18.0, 18.0, 19.0] : [249.0, 249.0, 250.0]
            let foreground = [18.0, 171.0, 52.0]
            let channels: [Int] = (0..<3).map { index in Int((foreground[index] * 0.25 + bg[index] * 0.75).rounded()) }
            let hex = String(format: "#%02x%02x%02x", channels[0], channels[1], channels[2])
            let reference = try render(Rectangle().fill(Color(nsColor: MeetColor.nsColor(hex: hex))).frame(width: 1, height: 1), dark: dark)
            let expected = try XCTUnwrap(reference.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
            let pixel = try XCTUnwrap(bitmap.colorAt(x: 3, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            for (a, b) in zip([pixel.redComponent, pixel.greenComponent, pixel.blueComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent]) { XCTAssertEqual(a, b, accuracy: 2.0 / 255) }
        }
    }

    func testColorPanelClicksStayInsidePickerInteractionAndUnrelatedClicksDismissIt() throws {
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 30, y: 30, width: 36, height: 36))
        parent.contentView?.addSubview(anchor)
        let presenter = MeetPopoverPresenter()
        let controller = NoteIconColorPanel()
        defer { controller.close(); presenter.close(); parent.close() }
        var presented = true
        presenter.update(anchor: anchor, isPresented: Binding(get: { presented }, set: { presented = $0 }),
            content: AnyView(Text("Picker").frame(width: 412, height: 640)))
        let picker = try XCTUnwrap(presenter.panel)
        let colorAnchor = NoteIconColorAnchorView(controller: controller)
        picker.contentView?.addSubview(colorAnchor)
        controller.open(initial: .teal) { _ in }
        let colors = try XCTUnwrap(controller.panel)
        let inside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0,
            windowNumber: colors.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        if ProcessInfo.processInfo.environment["MEET_HOST_UI_TESTS"] != "1", inside.window == nil {
            throw XCTSkip("Event-to-window routing requires WindowServer; opt in with MEET_HOST_UI_TESTS=1")
        }
        XCTAssertTrue(inside.window === colors, "The host must provide an actual window-backed event")
        XCTAssertNotNil(presenter.handle(inside))
        XCTAssertTrue(presented)
        XCTAssertTrue(presenter.panel === picker)
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: -1000, y: -1000), modifierFlags: [], timestamp: 0,
            windowNumber: parent.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        _ = presenter.handle(outside)
        XCTAssertFalse(presented)
        XCTAssertNil(presenter.panel)
    }

    private func render<V: View>(_ view: V, dark: Bool, scale: CGFloat = 1) throws -> NSBitmapImageRep {
        var result: CGImage?
        try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.meetNativeControls, false).environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale; result = renderer.cgImage
        }
        return NSBitmapImageRep(cgImage: try XCTUnwrap(result))
    }
    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ value: NSColor) -> Double {
            let rgb = value.usingColorSpace(.sRGB)!
            let components: [Double] = [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)]
            let linear: [Double] = components.map { channel -> Double in
                if channel <= 0.04045 { return channel / 12.92 }
                return pow((channel + 0.055) / 1.055, 2.4)
            }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

}
